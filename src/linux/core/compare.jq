# Private plan: never export node descriptors or path identities in receipts.
def one($x): if ($x|length)==1 then $x[0] else error("expected one document") end;
def canonical: walk(if type=="object" then to_entries|sort_by(.key)|from_entries else . end);
# A pool member must be a real proxy outbound. The reserved non-proxy
# protocols can never be ranked into a pool or carried through a relay leg.
def proxy_protocol:
  . as $p
  | ($p|type)=="string" and ($p|length)>0
    and (($p | IN("blackhole","freedom","loopback","dns")) | not);
def proxy_node: (.outbound.protocol? // "") | proxy_protocol;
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
def landing_relay($r):
  {protocol:$r.protocol,
   settings:{servers:[{address:$r.host,port:$r.port,method:$r.method,password:$r.password}]},
   streamSettings:{network:($r.network // "tcp")}};
def path_node($hop;$landing):
  if ($hop.protocol|type)!="string" then error("missing proxy hop") else
  {outbound:($hop|.tag="probe-hop")} +
  (if $landing==null then {} else {landing:($landing|.tag="probe-exit"|
    .streamSettings.sockopt.dialerProxy="probe-hop")} end) | canonical end;
def candidate($node;$relay):
  if $relay==null then path_node($node.outbound;null)
  else path_node($node.outbound;landing_relay($relay)) end;
def current($active;$name):
  INDEX($active.outbounds[]?;.tag) as $outs
  | [$active.routing.balancers[]? | select(.tag==$name) | .selector[]
    | . as $tag | select(startswith("pm-"+$name+"-"))
    | $outs[$tag] as $exit | $exit.streamSettings.sockopt.dialerProxy as $hop
    | if $hop==null then path_node($exit;null) else path_node($outs[$hop];$exit) end];
def prepare($s;$a;$r;$d):
  ([$r.default_pool + {name:"auto",filter:"none"}] + [$r.pools[]|select(.enabled!=false)]) as $rules
  | [$rules[] as $p | (relay_params($d;$p.name)) as $relay
      | current($a;$p.name) as $members
      | {rule:$p,old:((if $members==[] and $p.name!="auto" and
          any($a.routing.rules[]?;.ruleTag=="pm:default" and .balancerTag=="auto") and
          all($a.routing.rules[]?;.ruleTag!=("pm:site:"+$p.name))
          then current($a;"auto") else $members end) | map(.probe_dns=(($a.dns//{})|canonical))),
      new:[$s.nodes[]|{tag,source_id,path:(candidate(.;$relay)|
          .probe_dns=(($d.dns//{})|canonical))}]}] as $pools
  | if $a!=null and ($pools[0].old|length)==0 then error("missing active pool") else . end
  | [$pools[].new[].path] as $new | [$pools[].old[]] as $old
  | (reduce ([$new,$old]|transpose[][]|select(.!=null)) as $node
      ({ids:{},nodes:[]}; ($node|tojson) as $key |
       if .ids[$key]!=null then . else ("probe-"+(.nodes|length|tostring)) as $id
       | .ids[$key]=$id | .nodes+=[$node+{tag:$id}] end)) as $paths
  | {snapshot:($s|.nodes=$paths.nodes),pools:[$pools[]|
      .old |= map($paths.ids[tojson]) | .new |= map(.path=$paths.ids[.path|tojson])]};

def mean: if length==0 then 0 else sort|add/length end;
# One bounded 0..100 score shared by the device ranking and the comparison:
# 60 reliability, 25 latency, 15 throughput. Higher is strictly better.
def quality:
  if .eligible!=true then 0 else
  60*.reliability + 25/(1+.rtt/0.5) + 15/(1+1048576/.speed) end;
def allowed($p):
  $p.filter=="none" or (.sites[$p.name]==true and
    (.country as $c | $p.match.countries==null or ($p.match.countries|index($c))!=null));
def pool($p;$rows;$nodes):
  . as $paths
  | [.new[] as $n | $rows[$n.path]
      | select(.eligible and allowed($p) and (($nodes[$n.path]|proxy_node)==true))
      | select($p.filter=="none" or
        (($p.match.allow_source_ids==null or ($p.match.allow_source_ids|index($n.source_id))!=null)
        and (($p.match.exclude_tags//[]|index($n.tag))==null)))
      | .tag=$n.tag | .score=quality]
    | sort_by([-(.score),.tag]) | .[:$p.take] as $chosen
  | {name:$p.name,chosen:$chosen,candidate:($chosen|map(quality)|mean),
     current:([$paths.old[] | . as $id | $rows[$id]
       | if (($nodes[$id]|proxy_node)==true and allowed($p)) then quality else 0 end]|mean)};
def decide($plan;$m):
  if ($m|type)!="array" or ($m|map(.tag)|sort)!=($plan.snapshot.nodes|map(.tag)|sort)
    or any($m[]; .measured!=true or (.eligible|type)!="boolean" or
      (.reliability|type)!="number" or .reliability<0 or .reliability>1 or
      (.eligible and ((.rtt|type)!="number" or .rtt<=0 or (.speed|type)!="number" or .speed<=0)))
  then error("incomplete comparison") else . end
  | INDEX($m[];.tag) as $rows
  | INDEX($plan.snapshot.nodes[];.tag) as $nodes
  | [$plan.pools[] | pool(.rule;$rows;$nodes)] as $pools
  | if $plan.pools[0].old==[] and $pools[0].chosen==[] then error("no usable initial snapshot") else . end
  | (if $pools[0].chosen==[] then 0 else
      [$pools|to_entries[] | .value as $pool | $plan.pools[.key].rule as $rule
       | if $pool.chosen==[] and $rule.empty_policy=="fallback" then
           ($pools[0].chosen|map(if allowed($rule) then quality else 0 end)|mean)
         else $pool.candidate end] | mean end) as $new
  | ($pools|map(.current)|mean) as $old
  | ($pools|map({key:.name,value:.chosen})|from_entries) as $selected
  | {measurements:([$pools[0].chosen | to_entries[] |
       if .key==0 then .value + {selected:$selected} else .value end]),
     comparison:{candidate:$new,current:$old,decision:(if $new>$old then "apply" else "keep" end)}};
$ARGS.named as $args |
if $phase=="prepare" then prepare(one($args.snapshot);one($args.active);one($args.rules);one($args.device))
elif $phase=="decide" then decide(one($args.plan);one($args.measurements))
else error("invalid comparison phase") end
