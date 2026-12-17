# Structural plan for the Windows health wrapper; mirrors core/check-pools.sh.
# The health check probes pool members independently: every populated pool
# exposes its member tags and the minimum available count. Fallback pools use
# the auto members they actually traverse; fail-closed empty pools stay
# structural (never probed).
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
def minavail($n):
  if $n==1 then 1 elif $n==2 then 1 elif $n==3 or $n==4 then 2
  else error("invalid member count") end;
def closure($all; $t):
  ($all[] | select(.tag == $t)) as $o
  | (($o.streamSettings.sockopt.dialerProxy? // null)) as $d
  | if $d != null then [$o] + closure($all; $d) else [$o] end;
if ($ARGS.named.mode // "") == "probe" then
  . as $c | ($spec[0]) as $ts
  | ([$ts[].tag] | unique) as $tags
  | ([$tags[] as $t | closure($c.outbounds; $t)[]] | unique_by(.tag)) as $outs
  | {log:{loglevel:"none"},
     inbounds:[$ts[] | {tag:.inbound,listen:"127.0.0.1",port:.port,protocol:"socks",
               settings:{auth:"password",accounts:[{user:"probe",pass:$secret}],udp:false}}],
     outbounds:$outs,
     routing:{rules:[$ts[] | {type:"field",inboundTag:[.inbound],outboundTag:.tag}]}}
    + (if (($c.dns|type)=="object") and (($c.dns|length)>0) then {dns:$c.dns} else {} end)
else
. as $c | ($r|one | if $committed=="yes" then .rules else . end) as $p
| select(($p.pools|type)=="array")
| select([$c.routing.balancers[]? | select(.tag=="auto")] | length==1)
| ([$c.routing.rules[] | select(.ruleTag=="pm:health")]) as $health_rules
| select($health_rules == [{type:"field",inboundTag:["pm-health-socks"],balancerTag:"auto",ruleTag:"pm:health"}])
| select(any($c.routing.rules[]; .ruleTag=="pm:default"))
| ([$c.routing.rules[] | .ruleTag] | index("pm:health")) as $health_ix
| (($p.probe.latency_url | https)) as $lat
| (selector($c;"auto")) as $auto_tags
| select(($auto_tags|length)>=1 and ($auto_tags|length)<=$p.default_pool.take)
| [$p.pools[] | select(.enabled!=false) | . as $s | $s.name as $n
   | ("pm:site:"+$n) as $rt
   | [$c.routing.rules[] | select(.ruleTag==$rt)] as $rule
   | (members($c;$n)) as $m
   | [$c.routing.rules[] | select(.ruleTag==("pm:probe:"+$n))] as $pr
   | if ($rule|length)==0 then
       if ($s.empty_policy // "fallback") == "block" then error("missing fail-closed site rule")
       else {name:$n,mode:"fallback",probe:"auto",num:($auto_tags|length),
             display_num:0,required:minavail($auto_tags|length),
             members:$auto_tags} end
     elif ($rule|length)!=1 then error("invalid site rule count")
     elif (($rule[0]|keys) - ["type","domain","balancerTag","outboundTag","ruleTag"] | length)!=0
     then error("invalid site rule shape")
     elif (($rule[0].balancerTag // null) == $n) then
       if ($m|length)==0 then error("populated pool without members")
       elif ($m|length)>4 then error("invalid member count")
       elif ((selector($c;$n)|sort) != ($m|map(.tag)|sort)) then error("selector does not cover members")
       elif ($pr|length)==0 then {name:$n,mode:"populated",probe:"none",num:($m|length),
             display_num:($m|length),required:minavail($m|length),
             members:($m|map(.tag))}
       elif ($pr|length)!=1
         or $pr[0].inboundTag != ["pm-health-socks"]
         or $pr[0].balancerTag != $n
         or $pr[0].domain != $rule[0].domain
         or (([$c.routing.rules[] | .ruleTag] | index("pm:probe:"+$n)) >= $health_ix)
       then error("invalid probe path")
       else {name:$n,mode:"populated",probe:"path",num:($m|length),
             display_num:($m|length),required:minavail($m|length),
             members:($m|map(.tag))} end
     elif (($rule[0].outboundTag // null) == ("pm-"+$n+"-blocked"))
          and ([$c.outbounds[] | select(.tag==("pm-"+$n+"-blocked") and .protocol=="blackhole")]|length)==1
          and ($m|length)==0
     then {name:$n,mode:"blocked",probe:"none",num:0,display_num:0,required:0,members:[]}
     else error("invalid site rule") end] as $sites
| {latency:($lat),
   auto:{name:"auto",mode:"auto",probe:"latency",num:($auto_tags|length),
         display_num:($auto_tags|length),required:minavail($auto_tags|length),
         filter:"none",url:$lat,codes:["200","204"],covered:true,members:$auto_tags},
   sites: [$sites[] | . as $s
     | ($p.pools | map(select(.name==$s.name)) | one) as $policy
     | ($policy.filter // "site") as $filter
     | ($policy.site.url | https) as $surl
     | {name:$s.name, mode:$s.mode, probe:$s.probe, num:$s.num,
        display_num:$s.display_num, required:$s.required, members:$s.members,
        filter:$filter,
        url:(if $filter == "none" then $lat else $surl end),
        codes:(if $filter == "none" then ["200","204"] else ($policy.site.codes | map(tostring)) end),
        covered: covered($surl; ($policy.domains // []))}]}
end
