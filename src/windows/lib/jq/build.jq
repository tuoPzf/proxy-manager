# jq -e --slurpfile snapshot snapshot.json --slurpfile measurements rank.json
#   --slurpfile rules rules.json --slurpfile devices selected-devices.json
#   -f build.jq base-config.json > candidate.json
# rank.json is an array of score.jq rows: tag, eligible, score, country, sites.
# Optional: --slurpfile owned owned.json (previous private ownership receipt).
# --arg emit bundle returns {config,managed}; default returns only config.
def one($docs): if ($docs|length) == 1 then $docs[0] else error("expected one JSON document") end;
def enabled: .enabled != false;
def cap: if type == "number" and floor == . and . >= 1 and . <= 4 then . else error("invalid pool take") end;
def named($key): .[$key] | select(type == "string" and length > 0);
def unique_tags($xs; $key): [$xs[] | named($key)] | length == (unique|length);
# Legacy v2 wrote an untagged catch-all {type:"field",network:"tcp,udp",
# balancerTag:"auto"} at the end of routing.rules. It carries no ruleTag, no
# inboundTag and no domain/ip/port restriction, so it silently outranks the
# rebuilt site rules. network is never an owner restriction here: tcp, tcp,udp
# and udp all still match the whole site traffic.
def legacy_catchall:
  type == "object"
  and ((keys - ["type","network","balancerTag"]) | length) == 0
  and ((.type? // "field") == "field")
  and ((.network? // "") | IN("", "tcp", "udp", "tcp,udp"))
  and ((.balancerTag? | type) == "string")
  and (.balancerTag == "auto" or (.balancerTag | startswith("pm:")));
# Only the explicitly reserved namespaces and managed pool balancer names
# identify old managed objects. All other objects are retained for collision checks.
# Any rule naming a ruleTag, an inboundTag, a domain shape or a port is an owner
# rule and is kept verbatim, whatever its balancerTag.
def unmanage($current; $prior; $key; $pool_names):
  [$current[] | select(
    ($key == "outbound" and (((.tag? | type) == "string" and (.tag | startswith("pm-"))) or (.tag? == "proxy" and .protocol? == "loopback"))) or
    ($key == "inbound" and .tag? == "pm-health-socks") or
    ($key == "rule" and (((.ruleTag? | type) == "string" and (.ruleTag | startswith("pm:"))) or legacy_catchall)) or
    ($key == "balancer" and (.tag? as $t | ($t == "auto" or (($t|type) == "string" and (($pool_names | index($t)) != null or ($t | test("^pm-.+-[0-9]+$")))))))
    | not)];
def merge_named($base; $extra; $key):
  reduce $extra[] as $x ($base;
    if ($x|named($key)//null) != null and any(.[]; .[$key] == $x[$key] and . != $x)
    then error("device fragment conflicts with base object")
    elif any(.[]; . == $x) then . else . + [$x] end);
# The device data plane needs streamSettings.sockopt.mark on the transparent
# inbounds so their own outbound sockets are not redirected back into the
# listener. A base written by an older generation can therefore hold an
# otherwise identical inbound without that mark. Only this single path may
# differ, and the device fragment is authoritative for it; any other
# difference (or a duplicate tag) is still a hard conflict.
def strip_mark: del(.streamSettings.sockopt.mark);
def mark_only_diff($a; $b):
  (($a | .streamSettings.sockopt.mark) != ($b | .streamSettings.sockopt.mark))
  and (($a | strip_mark) == ($b | strip_mark));
def put_mark($obj; $mark):
  if $mark == null then
    $obj | del(.streamSettings.sockopt.mark)
    | (if (.streamSettings.sockopt? == {}) then del(.streamSettings.sockopt) else . end)
    | (if (.streamSettings? == {}) then del(.streamSettings) else . end)
  else $obj | .streamSettings.sockopt.mark = $mark end;
def merge_inbound($base; $extra):
  reduce $extra[] as $x ($base;
    if any(.[]; . == $x) then .
    elif ($x.tag? // null) == null then . + [$x]
    elif any(.[]; .tag == $x.tag and mark_only_diff(.; $x)) then
      reduce range(0; length) as $i (.;
        if .[$i].tag == $x.tag
        then .[$i] = put_mark(.[$i]; ($x | .streamSettings.sockopt.mark))
        else . end)
    elif any(.[]; .tag == $x.tag) then error("device fragment conflicts with base object")
    else . + [$x] end);
def merge_dns($base; $extra):
  reduce ($extra|to_entries[]) as $x ($base;
    if has($x.key) | not then .[$x.key] = $x.value
    elif .[$x.key] == $x.value then .
    elif $x.key == "hosts" and (.hosts|type) == "object" and ($x.value|type) == "object"
    then .hosts |= reduce ($x.value|to_entries[]) as $h (. ;
      if has($h.key) and .[$h.key] != $h.value then error("device DNS host conflicts with base")
      else .[$h.key] = $h.value end)
    elif $x.key == "servers" and (.servers|type) == "array" and ($x.value|type) == "array"
    then .servers |= reduce $x.value[] as $s (. ; if index($s) == null then . + [$s] else . end)
    else error("device DNS fragment conflicts with base") end);
def copies($rows; $sources; $name):
  [$rows | to_entries[] | .key as $i | $sources[.value.tag].outbound
   | .tag = ("pm-" + $name + "-" + ($i|tostring))];
def site_rule($p):
  {type:"field", domain:$p.domains, ruleTag:("pm:site:" + $p.name)} +
  (if $p.mode == "blocked" then {outboundTag:$p.out[0].tag} else {balancerTag:$p.name} end);
# Per-pool probe path for the internal health listener: the pool's own domains
# are routed to the pool balancer before the auto health rule, so a probe of
# the pool's site URL is carried by that pool and nothing else. Real traffic
# never sees this rule (it is bound to pm-health-socks).
def probe_rule($p):
  {type:"field", inboundTag:["pm-health-socks"], domain:$p.domains,
   balancerTag:$p.name, ruleTag:("pm:probe:" + $p.name)};
def health_in($port):
  {tag:"pm-health-socks",listen:"127.0.0.1",port:$port,protocol:"socks",settings:{auth:"noauth",udp:false}};
def owner_port_conflict($port):
  if (.port|type) == "number" then .port == $port
  elif (.port|type) == "string" then any(.port | split(",")[];
    split("-") | map(tonumber?) | length > 0 and .[0] <= $port and .[-1] >= $port)
  else false end;

one($snapshot) as $s | one($measurements) as $m | one($rules) as $r | one(one($devices).devices) as $d
| (if $ARGS.named.owned == null then {} else one($ARGS.named.owned) end) as $prev
| if (($m|type)!="array") or (type!="object") or (($d|type)!="object")
     or (($d.inbounds // []|type)!="array") or (($d.owner_rules // []|type)!="array")
     or (($d.dns // {}|type)!="object") or (($d.dns // {})|has("ref"))
  then error("invalid build input or unresolved device fragment") else . end
| INDEX($s.nodes[]; .tag) as $sources
| [$m[] | select(.eligible == true) ] as $eligible
| if any($eligible[]; (.tag|type)!="string" or (.score|type)!="number" or (.score|isfinite|not)
                     or .score < 0 or ($sources[.tag] == null)) or (unique_tags($eligible; "tag")|not)
  then error("invalid eligible score rows") else . end
| ($eligible | sort_by(.score,.tag)
   | map(select(.tag as $t | $sources[$t].outbound.protocol | IN("blackhole","freedom","loopback","dns") | not))) as $rank
| if ($rank|length) == 0 then error("no eligible measured proxy nodes") else . end
| ($r.default_pool.take | cap) as $auto_take
| {name:"auto",mode:"populated",out:copies($rank[:$auto_take];$sources;"auto")} as $auto
| [$r.pools[] | select(enabled) | . as $p | ($p.take|cap) as $take
   | [$rank[] | . as $row | select(.sites[$p.name] == true)
      | select($p.match.countries == null or ($p.match.countries|index($row.country)) != null)
      | select($p.match.allow_source_ids == null or ($p.match.allow_source_ids|index($sources[$row.tag].source_id)) != null)
      | select(($p.match.exclude_tags // []|index($row.tag)) == null)] [:$take] as $rows
   | if ($rows|length)>0 then {name:$p.name, domains:$p.domains,mode:"populated",out:copies($rows;$sources;$p.name)}
     elif $p.empty_policy == "block" then {name:$p.name,domains:$p.domains,mode:"blocked",
       out:[{tag:("pm-"+$p.name+"-blocked"),protocol:"blackhole",settings:{}}]}
     elif $p.empty_policy == "fallback" then empty else error("invalid empty policy") end] as $sites
| ([$auto]+$sites) as $pools
| ({type:"field",inboundTag:["pm-health-socks"],balancerTag:"auto",ruleTag:"pm:health"}) as $health
| ([$pools[].out[]]) as $outs
| ([$pools[] | select(.mode == "populated") |
    {tag:(if .name == "auto" then "auto" else .name end),selector:[.out[].tag],fallbackTag:.out[0].tag,strategy:{type:"leastPing"}}]) as $balancers
| ([$sites[] | select(.mode == "populated") | probe_rule(.)] + [$health]) as $before
| ([$sites[] | site_rule(.)]
    + (if ($r.default_pool.domains // [] | length) > 0 then
        [{type:"field",domain:$r.default_pool.domains,balancerTag:"auto",ruleTag:"pm:site:auto"}] else [] end)
    + [{type:"field",network:"tcp,udp",balancerTag:"auto",ruleTag:"pm:default"}]) as $after
| {inbounds:[health_in($d.health_port)],outbounds:$outs,rules:($before+$after),balancers:$balancers} as $managed
| .observatory = ((.observatory // {}) + {subjectSelector:(["pm-auto-"] + [$pools[] | "pm-" + .name + "-"]), probeURL:"https://www.gstatic.com/generate_204", probeInterval:"60s", enableConcurrency:true})
| ([$r.default_pool.name] + [$r.pools[].name]) as $managed_names
| .inbounds = merge_inbound(unmanage((.inbounds // []);($prev.inbounds // []);"inbound";$managed_names);($d.inbounds // []))
| .outbounds = unmanage((.outbounds // []);($prev.outbounds // []);"outbound";$managed_names)
| .routing.rules = merge_named(unmanage((.routing.rules // []);($prev.rules // []);"rule";$managed_names);($d.owner_rules // []);"ruleTag")
| .routing.balancers = unmanage((.routing.balancers // []);($prev.balancers // []);"balancer";$managed_names)
| if ($d.dns != null) then
    (if (((($d.dns.hosts // {})|length) == 0) and (((($d.dns.servers // [])|length) == 0))) then del(.dns)
     else .dns = (merge_dns((.dns // {});($d.dns | {hosts,servers} | with_entries(select(.value!=null)))) | if (($d.dns.servers // [])|length)==0 then .servers=[] else . end)
     end)
  else . end
| (.outbounds+$outs) as $all_out
| (.inbounds + $managed.inbounds) as $all_in
| if any(.inbounds[]; owner_port_conflict($d.health_port))
    then error("health port or internal inbound conflicts with owner inbound")
  elif (unique_tags((.inbounds+$managed.inbounds);"tag")|not)
    or (unique_tags((.outbounds+$outs);"tag")|not)
    or (unique_tags((.routing.rules+$managed.rules);"ruleTag")|not)
    or (unique_tags((.routing.balancers+$balancers);"tag")|not)
    then error("owner or managed tag collision")
  elif ([$all_in[] | objects | select((.port|type) == "number")
         | "\(.listen // ""):\(.port)"] | length != (unique|length))
    then error("inbound port collision")
  else . end
| .inbounds += $managed.inbounds
| .outbounds += $outs
| .routing.rules = ($before + .routing.rules + $after)
| .routing.balancers += $balancers
| if $ARGS.named.emit == "bundle" then {config:.,managed:$managed} else . end
