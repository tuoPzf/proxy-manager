#!/bin/sh
# Read-only per-member health probe for an applied configuration.
#
# Usage: check-pools.sh CONFIG RULES [socks5h://127.0.0.1:PORT]
#
# Exit states:
#   0 = every enabled pool reached its minimum available member count
#   2 = degraded, *only* for a provable expected fail-closed empty pool while
#       no real failure occurred (mode=blocked/status=empty)
#   1 = a real failure: a pool fell below its minimum available count, a
#       populated pool is unverified, or the isolated probe itself failed
#
# Member checks are independent: a private temporary Xray instance carries one
# dedicated loopback SOCKS inbound per member, routed directly to that member's
# outbound (including a relay hop when the member uses one). No request goes
# through a production balancer or the observatory. Workers are bounded by
# HEALTH_PROBE_WORKERS so the probe never starts dozens of Xray processes or
# curls at once.
#
# Thresholds (initial policy):
#   members 1 -> 1, 2 -> 1, 3 -> 2, 4 -> 2
#
# Output keeps the v2 HEALTH/POOLS/PROTECTED shape and adds per-member evidence:
#   HEALTH openai=... claude=... local=...
#   MEMBER <pool> <tag> status=ok|unreachable code=NNN
#   SITE <name> mode=... path=... status=... available=N required=M
set -u
start_epoch=$(date +%s 2>/dev/null || echo 0)
case $start_epoch in ''|*[!0-9]*) start_epoch=0 ;; esac
budget=${HEALTH_TIMEOUT:-${V11_HEALTH_TIMEOUT:-60}}
case $budget in ''|*[!0-9]*) budget=60 ;; esac
[ "$budget" -ge 1 ] || budget=1
if [ "$start_epoch" -gt 0 ]; then
    deadline=$((start_epoch + budget - 1))
else
    deadline=0
fi
JQ=${JQ:-jq}
CURL=${CURL:-curl}
XRAY=${XRAY:-xray}
SS=${SS:-ss}
fail() { printf '%s\n' 'HEALTH openai=unknown claude=unknown local=invalid'; exit 1; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail
cfg=$1 rules=$2
port=$("$JQ" -er '[.inbounds[] | select(.tag=="pm-health-socks")] | select(length==1) | .[0]
    | select(.listen=="127.0.0.1" and .protocol=="socks" and .settings.auth=="noauth" and .settings.udp==false)
    | .port | select(type=="number" and floor==. and .>=1 and .<=65535)' "$cfg" 2>/dev/null) || fail
proxy=socks5h://127.0.0.1:$port
[ "${3:-$proxy}" = "$proxy" ] || fail
for tool in "$JQ" "$CURL" "$XRAY" "$SS"; do
    command -v "$tool" >/dev/null 2>&1 || fail
done

workers=${HEALTH_PROBE_WORKERS:-2}
case $workers in ''|*[!0-9]*) fail ;; esac
[ "$workers" -ge 1 ] && [ "$workers" -le 8 ] || fail

tmp_root=${TMPDIR:-/tmp}
umask 077
tmp=$(mktemp -d "$tmp_root/pm-health.XXXXXXXX") || fail
chmod 700 "$tmp" || { rm -rf -- "$tmp"; fail; }
xray_pid=
worker_pids=
cleanup() {
    status=$?
    trap - 0 HUP INT TERM
    if [ -n "$xray_pid" ] && kill -0 "$xray_pid" 2>/dev/null; then
        kill -TERM "$xray_pid" 2>/dev/null || :
        n=0
        while kill -0 "$xray_pid" 2>/dev/null && [ "$n" -lt 20 ]; do
            sleep 0.1; n=$((n+1))
        done
        kill -KILL "$xray_pid" 2>/dev/null || :
        wait "$xray_pid" 2>/dev/null || :
    fi
    for worker_pid in $worker_pids; do
        kill -TERM "$worker_pid" 2>/dev/null || :
    done
    for worker_pid in $worker_pids; do
        wait "$worker_pid" 2>/dev/null || :
    done
    rm -rf -- "$tmp" 2>/dev/null || :
    exit "$status"
}
trap cleanup 0
trap 'exit 143' HUP INT TERM

# Structural plan. Every enabled pool is accounted for; populated pools expose
# their exact member tags, and fallback pools use the auto members they really
# traverse. The plan is validated before any probe starts.
plan=$("$JQ" -er --slurpfile r "$rules" '
  def one: select(length==1)|.[0];
  def https: if type=="string" and startswith("https://") then . else error("invalid probe URL") end;
  def prefix($n): "pm-"+$n+"-";
  def bal($c;$n): [$c.routing.balancers[]? | select(.tag==$n)] | one;
  def sel($c;$n):
    bal($c;$n)
    | select((.strategy.type // "") == "leastPing" and (.selector|type)=="array" and (.selector|length)>=1)
    | select(all(.selector[]; (type=="string") and startswith(prefix($n))))
    | select(.fallbackTag == .selector[0])
    | .selector;
  def members($c;$n):
    [$c.outbounds[]? | select((.tag|type)=="string")
     | select(.tag|startswith(prefix($n)))
     | select(.protocol != "blackhole" and .tag != ("pm-"+$n+"-blocked"))];
  def covered($url;$domains):
    ($url|capture("^https://(?<h>[^/:]+)").h) as $h
    | ($domains|type)=="array" and any($domains[]; . as $d
        | if ($d|startswith("domain:")) then ($d|ltrimstr("domain:")) as $x | $h==$x or ($h|endswith("."+$x))
          elif ($d|startswith("full:")) then $h==($d|ltrimstr("full:"))
          else $h==$d or ($h|endswith("."+$d)) end);
  def minavail($n):
    if $n==1 then 1 elif $n==2 then 1 elif $n==3 or $n==4 then 2
    else error("invalid member count") end;
  . as $c | ($r|one) as $p
  | select(($p.pools|type)=="array")
  | ([$c.routing.rules[]? | .ruleTag] | index("pm:health")) as $health_ix
  | select($health_ix != null)
  | ($p.probe.latency_url | https) as $lat
  | sel($c;"auto") as $auto_sel
  | [$auto_sel[] as $t | $c.outbounds[] | select(.tag==$t and .protocol!="blackhole") | .tag] as $auto_tags
  | if ($auto_tags|length) != ($auto_sel|length) then error("auto member missing") else . end
  | if ($auto_tags|length)<1 or ($auto_tags|length)>4 then error("invalid auto member count") else . end
  | {
      latency: $lat,
      auto: {name:"auto",mode:"auto",probe:"latency",num:($auto_tags|length),
             display_num:($auto_tags|length),required:minavail($auto_tags|length),
             filter:"none",url:$lat,codes:["200","204"],covered:true,members:$auto_tags},
      sites: [
        $p.pools[] | select(.enabled != false) | . as $s | $s.name as $n
        | ("pm:site:"+$n) as $rt
        | ([$c.routing.rules[]? | select(.ruleTag==$rt)]) as $rule
        | (members($c;$n)) as $m
        | ([$c.routing.rules[]? | select(.ruleTag==("pm:probe:"+$n))]) as $pr
        | ($s.site.url | https) as $surl
        | ($s.site.codes | map(floor|tostring)) as $codes
        | if ($rule|length)==0 then
            if ($s.empty_policy // "fallback") == "block" then error("missing fail-closed site rule")
            else
              {name:$n,mode:"fallback",probe:"auto",num:($auto_tags|length),
               display_num:0,required:minavail($auto_tags|length),
               filter:($s.filter // "site"),url:$surl,codes:$codes,
               covered:covered($surl; ($s.domains // [])),members:$auto_tags}
            end
          elif ($rule|length)!=1 then error("invalid site rule count")
          elif (($rule[0]|keys) - ["type","domain","balancerTag","outboundTag","ruleTag"] | length)!=0
          then error("invalid site rule shape")
          elif (($rule[0].balancerTag // null) == $n) then
            if ($m|length)==0 then error("populated pool without members")
            elif ($m|length)>4 then error("invalid member count")
            elif ((sel($c;$n)|sort) != ($m|map(.tag)|sort)) then error("selector does not cover members")
            else
              {name:$n,mode:"populated",
               probe:(if ($pr|length)==0 then "none"
                      elif ($pr|length)==1 and $pr[0].inboundTag==["pm-health-socks"]
                           and $pr[0].balancerTag==$n and $pr[0].domain==$rule[0].domain
                           and (([$c.routing.rules[]? | .ruleTag] | index("pm:probe:"+$n)) < $health_ix)
                           then "path" else error("invalid probe path") end),
               num:($m|length),display_num:($m|length),required:minavail($m|length),
               filter:($s.filter // "site"),
               url:(if ($s.filter // "site") == "none" then $lat else $surl end),
               codes:(if ($s.filter // "site") == "none" then ["200","204"] else $codes end),
               covered:covered($surl; ($s.domains // [])),members:($m|map(.tag))}
            end
          elif (($rule[0].outboundTag // null) == ("pm-"+$n+"-blocked"))
               and ([$c.outbounds[]? | select(.tag==("pm-"+$n+"-blocked") and .protocol=="blackhole")]|length)==1
               and ($m|length)==0 then
            {name:$n,mode:"blocked",probe:"none",num:0,display_num:0,required:0,
             filter:($s.filter // "site"),url:$surl,codes:$codes,covered:true,members:[]}
          else error("invalid site rule") end
      ]
    }
' "$cfg" 2>/dev/null) || fail
printf '%s\n' "$plan" > "$tmp/plan.json" || fail

"$JQ" -r '
  ([.auto] + .sites)[] | . as $u
  | [$u.name,$u.mode,$u.probe,($u.num|tostring),($u.required|tostring),$u.filter,
     $u.url,($u.codes|join(",")),(if $u.covered then "true" else "false" end),
     ($u.display_num|tostring)] | @tsv
' "$tmp/plan.json" > "$tmp/units.tsv" || fail
"$JQ" -r --argjson base 0 '
  ([.auto] + .sites)[] | . as $u | select(($u.members|length)>0)
  | range(0; ($u.members|length)) as $i
  | [$u.name,$u.members[$i],$u.url,($u.codes|join(","))] | @tsv
' "$tmp/plan.json" > "$tmp/tasks.raw" || fail
awk -F '\t' '{printf "%d\t%s\n", NR, $0}' "$tmp/tasks.raw" > "$tmp/tasks.tsv" || fail
task_count=$(wc -l < "$tmp/tasks.tsv" | tr -d ' ') || fail

window_start=${SAMPLE_PORT_WINDOW_START:-}
window_end=${SAMPLE_PORT_WINDOW_END:-}
select_window() {
    count=$1
    "$SS" -ltn > "$tmp/listeners" 2>/dev/null || return 1
    reserved=
    if [ -r /proc/sys/net/ipv4/ip_local_reserved_ports ]; then
        IFS= read -r reserved < /proc/sys/net/ipv4/ip_local_reserved_ports || reserved=
    fi
    awk -v count="$count" -v hp="$port" -v reserved="$reserved" -v seed="$$" \
        -v win_start="$window_start" -v win_end="$window_end" '
        $1=="LISTEN" { n=split($4,a,":"); busy[a[n]]=1 }
        END {
            busy[hp]=1
            nr=split(reserved, rr, ",")
            for(i=1;i<=nr;i++) {
                nf=split(rr[i], range, "-")
                if (range[1]<1 || range[1]>65535 || nf>2 ||
                    (nf==2 && (range[2]<range[1] || range[2]>65535))) exit 1
                end=(nf==2 ? range[2] : range[1])
                for(p=range[1];p<=end;p++) busy[p]=1
            }
            slots=int((win_end-win_start)/count)
            if (slots<1) exit 1
            for(i=0;i<slots;i++) {
                base=win_start+((seed+i)%slots)*count
                for(j=0;j<count && !busy[base+j];j++) {}
                if(j==count) {print base; exit 0}
            }
            exit 1
        }' "$tmp/listeners"
}

base=0
probe_limit=8
if [ "$task_count" -gt 0 ]; then
    case $window_start in ''|*[!0-9]*) fail ;; esac
    case $window_end in ''|*[!0-9]*) fail ;; esac
    [ "$window_start" -ge 1024 ] && [ "$window_end" -le 65536 ] &&
        [ "$window_end" -gt "$window_start" ] || fail
    base=$(select_window "$task_count") || fail
    now_epoch=$(date +%s 2>/dev/null || echo 0)
    case $now_epoch in ''|*[!0-9]*) now_epoch=0 ;; esac
    remain=$budget
    if [ "$deadline" -gt 0 ] && [ "$now_epoch" -gt 0 ]; then
        remain=$((deadline - now_epoch))
        [ "$remain" -ge 1 ] || remain=1
    fi
    usable=$((remain * 3 / 4))
    [ "$usable" -ge 1 ] || usable=1
    waves=$(( (task_count + workers - 1) / workers ))
    if [ "$waves" -gt "$usable" ]; then
        workers=$(( (task_count + usable - 1) / usable ))
        [ "$workers" -ge 1 ] || workers=1
        [ "$workers" -le 8 ] || workers=8
        waves=$(( (task_count + workers - 1) / workers ))
    fi
    probe_limit=$((usable / waves))
    [ "$probe_limit" -ge 1 ] || probe_limit=1
    [ "$probe_limit" -le 8 ] || probe_limit=8
    connect_timeout=$((probe_limit < 4 ? probe_limit : 4))
fi

secret=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n') || fail
case $secret in *[!0-9a-f]*) fail ;; esac
[ "${#secret}" -eq 48 ] || fail
printf 'proxy-user = "probe:%s"\n' "$secret" > "$tmp/curl.conf" || fail
printf '%s\n' "$secret" > "$tmp/secret" || fail

if [ "$task_count" -gt 0 ]; then
    "$JQ" -n -c --arg base "$base" --rawfile tasks "$tmp/tasks.tsv" '
      ($tasks | split("\n") | map(select(length>0)) | map(split("\t"))) as $rows
      | [$rows[] | {idx:(.[0]|tonumber),pool:.[1],tag:.[2],url:.[3],codes:.[4],
          port:(($base|tonumber)+(.[0]|tonumber)-1),
          inbound:("pm-health-probe-"+(.[0]))}]
    ' > "$tmp/probe-tasks.json" || fail
    "$JQ" -c -n --slurpfile cfg "$cfg" --slurpfile spec "$tmp/probe-tasks.json" \
        --arg secret "$secret" '
      def closure($all; $t):
        ($all[] | select(.tag == $t)) as $o
        | (($o.streamSettings.sockopt.dialerProxy? // null)) as $d
        | if $d != null then [$o] + closure($all; $d) else [$o] end;
      $cfg[0] as $c | $spec[0] as $ts
      | ([$ts[].tag] | unique) as $tags
      | [$tags[] as $t | closure($c.outbounds; $t)[]] | unique_by(.tag) as $outs
      | {log:{loglevel:"none"},
         inbounds:[$ts[] | {tag:.inbound,listen:"127.0.0.1",port:.port,protocol:"socks",
                   settings:{auth:"password",accounts:[{user:"probe",pass:$secret}],udp:false}}],
         outbounds:$outs,
         routing:{rules:[$ts[] | {type:"field",inboundTag:[.inbound],outboundTag:.tag}]}}
        + (if (($c.dns|type)=="object") and (($c.dns|length)>0) then {dns:$c.dns} else {} end)
    ' > "$tmp/probe.json" || fail

    XRAY_LOCATION_ASSET=${XRAY_LOCATION_ASSET:-} "$XRAY" run -config "$tmp/probe.json" \
        >/dev/null 2>&1 < /dev/null &
    xray_pid=$!

    tab=$(printf '\t')
    need=
    while IFS="$tab" read -r idx pname tag url codes; do
        [ -n "$idx" ] || continue
        hex=$(printf '%04X' "$((base + idx - 1))") || fail
        need="${need}${need:+,}:$hex"
    done < "$tmp/tasks.tsv"
    wait_tries=0
    while [ "$wait_tries" -lt 30 ]; do
        if ! kill -0 "$xray_pid" 2>/dev/null; then break; fi
        if [ "$deadline" -gt 0 ]; then
            _wnow=$(date +%s 2>/dev/null || echo "$start_epoch")
            case $_wnow in ''|*[!0-9]*) _wnow=$start_epoch ;; esac
            [ "$_wnow" -lt "$deadline" ] || break
        fi
        if awk -v need="$need" '
            BEGIN { n=split(need,a,","); for(i=1;i<=n;i++) want[a[i]]=1 }
            $4=="0A" { n=split($2,b,":"); key=":" b[2]; if (key in want) seen[key]=1 }
            END { for(k in want) if(!(k in seen)) exit 1 }
        ' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then break; fi
        sleep 0.1
        wait_tries=$((wait_tries + 1))
    done

    slot=0
    while [ "$slot" -lt "$workers" ]; do
        awk -F '\t' -v w="$workers" -v s="$slot" 'NR % w == s' "$tmp/tasks.tsv" \
            > "$tmp/worker.$slot.tsv" || fail
        (
            curl_pid=
            trap 'if [ -n "$curl_pid" ]; then kill -TERM "$curl_pid" 2>/dev/null || :; fi; exit 143' HUP INT TERM
            IFS="$tab"
            while IFS="$tab" read -r idx pname tag url codes; do
                [ -n "$idx" ] || continue
                p=$((base + idx - 1))
                limit=$probe_limit
                if [ "$deadline" -gt 0 ]; then
                    _now=$(date +%s 2>/dev/null || echo "$now_epoch")
                    case $_now in ''|*[!0-9]*) _now=$now_epoch ;; esac
                    _remain=$((deadline - _now))
                    if [ "$_remain" -lt 1 ]; then
                        printf '%s\t%s\t%s\t%s\t%s\n' "$pname" "$tag" no 000 124 \
                            > "$tmp/result.$idx"
                        continue
                    fi
                    [ "$limit" -le "$_remain" ] || limit=$_remain
                    [ "$limit" -ge 1 ] || limit=1
                fi
                rc=0
                "$CURL" --disable --config "$tmp/curl.conf" --globoff --noproxy '' \
                    --proxy "socks5h://127.0.0.1:$p" --proto '=https' \
                    --connect-timeout "$connect_timeout" --max-time "$limit" \
                    -sS -o /dev/null -w '%{http_code}' -- "$url" \
                    > "$tmp/code.$idx" 2>/dev/null &
                curl_pid=$!
                wait "$curl_pid" || rc=$?
                curl_pid=
                code=$(cat "$tmp/code.$idx" 2>/dev/null) || code=
                case $code in [0-9][0-9][0-9]) ;; *) code=000 ;; esac
                ok=no
                if [ "$rc" -eq 0 ]; then
                    case ",$codes," in *",$code,"*) ok=yes ;; esac
                fi
                printf '%s\t%s\t%s\t%s\t%s\n' "$pname" "$tag" "$ok" "$code" "$rc" \
                    > "$tmp/result.$idx"
            done < "$tmp/worker.$slot.tsv"
        ) &
        worker_pids="$worker_pids $!"
        slot=$((slot + 1))
    done
    for worker_pid in $worker_pids; do
        wait "$worker_pid" || fail
    done
    worker_pids=
    if kill -0 "$xray_pid" 2>/dev/null; then
        kill -TERM "$xray_pid" 2>/dev/null || :
        n=0
        while kill -0 "$xray_pid" 2>/dev/null && [ "$n" -lt 20 ]; do
            sleep 0.1; n=$((n+1))
        done
        kill -KILL "$xray_pid" 2>/dev/null || :
    fi
    wait "$xray_pid" 2>/dev/null || :
    xray_pid=
fi

openai=unknown claude=unknown extra= pools= details= unv=
tab=$(printf '\t')
result=0
auto_status=healthy
while IFS="$tab" read -r name mode pkind num required pfilter url codes covered dispnum; do
    [ -n "$name" ] || continue
    status=
    available=0
    if [ -f "$tmp/tasks.tsv" ]; then
        while IFS="$tab" read -r idx pname tag turl tcodes; do
            [ -n "$idx" ] || continue
            [ "$pname" = "$name" ] || continue
            if [ -f "$tmp/result.$idx" ]; then
                IFS="$tab" read -r rp rtag ok code rc < "$tmp/result.$idx" || :
                [ "${ok:-no}" = yes ] && available=$((available + 1))
                details="${details:+$details\n}MEMBER $name $tag status=$([ "${ok:-no}" = yes ] && echo ok || echo unreachable) code=${code:-000}"
            else
                details="${details:+$details\n}MEMBER $name $tag status=unreachable code=000"
            fi
        done < "$tmp/tasks.tsv"
    fi
    case $mode in
        blocked)
            status=empty
            [ "$result" -ne 0 ] || result=2
            ;;
        auto)
            if [ "$available" -ge "$required" ]; then status=healthy
            else status=unreachable; result=1; fi
            auto_status=$status
            ;;
        fallback)
            if [ "$available" -ge "$required" ]; then status=fallback
            else status=unreachable; result=1; fi
            ;;
        populated)
            if [ "$pfilter" != none ]; then
                if [ "$pkind" != path ] || [ "$covered" != true ]; then
                    status=unverified
                    unv="$unv $name"
                    result=1
                elif [ "$available" -ge "$required" ]; then
                    status=healthy
                else
                    status=unreachable
                    result=1
                fi
            else
                if [ "$available" -ge "$required" ]; then status=healthy
                else status=unreachable; result=1; fi
            fi
            ;;
        *) fail ;;
    esac
    [ "$name" = auto ] || {
        pools="$pools $name=$dispnum/0"
        details="${details:+$details\n}SITE $name mode=$mode path=$pkind status=$status available=$available required=$required"
        case $name in
            openai) openai=$status ;;
            claude) claude=$status ;;
            *) extra="$extra $name=$status" ;;
        esac
    }
done < "$tmp/units.tsv"
local_status=$auto_status
printf 'HEALTH openai=%s claude=%s local=%s\n' "$openai" "$claude" "$local_status"
[ -z "$details" ] || printf '%b\n' "$details"
[ -z "$pools" ] || printf 'POOLS%s\n' "$pools"
[ -z "$extra" ] || printf 'PROTECTED%s\n' "$extra"
[ -z "$unv" ] || printf 'UNVERIFIED%s\n' "$unv"
exit "$result"
