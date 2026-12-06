# Structural plan for the Windows health wrapper; mirrors core/check-pools.sh.
# Every enabled pool must be accountable before any HTTP probe:
#   populated + pm:probe:<name> path before pm:health and a probe URL host
#     inside the pool domains -> the pool's own balancer carries the probe;
#   populated without such a path -> unverified (the auto probe proves nothing);
#   fallback (no site rule) -> pool traffic goes to auto, so auto is its path;
#   fail-closed (empty_policy=block) -> structure only, never probed.
def https: if type=="string" and startswith("https://") then . else error("invalid probe URL") end;
def one: select(length==1)|.[0];
def prefix($n): "pm-"+$n+"-";
def members($c;$n):
  [$c.outbounds[]? | select((.tag|type)=="string")
   | select(.tag|startswith(prefix($n)))
   | select(.protocol != "blackhole" and .tag != ("pm-"+$n+"-blocked"))];
def selector($c;$n):
  [$c.routing.balancers[]? | select(.tag==$n)] | one
  | select(.strategy.type=="leastPing" and (.selector|type)=="array")
  | .selector as $sel
  | select(($sel|length)>=1 and all($sel[]; startswith(prefix($n))) and .fallbackTag==$sel[0])
  | [$sel[] as $s | [$c.outbounds[] | select(.tag==$s)] | one | select(.protocol!="blackhole") | $s];
def covered($url;$domains):
  ($url|capture("^https://(?<h>[^/:]+)").h) as $h
  | ($domains|type)=="array" and any($domains[]; . as $d
      | if ($d|startswith("domain:")) then ($d|ltrimstr("domain:")) as $x | $h==$x or ($h|endswith("."+$x))
        elif ($d|startswith("full:")) then $h==($d|ltrimstr("full:"))
        else $h==$d or ($h|endswith("."+$d)) end);
. as $c | ($r|one | if $committed=="yes" then .rules else . end) as $p
| select(($p.pools|type)=="array")
| select([$c.routing.balancers[]? | select(.tag=="auto")] | length==1)
| ([$c.routing.rules[] | select(.ruleTag=="pm:health")]) as $health_rules
| select($health_rules == [{type:"field",inboundTag:["pm-health-socks"],balancerTag:"auto",ruleTag:"pm:health"}])
| select(any($c.routing.rules[]; .ruleTag=="pm:default"))
| ([$c.routing.rules[] | .ruleTag] | index("pm:health")) as $health_ix
| (selector($c;"auto")|length) as $auto_num
| select($auto_num>=1 and $auto_num<=$p.default_pool.take)
| [$p.pools[] | select(.enabled!=false) | . as $s | $s.name as $n
   | ("pm:site:"+$n) as $rt
   | [$c.routing.rules[] | select(.ruleTag==$rt)] as $rule
   | (members($c;$n)) as $m
   | [$c.routing.rules[] | select(.ruleTag==("pm:probe:"+$n))] as $pr
   | if ($rule|length)==0 then
       if ($s.empty_policy // "fallback") == "block" then error("missing fail-closed site rule")
       else {name:$n,mode:"fallback",probe:"auto",num:0} end
     elif ($rule|length)!=1 then error("invalid site rule count")
     elif (($rule[0]|keys) - ["type","domain","balancerTag","outboundTag","ruleTag"] | length)!=0
     then error("invalid site rule shape")
     elif (($rule[0].balancerTag // null) == $n) then
       if ($m|length)==0 then error("populated pool without members")
       elif ((selector($c;$n)|sort) != ($m|map(.tag)|sort)) then error("selector does not cover members")
       elif ($pr|length)==0 then {name:$n,mode:"populated",probe:"none",num:($m|length)}
       elif ($pr|length)!=1
         or $pr[0].inboundTag != ["pm-health-socks"]
         or $pr[0].balancerTag != $n
         or $pr[0].domain != $rule[0].domain
         or (([$c.routing.rules[] | .ruleTag] | index("pm:probe:"+$n)) >= $health_ix)
       then error("invalid probe path")
       else {name:$n,mode:"populated",probe:"path",num:($m|length)} end
     elif (($rule[0].outboundTag // null) == ("pm-"+$n+"-blocked"))
          and ([$c.outbounds[] | select(.tag==("pm-"+$n+"-blocked") and .protocol=="blackhole")]|length)==1
          and ($m|length)==0
     then {name:$n,mode:"blocked",probe:"none",num:0}
     else error("invalid site rule") end] as $sites
| {latency:($p.probe.latency_url | https),
   sites: [$sites[] | . as $s
     | ($p.pools | map(select(.name==$s.name)) | one) as $policy
     | {name:$s.name, mode:$s.mode, probe:$s.probe, num:$s.num,
        filter:($policy.filter // "site"),
        url:($policy.site.url | https), codes:($policy.site.codes | map(tostring)),
        covered: covered(($policy.site.url|https); ($policy.domains // []))}]}
