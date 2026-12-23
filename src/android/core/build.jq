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
# Only real proxy outbounds may enter a pool. Empty/unknown protocol values
# are refused as well, so a malformed descriptor cannot slip past the deny
# list, and a tampered selected row is held to this same check.
def proxy_protocol:
  . as $p
  | ($p|type)=="string" and ($p|length)>0
    and (($p | IN("blackhole","freedom","loopback","dns")) | not);
def proxy_outbound: (.protocol? // "") | proxy_protocol;
# A pool's selected rows are that pool's own measurements. The same node tag
# can be measured over two different relay legs (for example auto and a site
# pool) with different site/country/history results, so selected rows are
# validated on their own and never replaced by an auto row with the same tag.
def selected_rows($sel; $sources; $pool_name):
  if $sel == null then null
  elif ($sel|type) != "array" then error("invalid selected pool rows for pool " + $pool_name)
  elif any($sel[];
      (type != "object")
      or ((.tag|type) != "string")
      or ($sources[.tag] == null)
      or (($sources[.tag].outbound | proxy_outbound) | not)
      or (.measured == false)
      or (.eligible != true)
      or (has("score") and ((.score|type) != "number" or (.score|isfinite|not)
                            or .score < 0 or .score > 100))
    ) or (($sel|map(.tag)|length) != ($sel|map(.tag)|unique|length))
  then error("invalid selected pool rows for pool " + $pool_name)
  else $sel end;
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
# A base generation can hold owner rules that name the conventional direct or
# block outbound while its outbounds array lacks them. Xray refuses such a rule
# at load time ("non existing outTag"), so the referenced conventional outbound
# is added exactly once. Nothing else is synthesized, and a tag that is already
# present is left untouched.
def repair_conventional_outbounds:
  ([.routing.rules[]? | objects | .outboundTag? // empty] | unique) as $refs
  | (if (($refs | index("direct")) != null)
        and ([.outbounds[] | select(.tag == "direct")] | length) == 0
     then .outbounds += [{tag:"direct",protocol:"freedom",settings:{}}] else . end)
  | (if (($refs | index("block")) != null)
        and ([.outbounds[] | select(.tag == "block")] | length) == 0
     then .outbounds += [{tag:"block",protocol:"blackhole",settings:{}}] else . end);
# Optional second hop (relay). The device entry carries the *resolved* parameters
# for the pools it selected; the controller has already replaced the profile
# reference, so there is no lookup here and no profile name reaches a device.
# An absent entry - or one with enabled false - means "off" and changes nothing.
def relay_params($d; $name):
  ($d.pool_relays // {})[$name] as $entry
  | if ($entry | type) != "object" or ($entry.enabled // false) != true then null
    elif ($entry.relay | type) != "object" then error("relay parameters missing for pool " + $name)
    elif ([$entry.relay.host, $entry.relay.method, $entry.relay.password]
          | any(.[]; (type != "string") or (length == 0)))
      then error("relay parameters invalid for pool " + $name)
    elif ($entry.relay.port | type) != "number"
         or $entry.relay.port < 1 or $entry.relay.port > 65535
      then error("relay port invalid for pool " + $name)
    elif $entry.relay.protocol != "shadowsocks"
         or ($entry.relay.network // "tcp") != "tcp"
      then error("relay protocol invalid for pool " + $name)
    else $entry.relay | .network = (.network // "tcp") end;
def landing_tag($pool; $i): "pm-" + $pool + "-" + ($i|tostring);
def hop_tag($pool; $i): "pm--hop-" + $pool + "-" + ($i|tostring);
# The first hop is the selected node's own outbound under a reserved tag; the
# selector prefix of every pool must not match it (hence the doubled dash).
def relay_hop($node; $pool; $i): $node | .tag = hop_tag($pool; $i);
# The landing outbound dials through its hop: the hop reaches the relay's
# address and never holds the landing key.
def relay_landing($relay; $pool; $i):
  {tag:landing_tag($pool; $i), protocol:$relay.protocol,
   settings:{servers:[{address:$relay.host, port:$relay.port,
                       method:$relay.method, password:$relay.password}]},
   streamSettings:{network:($relay.network // "tcp"), sockopt:{dialerProxy:hop_tag($pool; $i)}}};
# QUIC/UDP is not carried by the relay leg. A pool with an explicit domain
# list scopes the block to those domains; the auto pool has none, so its rule
# uses network:udp alone (a domain:null rule is invalid Xray config). Owner
# rules are ordered before every managed rule, so an owner UDP rule still wins.
def relay_udp($p):
  {type:"field", network:"udp", outboundTag:"block",
   ruleTag:("pm:relay-udp:" + $p.name)}
  + (if ($p.domains | type) == "array" and ($p.domains | length) > 0
     then {domain:$p.domains} else {} end);

one($snapshot) as $s | one($measurements) as $m | one($rules) as $r | one(one($devices).devices) as $d
| (if $ARGS.named.owned == null then {} else one($ARGS.named.owned) end) as $prev
| if (($m|type)!="array") or (type!="object") or (($d|type)!="object")
     or (($d.inbounds // []|type)!="array") or (($d.owner_rules // []|type)!="array")
     or (($d.dns // {}|type)!="object") or (($d.dns // {})|has("ref"))
  then error("invalid build input or unresolved device fragment") else . end
| INDEX($s.nodes[]; .tag) as $sources
| [$m[] | select(.eligible == true) ] as $eligible
| if any($eligible[]; (.tag|type)!="string" or (.score|type)!="number" or (.score|isfinite|not)
                     or .score < 0 or .score > 100 or ($sources[.tag] == null))
     or (unique_tags($eligible; "tag")|not)
  then error("invalid eligible score rows") else . end
| ($eligible
   | map(select(.tag as $t | $sources[$t].outbound | proxy_outbound))
   | sort_by([-(.score), .tag])) as $rank
| if ($rank|length) == 0 then error("no eligible measured proxy nodes") else . end
| (if ($m[0]|type)=="object" then $m[0].selected? else null end) as $selected_map
| if $selected_map != null and ($selected_map|type)!="object"
  then error("invalid selected pool map") else . end
| ($r.default_pool.take | cap) as $auto_take
| {name:"auto",mode:"populated",out:copies($rank[:$auto_take];$sources;"auto")} as $auto
| [$r.pools[] | select(enabled) | . as $p
   | ($p.filter // "site") as $filter
   | if ($filter | IN("site", "none") | not) then error("invalid pool filter") else . end
   | ($p.take|cap) as $take
   # filter:none skips the site probe and every country/source filter: the pool
   # takes the same rows as the auto pool, so "none + relay" is exactly "auto
   # members over the relay chain".
    | ($selected_map[$p.name] // null) as $sel
    | (if $sel == null then $rank
       else selected_rows($sel; $sources; $p.name) end) as $pool_rank
    | (if $filter == "none" then $pool_rank[:$take]
      else [$pool_rank[] | . as $row | select(.sites[$p.name] == true)
      | select($p.match.countries == null or ($p.match.countries|index($row.country)) != null)
      | select($p.match.allow_source_ids == null or ($p.match.allow_source_ids|index($sources[$row.tag].source_id)) != null)
      | select(($p.match.exclude_tags // []|index($row.tag)) == null)] [:$take] end) as $rows
   | if ($rows|length)>0 then {name:$p.name, domains:$p.domains,mode:"populated",
       probe:($filter != "none"), out:copies($rows;$sources;$p.name)}
     elif $p.empty_policy == "block" then {name:$p.name,domains:$p.domains,mode:"blocked",
       out:[{tag:("pm-"+$p.name+"-blocked"),protocol:"blackhole",settings:{}}]}
     elif $p.empty_policy == "fallback" then empty else error("invalid empty policy") end] as $sites
| ([$auto]+$sites) as $pools
| (reduce $pools[] as $p ({pools:[],hops:[],udp:[]};
    relay_params($d; $p.name) as $relay
    | if $relay == null or $p.mode != "populated" then .pools += [$p]
      else
        [$p.out | to_entries[] | .key as $i
         | relay_hop(.value; $p.name; $i)] as $hops
        | .hops += $hops
        | .pools += [$p | .out = [$p.out | to_entries[] | .key as $i
                                   | relay_landing($relay; $p.name; $i)]]
        # QUIC/UDP is not carried by the relay leg: without an explicit block the
        # application would reach the target directly and leak the first hop.
        | .udp += [relay_udp($p)]
      end)) as $relay_layer
| $relay_layer.pools as $pools
| ({type:"field",inboundTag:["pm-health-socks"],balancerTag:"auto",ruleTag:"pm:health"}) as $health
| ([$relay_layer.hops[]] + [$pools[].out[]]) as $outs
| ([$pools[] | select(.mode == "populated") |
    {tag:(if .name == "auto" then "auto" else .name end),selector:[.out[].tag],fallbackTag:.out[0].tag,strategy:{type:"leastPing"}}]) as $balancers
| ([$sites[] | select(.mode == "populated" and .probe) | probe_rule(.)] + [$health]) as $before
| (($relay_layer.udp) + [$sites[] | site_rule(.)]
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
| repair_conventional_outbounds
| if $ARGS.named.emit == "bundle" then {config:.,managed:$managed} else . end
