#!/bin/sh
# One probe at a time; no live configuration, daemon, or platform-service writes.
# The caller owns the inbox and both parent directories and checks the exit code.
set -efu
umask 077
LC_ALL=C; export LC_ALL

usage() {
    printf '%s\n' 'Usage: sample.sh --inbox DIR --device ID --out DIR --work DIR [--health-port N] [--state DIR] [--run-id ID] [--shard I/K]' >&2
    exit 2
}
fail() { printf 'sample: %s\n' "$1" >&2; exit 1; }
inbox= device= health_port= out= work= state= run_id= shard=
while [ "$#" -ne 0 ]; do
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    case $1 in
        --inbox) [ -z "$inbox" ] || usage; inbox=$2 ;;
        --device) [ -z "$device" ] || usage; device=$2 ;;
        --health-port) [ -z "$health_port" ] || usage; health_port=$2 ;;
        --out) [ -z "$out" ] || usage; out=$2 ;;
        --work) [ -z "$work" ] || usage; work=$2 ;;
        --state) [ -z "$state" ] || usage; state=$2 ;;
        --run-id) [ -z "$run_id" ] || usage; run_id=$2 ;;
        --shard) [ -z "$shard" ] || usage; shard=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$inbox" ] && [ -n "$device" ] && [ -n "$out" ] && [ -n "$work" ] || usage
# --shard I/K visits only the snapshot indices I, I+K, I+2K, ... The row key
# stays the original global index and the port slot is local to this shard, so
# K shards over disjoint windows recombine into exactly one run's rows.
shard_i=0 shard_k=1
if [ -n "$shard" ]; then
    case $shard in */*) ;; *) usage ;; esac
    shard_i=${shard%%/*}
    shard_k=${shard#*/}
    case $shard_i in ''|*[!0-9]*) usage ;; esac
    case $shard_k in ''|*[!0-9]*) usage ;; esac
    [ "$shard_k" -ge 1 ] && [ "$shard_i" -lt "$shard_k" ] || usage
fi
abspath() { case $1 in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac; }
inbox=$(abspath "$inbox"); out=$(abspath "$out"); work=$(abspath "$work")
JQ=${JQ:-jq} XRAY=${XRAY:-xray} CURL=${CURL:-curl} SS=${SS:-ss}
for tool in "$JQ" "$XRAY" "$CURL" "$SS"; do
    command -v "$tool" >/dev/null 2>&1 || fail missing-dependency
done
[ -r /proc/$$/stat ] || fail process-identity-unavailable
core=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || fail core-directory
validator=$core/validate.sh
[ -r "$validator" ] || fail missing-input-validator

pid= ticks= w= stage= cancelled=0 probe_addr=
proc_stat() {
    # Strip the parenthesized comm field, which can contain spaces and parentheses.
    awk '{ sub(/^.*\) /, ""); if (NF >= 20) print $1, $20 }' "/proc/$1/stat" 2>/dev/null
}
probe_alive() {
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
    if ! state_ticks=$(proc_stat "$pid"); then
        kill -0 "$pid" 2>/dev/null && return 2
        return 1
    fi
    case $state_ticks in Z\ *|X\ *) return 1 ;; esac
    [ -n "$ticks" ] && [ -n "$state_ticks" ] || return 2
    [ "${state_ticks#* }" = "$ticks" ] || return 1
}
stop_probe() {
    [ -n "$pid" ] || return 0
    result=0; probe_alive || result=$?
    if [ "$result" -eq 0 ]; then
        kill -TERM "$pid" 2>/dev/null || :
        n=0
        while probe_alive && [ "$n" -lt 20 ]; do sleep 0.1; n=$((n+1)); done
        result=0; probe_alive || result=$?
        if [ "$result" -eq 0 ]; then
            kill -KILL "$pid" 2>/dev/null || :
            n=0
            while probe_alive && [ "$n" -lt 20 ]; do sleep 0.1; n=$((n+1)); done
            result=0; probe_alive || result=$?
        fi
    fi
    [ "$result" -eq 1 ] || return 1
    wait "$pid" 2>/dev/null || :
    pid= ticks=
}
cleanup() {
    status=$?
    trap - 0
    trap '' HUP INT TERM
    keep=no
    if ! stop_probe; then
        # The probe may still be alive; its run directory holds the pid, the
        # start time and the config that identify it, so it is kept as evidence
        # instead of being removed while the process is unconfirmed.
        printf '%s\n' 'sample: probe-cleanup-unconfirmed' >&2
        keep=yes
        status=1
    fi
    if [ -n "$stage" ]; then rm -rf -- "$stage" || status=1; fi
    if [ "$keep" = yes ]; then
        if [ -n "$w" ]; then
            rm -f -- "$w/secret" "$w/curl.conf" 2>/dev/null || :
            printf 'sample: probe evidence retained in %s\n' "$w" >&2
        fi
    elif [ -n "$w" ]; then
        rm -rf -- "$w" || status=1
    fi
    exit "$status"
}
trap cleanup 0
# Record signals instead of exiting in the small spawn/$! bookkeeping interval.
trap 'cancelled=1' HUP INT TERM
check_cancel() { [ "$cancelled" -eq 0 ] || fail interrupted; }

mkdir -p -- "$out" "$work" || fail create-directories
work=$(CDPATH= cd -P -- "$work" && pwd) || fail work-directory
[ -n "$state" ] || state=${work%/*}
state=$(CDPATH= cd -P -- "$state" && pwd) || fail state-directory
[ -n "$run_id" ] || run_id=${work##*/}
run_id=$(printf '%s' "$run_id" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')
case $run_id in ''|.|..) fail invalid-run-id ;; esac
probe_root=$state/probe-work
[ ! -L "$probe_root" ] || fail invalid-probe-root
mkdir -p -- "$probe_root" || fail create-probe-root
[ -d "$probe_root" ] && [ "$(stat -c '%a:%u' "$probe_root")" = "700:$(id -u)" ] || fail invalid-probe-root
probe_dir=$probe_root/$run_id
mkdir -- "$probe_dir" 2>/dev/null || fail probe-run-exists
w=$probe_dir
stage=$(mktemp -d "$out/.sample.XXXXXXXX") || fail create-output-stage
[ ! -d "$out/measurements.json" ] || fail output-is-directory
for kind in snapshot rules devices; do
    [ -f "$inbox/$kind.json" ] || fail missing-input
done
# Freeze probe inputs before validating their bytes. Keep refs relative to inbox.
cp -- "$inbox/snapshot.json" "$inbox/rules.json" "$w/" || fail copy-input
for kind in snapshot rules; do
    sh "$validator" "$kind" "$w/$kind.json" >/dev/null 2>&1 || fail "invalid-$kind"
done
sh "$validator" devices "$inbox/devices.json" >/dev/null 2>&1 || fail invalid-devices
"$JQ" -es --arg id "$device" '
    select(length==1 and .[0].schema_version==1) | [.[0].devices[]|select(.id==$id)]
    | select(length==1) | .[0] | select(.enabled != false)
' "$inbox/devices.json" > "$w/device.json" 2>/dev/null || fail device-not-enabled-or-unknown
"$JQ" -c '.dns // {}' "$w/device.json" > "$w/dns.json" 2>/dev/null || fail invalid-dns
if ref=$("$JQ" -er '.ref // empty' "$w/dns.json" 2>/dev/null); then
    case $ref in ''|*[!A-Za-z0-9._-]*|*..*) fail invalid-dns-ref ;; esac
    case $ref in [A-Za-z0-9]*.json) ;; *) fail invalid-dns-ref ;; esac
    [ -f "$inbox/$ref" ] && [ ! -L "$inbox/$ref" ] || fail missing-dns-ref
    "$JQ" -ces 'select(length==1)|.[0]|objects|select((has("ref")|not) and
        all(keys[]; .=="hosts" or .=="servers") and
        ((.hosts//{})|type=="object") and ((.servers//[])|type=="array"))' \
        "$inbox/$ref" > "$w/dns.json" 2>/dev/null || fail invalid-dns-ref
fi

# Shell receives only validated token-like URLs/numbers; curl never follows redirects.
"$JQ" -e '
    def url: test("^https://[^[:space:][:cntrl:]]+$");
    def int: .>=1 and .<=2147483647 and floor==.;
    ([.probe.latency_url,.probe.download_url,.probe.country_url,.pools[].site.url]|all(.[]; url)) and
    ([.probe.download_bytes,.probe.download_rounds,.probe.protected_rounds]|all(.[]; int))
' "$w/rules.json" >/dev/null 2>&1 || fail invalid-probe-settings
lat_url=$("$JQ" -r .probe.latency_url "$w/rules.json")
down_url=$("$JQ" -r .probe.download_url "$w/rules.json")
bytes=$("$JQ" -r '.probe.download_bytes|floor' "$w/rules.json")
rounds=$("$JQ" -r '.probe.download_rounds|floor' "$w/rules.json")
trace_url=$("$JQ" -r .probe.country_url "$w/rules.json")
"$JQ" -cr '.probe.protected_rounds as $rounds | .pools[] | select(.enabled != false)
    | [.name, .site.url, (if .empty_policy=="block" then $rounds else 1 end),
       (.site.codes|map(floor)|join(","))] | @tsv' "$w/rules.json" > "$w/sites.tsv"
"$JQ" -c '[.pools[].name] | map({key:.,value:{ok:false,code:"000",attempts:0,successes:0}})
    | from_entries' "$w/rules.json" > "$w/default-sites.json"
"$JQ" -ce '[.nodes[].tag] | select(length==(unique|length))' "$w/snapshot.json" \
    > "$w/tags.json" 2>/dev/null || fail duplicate-node-tag
count=$("$JQ" length "$w/tags.json")
# The health port is normally the device entry's property. An explicit
# --health-port (the transaction hooks pass the value they resolved) wins, so
# the probe window never collides with the port the generation will own.
[ -n "$health_port" ] || health_port=$("$JQ" -r .health_port "$w/device.json")
case $health_port in ''|*[!0-9]*) fail invalid-health-port ;; esac
# The probe window is package configuration (exported by bin/apply.sh), so the
# sampler carries no port range of its own.
window_start=${SAMPLE_PORT_WINDOW_START:-}
window_end=${SAMPLE_PORT_WINDOW_END:-}
for window_value in "$window_start" "$window_end"; do
    case $window_value in ''|*[!0-9]*) fail missing-port-window ;; esac
done
[ "$window_start" -ge 1024 ] && [ "$window_end" -le 65536 ] &&
    [ "$window_end" -gt "$window_start" ] || fail invalid-port-window

# Nodes this run owns: the whole snapshot for K=1, one residue class otherwise.
local_count=$count
if [ "$shard_k" -gt 1 ]; then
    local_count=$(( (count - shard_i + shard_k - 1) / shard_k ))
    [ "$local_count" -ge 0 ] || local_count=0
fi

select_window() {
    "$SS" -ltn > "$w/listeners" 2>/dev/null || return 1
    reserved=
    if [ -r /proc/sys/net/ipv4/ip_local_reserved_ports ]; then
        IFS= read -r reserved < /proc/sys/net/ipv4/ip_local_reserved_ports || reserved=
    fi
    # Each index gets a unique port in a contiguous high-port window. Skip
    # existing TCP listeners (including wildcard binds) and OS reservations.
    awk -v count="$local_count" -v hp="$health_port" -v reserved="$reserved" -v seed="$$" \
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
        }' "$w/listeners"
}
owns_port() {
    probe_alive || return 1
    "$SS" -ltnp > "$w/listeners" 2>/dev/null || return 1
    awk -v bind="127.0.0.1:$port" -v marker="pid=$pid," '
        $1=="LISTEN" && $4==bind { matches++; if (index($0,marker)) owned++ }
        END {exit !(matches==1 && owned==1)}' "$w/listeners" || return 1
    probe_alive
}
start_probe() {
    rm -f -- "$w/probe.pid" "$w/probe.starttime" "$w/probe.config" || return 1
    # Private SOCKS authentication also prevents another local listener from
    # being used accidentally if the owned listener exits mid-check.
    secret=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n') || return 1
    case $secret in *[!0-9a-f]*) return 1 ;; esac
    [ "${#secret}" -eq 48 ] || return 1
    printf '%s\n' "$secret" > "$w/secret" || return 1
    printf 'proxy-user = "sample:%s"\n' "$secret" > "$w/curl.conf" || return 1
    "$JQ" -ce --argjson i "$idx" --argjson port "$port" --arg addr "${probe_addr:-}" \
        --slurpfile dns "$w/dns.json" --rawfile secret "$w/secret" '
        .nodes[$i].outbound as $o
        | (if $addr != "" then
              (if ($o.settings.servers | type) == "array" then ($o | .settings.servers[0].address = $addr)
               elif ($o.settings.vnext | type) == "array" then ($o | .settings.vnext[0].address = $addr)
               elif ($o.settings | type) == "object" then ($o | .settings.address = $addr)
               else $o end)
           else $o end) as $ob
        | {log:{loglevel:"none"},
          inbounds:[{listen:"127.0.0.1",port:$port,protocol:"socks",tag:"sample-in",
            settings:{auth:"password",accounts:[{user:"sample",pass:($secret|rtrimstr("\n"))}],udp:false}}],
          outbounds:[$ob]} + (if $dns[0]=={} then {} else {dns:$dns[0]} end)
    ' "$w/snapshot.json" > "$w/probe.json" 2>/dev/null || return 1
    check_cancel
    # No config content in arguments or logs.
    printf '%s\n' "$w/probe.json" > "$w/probe.config" || return 1
    "$XRAY" run -config "$w/probe.json" >/dev/null 2>&1 < /dev/null &
    pid=$!
    state_ticks=$(proc_stat "$pid") || state_ticks=
    ticks=${state_ticks#* }
    [ -n "$ticks" ] || return 1
    printf '%s\n' "$ticks" > "$w/probe.starttime" || return 1
    printf '%s\n' "$pid" > "$w/probe.pid" || return 1
    check_cancel
    try=0
    while [ "$try" -lt 20 ] && probe_alive; do
        owns_port && return 0
        check_cancel
        sleep 0.1
        try=$((try+1))
    done
    return 1
}

request() {
    check_cancel
    owns_port || return 1
    limit=$1 url=$2 dest=$3 cap=$4
    set --
    if [ "$cap" -gt 0 ]; then set -- --max-filesize "$cap"; fi
    rc=0
    "$CURL" --disable --config "$w/curl.conf" --globoff --noproxy '' \
        --proxy "socks5h://127.0.0.1:$port" --proto '=https' \
        --connect-timeout "${PROBE_CONNECT_TIMEOUT:-8}" --max-time "$limit" "$@" \
        -sS -o "$dest" -w '%{http_code} %{time_total} %{speed_download} %{size_download}\n' \
        --url "$url" > "$w/metric" 2>/dev/null || rc=$?
    check_cancel
    owns_port || return 1
    code=000 elapsed=0 speed=0 size=0
    read -r code elapsed speed size < "$w/metric" || :
    case $code in [0-9][0-9][0-9]) ;; *) code=000 ;; esac
}

measure_node() {
    : > "$w/lat" && : > "$w/down" && : > "$w/site-results" && : > "$w/trace" || return 1
    lat_ok=0 down_ok=0 j=0 lat_fail=0
    while [ "$j" -lt 3 ]; do
        request 8 "$lat_url" /dev/null 65536 || return 1
        if [ "$rc" -eq 0 ] && { [ "$code" = 200 ] || [ "$code" = 204 ]; }; then
            printf '%s\n' "$elapsed" >> "$w/lat" || return 1
            lat_ok=$((lat_ok+1)); lat_fail=0
        else
            lat_fail=$((lat_fail+1))
            [ "$lat_fail" -lt 2 ] || break
        fi
        j=$((j+1))
    done
    # As in v2, cut work short when a node cannot qualify for any pool.
    if [ "$lat_ok" -ge 2 ]; then
        # Same shape as the latency rounds: one spare attempt, two failures end
        # the node early. The bar stays "two complete transfers"; only the
        # number of tries changes, so a single stalled transfer on a slow link
        # does not disqualify a node that can move the bytes.
        j=0 down_fail=0
        while [ "$j" -lt $((rounds+1)) ]; do
            request 30 "$down_url$bytes" /dev/null "$bytes" || return 1
            if [ "$rc" -eq 0 ] && [ "$code" = 200 ] && [ "$size" = "$bytes" ]; then
                printf '%s\n' "$speed" >> "$w/down" || return 1
                down_ok=$((down_ok+1))
            else
                down_fail=$((down_fail+1))
            fi
            j=$((j+1))
            [ "$down_ok" -lt "$rounds" ] || break
            [ "$down_fail" -lt 2 ] || break
        done
    fi
    if [ "$down_ok" -eq "$rounds" ]; then
        request 10 "$trace_url" "$w/trace" 65536 || return 1
        if [ "$rc" -ne 0 ] || [ "$code" != 200 ]; then : > "$w/trace" || return 1; fi
        tab=$(printf '\t')
        while IFS="$tab" read -r name url required codes; do
            attempts=0 successes=0 ok=false
            while [ "$attempts" -lt "$required" ]; do
                request 10 "$url" /dev/null 0 || return 1
                attempts=$((attempts+1))
                [ "$rc" -eq 0 ] || break
                case ,$codes, in *",$code,"*) successes=$((successes+1)) ;; *) break ;; esac
            done
            [ "$successes" -ne "$required" ] || ok=true
            "$JQ" -nc --arg name "$name" --arg code "$code" --argjson ok "$ok" \
                --argjson attempts "$attempts" --argjson successes "$successes" \
                '{key:$name,value:{$code,$ok,$attempts,$successes}}' >> "$w/site-results" || return 1
        done < "$w/sites.tsv"
    fi
    "$JQ" -nc --argjson i "$idx" --argjson rounds "$rounds" --arg addr "${probe_addr:-}" \
        --rawfile lat "$w/lat" --rawfile down "$w/down" --rawfile trace "$w/trace" \
        --slurpfile default "$w/default-sites.json" --slurpfile sites "$w/site-results" '
        def numbers: split("\n") | map(select(length>0)|tonumber) | sort;
        def median: length as $n | if $n==0 then null elif $n%2==1 then .[($n/2|floor)]
            else (.[($n/2)-1]+.[$n/2])/2 end;
        def traceval($k): [$trace|split("\n")[]|rtrimstr("\r")|select(startswith($k))|ltrimstr($k)]
            | if length==1 then .[0] else "" end;
        ($lat|numbers) as $l | ($down|numbers) as $d |
        ($default[0] + ($sites|from_entries)) as $s | ($l|median) as $r | ($d|median) as $b |
        {key:($i|tostring),value:{
            country:(traceval("loc=") | if test("^[A-Z]{2}$") then . else "" end),
            ip:(traceval("ip=") | if test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$|^[0-9A-Fa-f.]*:[0-9A-Fa-f.:]+$") then . else "" end),
            rtt:$r,speed:$b,latency_successes:($l|length),download_successes:($d|length),
            probe_addr:(if $addr == "" then null else $addr end),
            reliability:((($l|length)+($d|length))/(3+$rounds)),
            eligible:(($l|length)>=2 and ($d|length)==$rounds and $r>0 and $b>0),
            sites:($s|map_values(.ok)),http:($s|map_values(.code)),
            site_attempts:($s|map_values(.attempts)),site_successes:($s|map_values(.successes))}}
    ' > "$w/row" 2>/dev/null
}

# ------------------------------------------------------- probe addresses
# The snapshot carries node hostnames. Resolve them the way the device's own
# traffic is routed (platform resolver), because the embedded Xray DNS can pick
# an A record that this network cannot reach: the same node then answers for
# other hosts but times out here. Candidates are tried in order, at most three.
node_addresses() {
    _na_addr=$("$JQ" -r --argjson i "$1" '
        .nodes[$i].outbound as $o
        | ($o.settings.servers[0].address? // $o.settings.vnext[0].address?
           // $o.settings.address?) // empty
    ' "$w/snapshot.json" 2>/dev/null) || _na_addr=
    case $_na_addr in ''|*[!A-Za-z0-9.:_-]*) return 1 ;; esac
    case $_na_addr in
        *[A-Za-z]*) ;;
        *) printf '%s\n' "$_na_addr"; return 0 ;;
    esac
    {
        command -v getent >/dev/null 2>&1 && getent ahostsv4 "$_na_addr" 2>/dev/null | awk '{print $1}'
        command -v nslookup >/dev/null 2>&1 && nslookup "$_na_addr" 2>/dev/null | awk '/^Address [0-9]+:/{print $3}'
        command -v ping >/dev/null 2>&1 && ping -c 1 -W 1 -q "$_na_addr" 2>/dev/null |
            sed -n 's/^PING [^(]*(\([0-9][0-9.]*\)).*/\1/p'
        # The carrier resolver and public resolvers disagree about which
        # address serves a node; only one answer may be routable here.
        for _na_dns in 223.5.5.5 119.29.29.29 8.8.8.8; do
            command -v nslookup >/dev/null 2>&1 &&
                nslookup "$_na_addr" "$_na_dns" 2>/dev/null |
                awk '/^Address [0-9]+:/{print $3}'
        done
    } | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' |
        grep -vxE '223\.5\.5\.5|119\.29\.29\.29|8\.8\.8\.8|1\.1\.1\.1' |
        awk '!seen[$0]++' | head -n 4
}

: > "$w/rows.ndjson"
failed=0 base=
if [ "$local_count" -gt 0 ]; then
    base=$(select_window) || { failed=1; printf '%s\n' 'sample: port-window-unavailable' >&2; }
fi
idx=$shard_i
slot=0
budget=${PM_SAMPLE_BUDGET:-0}
started=$(date +%s 2>/dev/null || echo 0)
while [ -n "$base" ] && [ "$idx" -lt "$count" ]; do
    if [ "$budget" -gt 0 ] && [ "$started" -gt 0 ]; then
        now=$(date +%s 2>/dev/null || echo "$started")
        if [ $((now - started)) -ge "$budget" ]; then
            printf 'sample: budget-exhausted\n' >&2
            break
        fi
    fi
    [ -z "${PM_SAMPLE_PROGRESS:-}" ] || printf '%s index=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$idx" >> "$PM_SAMPLE_PROGRESS" 2>/dev/null
    check_cancel
    port=$((base+slot))
    measured=0 stop_bad=0 row_saved=0 elig=false
    cands=$(node_addresses "$idx" 2>/dev/null) || cands=
    if [ -z "$cands" ]; then
        cands=$("$JQ" -r --argjson i "$idx" '
            .nodes[$i].outbound as $o
            | ($o.settings.servers[0].address? // $o.settings.vnext[0].address?
               // $o.settings.address?) // empty
        ' "$w/snapshot.json" 2>/dev/null) || cands=
    fi
    # "-" is the original address: last resort after every resolved candidate.
    cands="$cands -"
    for cand in $cands; do
        # The budget is enforced per attempt, not only per node: one dead node
        # with several resolved addresses would otherwise overrun the window.
        if [ "$budget" -gt 0 ] && [ "$started" -gt 0 ]; then
            now=$(date +%s 2>/dev/null || echo "$started")
            if [ $((now - started)) -ge "$budget" ]; then
                printf 'sample: budget-exhausted\n' >&2
                stop_bad=2
                break
            fi
        fi
        case $cand in
            -) probe_addr= ;;
            *) probe_addr=$cand ;;
        esac
        elig=false
        if start_probe; then
            if measure_node; then
                measured=1
                if [ "$row_saved" -eq 0 ]; then
                    cp -- "$w/row" "$w/row.best" || fail record-write
                    row_saved=1
                fi
                elig=$("$JQ" -r '.value.eligible' "$w/row" 2>/dev/null) || elig=false
                [ "$elig" != true ] || cp -- "$w/row" "$w/row.best" || fail record-write
            fi
            stop_probe || { failed=1; stop_bad=1; }
        else
            printf 'sample: probe-start-failed index=%s\n' "$idx" >&2
            stop_probe || { failed=1; stop_bad=1; }
        fi
        [ "$stop_bad" -eq 0 ] || break
        # One address is enough only when the node is actually eligible; a
        # half-working address leaves the other resolved addresses untried.
        # Spelled out as an if so the sense cannot be flipped by a stray "||":
        # only an eligible measurement ends the candidate loop, an ineligible
        # one keeps trying the remaining addresses.
        if [ "$elig" = true ]; then break; fi
        check_cancel
    done
    probe_addr=
    [ "$stop_bad" -eq 0 ] || break
    if [ "$measured" -eq 0 ]; then
        printf 'sample: probe-failed index=%s\n' "$idx" >&2
    fi
    if [ "$row_saved" -eq 1 ]; then
        cat -- "$w/row.best" >> "$w/rows.ndjson" || fail record-write
    fi
    slot=$((slot+1))
    idx=$((idx+shard_k))
done
check_cancel
# A node this network cannot measure is an ineligible row, not a run failure:
# the same snapshot is published to devices on different networks, and a free
# subscription's nodes come and go. Only a broken probe lifecycle is fatal.
unmeasured=$((local_count - $(awk 'END {print NR}' "$w/rows.ndjson" 2>/dev/null || echo 0)))
[ "$unmeasured" -le 0 ] || printf 'sample: unmeasured=%s\n' "$unmeasured" >&2

# Fill every unvisited/unmeasured index (in original snapshot order). A shard
# publishes only its own residue class; the caller merges by snapshot order.
"$JQ" -n --slurpfile tags "$w/tags.json" --slurpfile rows "$w/rows.ndjson" \
    --slurpfile defaults "$w/default-sites.json" \
    --argjson shard_i "$shard_i" --argjson shard_k "$shard_k" '
    ($rows|from_entries) as $by_index | $defaults[0] as $s |
    {country:"",ip:"",rtt:null,speed:null,latency_successes:0,download_successes:0,
     reliability:0,eligible:false,sites:($s|map_values(.ok)),http:($s|map_values(.code)),
     site_attempts:($s|map_values(.attempts)),site_successes:($s|map_values(.successes))} as $unmeasured |
    $tags[0] | to_entries | map(select((.key % $shard_k) == $shard_i))
    | map({tag:.value} + ($by_index[(.key|tostring)] // $unmeasured))
' > "$stage/measurements.json" 2>/dev/null || fail output-build
check_cancel
mv -f -- "$stage/measurements.json" "$out/measurements.json" || fail output-publish
[ "$failed" -eq 0 ] || fail incomplete-probe-run
# One shard may legitimately hold no eligible node; only a single run (K=1)
# claims the whole snapshot, and the caller checks the merged result.
if [ "$shard_k" -eq 1 ]; then
    "$JQ" -e 'any(.[]; .eligible)' "$out/measurements.json" >/dev/null 2>&1 || fail no-eligible-measurements
fi
