#!/bin/sh
# One probe at a time; no live configuration, daemon, or platform-service writes.
# The caller owns the inbox and both parent directories and checks the exit code.
set -efu
umask 077
LC_ALL=C; export LC_ALL

usage() {
    printf '%s\n' 'Usage: sample.sh --inbox DIR --out DIR --work DIR [--device ID] [--health-port N] [--state DIR] [--run-id ID] [--shard I/K]' >&2
    exit 2
}
fail() { printf 'sample: %s\n' "$1" >&2; exit 1; }
inbox= device= out= work= state= run_id= health_port= shard=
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
[ -n "$inbox" ] && [ -n "$out" ] && [ -n "$work" ] || usage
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
# ------------------------------------------------------------ probe windows
# One node path -- a single snapshot index, including its relay leg and every
# resolved candidate address -- gets one network window: resolution, address
# retries, latency, download, country and site probes all spend from the same
# seconds. The window is at most PM_NODE_BUDGET (default 60) and is derived
# per run below from the batch the caller allows, so old and new paths are
# always measured under the same terms. PM_NODE_BUDGET=0 turns the window off;
# the per-request ceilings below are then the only limits. The default lives
# here and nowhere else: the platform hooks pass no per-path value, so the
# packaged copy of this file is the single source of the 60 s cap.
node_budget=${PM_NODE_BUDGET:-60}
case $node_budget in ''|*[!0-9]*) fail invalid-node-budget ;; esac
[ "$node_budget" -le 3600 ] || fail invalid-node-budget
# Per-request ceilings in seconds. Each one is cut down to what the path still
# has left, so no request can outlive its own window.
lat_timeout=${PM_LATENCY_TIMEOUT:-5}
down_timeout=${PM_DOWNLOAD_TIMEOUT:-10}
trace_timeout=${PM_COUNTRY_TIMEOUT:-5}
site_timeout=${PM_SITE_TIMEOUT:-5}
connect_timeout=${PROBE_CONNECT_TIMEOUT:-8}
for probe_timeout in "$lat_timeout" "$down_timeout" "$trace_timeout" \
        "$site_timeout" "$connect_timeout"; do
    case $probe_timeout in ''|*[!0-9]*) fail invalid-probe-timeout ;; esac
    [ "$probe_timeout" -ge 1 ] && [ "$probe_timeout" -le 3600 ] || fail invalid-probe-timeout
done
# The batch window the caller allows for this shard, and the reserves that
# keep the arithmetic honest: local work per path (probe start, cleanup, row
# building) and the shard's own start-up and output build.
budget=${PM_SAMPLE_BUDGET:-0}
case $budget in ''|*[!0-9]*) fail invalid-sample-budget ;; esac
path_overhead=${PM_PATH_OVERHEAD:-2}
batch_margin=${PM_BATCH_MARGIN:-10}
for reserve in "$path_overhead" "$batch_margin"; do
    case $reserve in ''|*[!0-9]*) fail invalid-window-reserve ;; esac
    [ "$reserve" -le 3600 ] || fail invalid-window-reserve
done
resolve_budget=0 path_budget=$node_budget
# The platform hook hands each shard its own slice of the port window; honour
# it so parallel shards cannot walk into each other's ports.
window_origin=18000 window_span=12000
window_start=${SAMPLE_PORT_WINDOW_START:-} window_end=${SAMPLE_PORT_WINDOW_END:-}
case $window_start in ''|*[!0-9]*) window_start= ;; esac
case $window_end in ''|*[!0-9]*) window_end= ;; esac
if [ -n "$window_start" ] && [ -n "$window_end" ] &&
    [ "$window_start" -ge 1024 ] && [ "$window_end" -le 65535 ] &&
    [ "$window_end" -gt "$window_start" ]; then
    window_origin=$window_start
    window_span=$((window_end - window_start))
fi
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

# ---------------------------------------------------------------- deadlines
# Deadlines are absolute wall-clock seconds. Every active one constrains the
# same request and the smallest wins, so the run budget, the node path window
# and a phase slice cannot disagree. left stays -1 when no deadline applies
# (budget disabled or no usable clock), which is the original behaviour. left_src
# names the deadline that binds, so a schedule cut by the batch window can be
# told apart from one cut by the path's own window.
path_deadline= run_deadline= slice_deadline= left=-1 left_src= run_cut=0
budget_refresh() {
    left=-1 left_src=
    _br_now=$(date +%s 2>/dev/null) || return 0
    case $_br_now in ''|*[!0-9]*) return 0 ;; esac
    [ "$_br_now" -gt 0 ] || return 0
    _br_set=0
    if [ -n "$run_deadline" ]; then
        left=$((run_deadline - _br_now)); left_src=run; _br_set=1
    fi
    if [ -n "$path_deadline" ]; then
        _br_left=$((path_deadline - _br_now))
        if [ "$_br_set" -eq 0 ] || [ "$_br_left" -lt "$left" ]; then
            left=$_br_left; left_src=path; _br_set=1
        fi
    fi
    if [ -n "$slice_deadline" ]; then
        _br_left=$((slice_deadline - _br_now))
        if [ "$_br_set" -eq 0 ] || [ "$_br_left" -lt "$left" ]; then
            left=$_br_left; left_src=slice; _br_set=1
        fi
    fi
    # A deadline that has already passed leaves no seconds at all, never a
    # negative count: -1 is reserved for "no deadline applies", so a spent
    # window has to read 0. Otherwise a request would take -1 as unbounded
    # and run its full ceiling past the window (and a spent batch window would
    # never mark the path as batch-window-cut).
    if [ "$_br_set" -eq 1 ] && [ "$left" -lt 0 ]; then left=0; fi
    return 0
}
# Seconds since the epoch, or empty when the clock is unusable.
wall_now() {
    _wn=$(date +%s 2>/dev/null) || _wn=
    case $_wn in ''|*[!0-9]*) _wn= ;; esac
    printf '%s\n' "$_wn"
}
deadline_after() { # seconds: prints a deadline that many seconds away, or empty
    _da_now=$(wall_now)
    [ -n "$_da_now" ] || return 1
    printf '%s\n' "$((_da_now + $1))"
}
# Resolution runs inside its own slice of the path window.
set_resolve_deadline() {
    slice_deadline=
    [ "$path_budget" -gt 0 ] || return 0
    _sr=$(deadline_after "$resolve_budget") || return 0
    slice_deadline=$_sr
    return 0
}
# Every candidate address gets a share of what is left, so a slow first
# address cannot starve the others; one that cannot connect ends in a second.
set_candidate_deadline() { # remaining candidates
    slice_deadline=
    [ "$path_budget" -gt 0 ] || return 0
    budget_refresh
    [ "$left" -ge 1 ] || return 0
    _sc_share=$((left / $1))
    [ "$_sc_share" -ge 6 ] || _sc_share=6
    [ "$_sc_share" -le "$left" ] || _sc_share=$left
    _sc=$(deadline_after "$_sc_share") || return 0
    slice_deadline=$_sc
    return 0
}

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
for kind in snapshot rules; do
    [ -f "$inbox/$kind.json" ] || fail missing-input
done
cp -- "$inbox/snapshot.json" "$inbox/rules.json" "$w/" || fail copy-input
# The private union is not a published snapshot: check the untouched published
# content and reproduce the plan before consuming any additional outbound.
if [ -n "$device" ] && [ -f "$inbox/published.json" ]; then
    sh "$validator" snapshot "$inbox/published.json" >/dev/null 2>&1 || fail invalid-snapshot
    "$JQ" -nc --arg phase prepare --slurpfile snapshot "$inbox/published.json" \
        --slurpfile active "$inbox/active.json" --slurpfile rules "$w/rules.json" \
        --slurpfile device "$inbox/device.json" -f "$(dirname "$validator")/compare.jq" > "$w/plan.json" || fail invalid-plan
    "$JQ" -e --slurpfile plan "$w/plan.json" '. == $plan[0].snapshot' "$w/snapshot.json" >/dev/null || fail invalid-plan
else
    sh "$validator" snapshot "$w/snapshot.json" >/dev/null 2>&1 || fail invalid-snapshot
fi
sh "$validator" rules "$w/rules.json" >/dev/null 2>&1 || fail invalid-rules
if [ -n "$device" ]; then
    [ -f "$inbox/devices.json" ] || fail missing-input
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
    [ -n "$health_port" ] || health_port=$("$JQ" -r .health_port "$w/device.json")
else
    # Controller-local sampling: no device entry is required. The probe runs
    # from the packaged vendor Xray (XRAY in the environment) against a private
    # work directory, with no device DNS override.
    printf '{}\n' > "$w/dns.json" || fail invalid-dns
    [ -n "$health_port" ] || health_port=0
fi
case $health_port in ''|*[!0-9]*) fail invalid-health-port ;; esac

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
# Nodes this run owns: the whole snapshot for K=1, one residue class otherwise.
local_count=$count
if [ "$shard_k" -gt 1 ]; then
    local_count=$(( (count - shard_i + shard_k - 1) / shard_k ))
    [ "$local_count" -ge 0 ] || local_count=0
fi

# ------------------------------------------------ per-path window arithmetic
# count is the de-duplicated path total of this snapshot: the union carries
# every new path, once per relay profile a pool gives it, plus the old members
# the active configuration still holds. The shard with the most paths
# (ceil(N/K)) is the one that sets the batch wall time, and every path also
# needs local time for probe start, cleanup and row building while the shard
# needs a margin for its own start-up and output build. So the window is the
# smallest of the 60 s cap and what the batch can pay for, and it is the same
# for every path and every shard: 256 subscribed paths over four shards with a
# 3600 s batch is ceil(256/4) = 64 paths, (3600-10)/64 - 2 = 54 s each, while
# the worst relay union (774 paths) is 194 paths per shard and shrinks to
# (3600-10)/194 - 2 = 16 s. A plan light enough to afford more than the cap
# keeps the cap: 57 paths per shard still pay (3600-10)/57 - 2 = 60 s, so the
# window stays at 60 s and the shard needs 10 + 57*(60+2) = 3544 s; 58 paths
# per shard pay 59 s and start shrinking. It never grows above the cap. When
# not even one standard latency request would fit,
# the run is refused rather than sampled under terms the design does not
# describe.
shard_paths=$(( (count + shard_k - 1) / shard_k ))
[ "$shard_paths" -ge 1 ] || shard_paths=1
if [ "$node_budget" -gt 0 ] && [ "$budget" -gt 0 ]; then
    path_budget=$(( (budget - batch_margin) / shard_paths - path_overhead ))
    [ "$path_budget" -le "$node_budget" ] || path_budget=$node_budget
    floor_budget=$lat_timeout
    [ "$floor_budget" -le "$node_budget" ] || floor_budget=$node_budget
    [ "$path_budget" -ge "$floor_budget" ] || fail budget-too-small
fi
if [ "$path_budget" -gt 0 ]; then
    # Name resolution may not eat the whole path, so it gets a slice of its own.
    resolve_budget=$((path_budget / 3))
    [ "$resolve_budget" -le 6 ] || resolve_budget=6
    [ "$resolve_budget" -ge 1 ] || resolve_budget=1
    printf 'sample: path-window=%s paths=%s shard-paths=%s batch=%s\n' \
        "$path_budget" "$count" "$shard_paths" "$budget" >&2
fi

select_window() {
    "$SS" -ltn > "$w/listeners" 2>/dev/null || return 1
    reserved=
    if [ -r /proc/sys/net/ipv4/ip_local_reserved_ports ]; then
        IFS= read -r reserved < /proc/sys/net/ipv4/ip_local_reserved_ports || reserved=
    fi
    # Each index gets a unique port in a contiguous high-port window. Skip
    # existing TCP listeners (including wildcard binds) and OS reservations.
    awk -v count="$local_count" -v hp="$health_port" -v reserved="$reserved" \
        -v seed="$$" -v origin="$window_origin" -v span="$window_span" '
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
            slots=int(span/count)
            if (slots < 1) exit 1
            for(i=0;i<slots;i++) {
                base=origin+((seed+i)%slots)*count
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
          outbounds:[(.nodes[$i].landing // empty),$ob]} +
          ((.nodes[$i].probe_dns // $dns[0]) | if .=={} then {} else {dns:.} end)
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
    want=$1 url=$2 dest=$3 cap=$4
    # An item with no time left is not requested and does not count as an
    # attempt: it failed, and a failed probe is never a passing site.
    skipped=0 rc=0 code=000 elapsed=0 speed=0 size=0
    limit=$want
    budget_refresh
    if [ "$left" -ge 0 ]; then
        if [ "$left" -lt 1 ]; then
            skipped=1 rc=1
            # The batch window, not the path's own window, ended this item:
            # the row it belongs to is not a completed measurement.
            [ "$left_src" != run ] || run_cut=1
            return 0
        fi
        if [ "$left" -lt "$limit" ]; then
            limit=$left
            [ "$left_src" != run ] || run_cut=1
        fi
    fi
    set --
    if [ "$cap" -gt 0 ]; then set -- --max-filesize "$cap"; fi
    rc=0
    "$CURL" --disable --config "$w/curl.conf" --globoff --noproxy '' \
        --proxy "socks5h://127.0.0.1:$port" --proto '=https' \
        --connect-timeout "$connect_timeout" --max-time "$limit" "$@" \
        -sS -o "$dest" -w '%{http_code} %{time_total} %{speed_download} %{size_download}\n' \
        --url "$url" > "$w/metric" 2>/dev/null || rc=$?
    check_cancel
    owns_port || return 1
    read -r code elapsed speed size < "$w/metric" || :
    case $code in [0-9][0-9][0-9]) ;; *) code=000 ;; esac
    return 0
}

measure_node() {
    : > "$w/lat" && : > "$w/down" && : > "$w/site-results" && : > "$w/trace" || return 1
    lat_ok=0 down_ok=0 dead=0 cut=0 j=0
    while [ "$j" -lt 3 ]; do
        request "$lat_timeout" "$lat_url" /dev/null 65536 || return 1
        if [ "$skipped" -eq 1 ]; then cut=1; break; fi
        if [ "$rc" -eq 0 ] && { [ "$code" = 200 ] || [ "$code" = 204 ]; }; then
            printf '%s\n' "$elapsed" >> "$w/lat" || return 1
            lat_ok=$((lat_ok+1))
        else
            # A refused or unroutable dial is not a slow node: it answers the
            # same way three times and would only spend this path's window.
            case $rc in 6|7|97) [ "$lat_ok" -gt 0 ] || dead=1 ;; esac
            [ "$dead" -eq 0 ] || break
        fi
        j=$((j+1))
    done
    # Nothing answered: the heavier download, the country trace and the site
    # probes cannot qualify this path either, so they are not paid for.
    if [ "$dead" -eq 0 ] && [ "$cut" -eq 0 ] && [ "$lat_ok" -gt 0 ]; then
        j=0
        while [ "$j" -lt "$rounds" ]; do
            request "$down_timeout" "$down_url$bytes" /dev/null "$bytes" || return 1
            if [ "$skipped" -eq 1 ]; then cut=1; break; fi
            if [ "$rc" -eq 0 ] && [ "$code" = 200 ] && [ "$size" = "$bytes" ]; then
                printf '%s\n' "$speed" >> "$w/down" || return 1
                down_ok=$((down_ok+1))
            else
                case $rc in 6|7|97) [ "$down_ok" -gt 0 ] || dead=1 ;; esac
                [ "$dead" -eq 0 ] || break
            fi
            j=$((j+1))
        done
    fi
    if [ "$dead" -eq 0 ] && [ "$cut" -eq 0 ] && [ "$down_ok" -gt 0 ]; then
        request "$trace_timeout" "$trace_url" "$w/trace" 65536 || return 1
        if [ "$skipped" -eq 1 ] || [ "$rc" -ne 0 ] || [ "$code" != 200 ]; then
            : > "$w/trace" || return 1
        fi
        tab=$(printf '\t')
        while IFS="$tab" read -r name url required codes; do
            attempts=0 successes=0 ok=false code=000
            while [ "$attempts" -lt "$required" ]; do
                request "$site_timeout" "$url" /dev/null 0 || return 1
                # A site whose remaining attempts never ran has not answered:
                # it stays a failure, and the pool must not admit the node.
                if [ "$skipped" -eq 1 ]; then cut=1; break; fi
                attempts=$((attempts+1))
                if [ "$rc" -eq 0 ]; then
                    case ,$codes, in *",$code,"*) successes=$((successes+1)) ;; esac
                else
                    case $rc in 6|7|97) break ;; esac
                fi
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
            measured:true,
            country:(traceval("loc=") | if test("^[A-Z]{2}$") then . else "" end),
            ip:(traceval("ip=") | if test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$|^[0-9A-Fa-f.]*:[0-9A-Fa-f.:]+$") then . else "" end),
            rtt:$r,speed:$b,latency_successes:($l|length),download_successes:($d|length),
            probe_addr:(if $addr == "" then null else $addr end),
            reliability:((($l|length)+($d|length))/(3+$rounds)),
            eligible:(($l|length)>0 and ($d|length)>0 and $r>0 and $b>0),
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

# The lookups are outbound work like any other and run inside the path window:
# a resolver that never answers is stopped when its slice is gone instead of
# holding the batch for minutes. Addresses already found are kept.
resolve_candidates() { # index
    : > "$w/cands" || return 1
    ( node_addresses "$1" > "$w/cands" 2>/dev/null ) &
    _rc_pid=$!
    while kill -0 "$_rc_pid" 2>/dev/null; do
        budget_refresh
        if [ "$left" -ge 0 ] && [ "$left" -lt 1 ]; then
            kill -TERM "$_rc_pid" 2>/dev/null || :
            break
        fi
        sleep 0.05
    done
    wait "$_rc_pid" 2>/dev/null || :
    _rc_pid=
    _rc_out=$(cat -- "$w/cands" 2>/dev/null) || _rc_out=
    rm -f -- "$w/cands" || :
    printf '%s\n' "$_rc_out"
    return 0
}

: > "$w/rows.ndjson"
failed=0 base=
if [ "$local_count" -gt 0 ]; then
    base=$(select_window) || { failed=1; printf '%s\n' 'sample: port-window-unavailable' >&2; }
fi
idx=$shard_i
slot=0
started=$(date +%s 2>/dev/null || echo 0)
run_deadline= path_deadline= slice_deadline=
if [ "$budget" -gt 0 ] && [ "$started" -gt 0 ]; then
    run_deadline=$((started + budget))
fi
paths_cut=0
while [ -n "$base" ] && [ "$idx" -lt "$count" ]; do
    if [ -n "$run_deadline" ]; then
        now=$(wall_now)
        if [ -n "$now" ] && [ "$now" -ge "$run_deadline" ]; then
            printf 'sample: budget-exhausted\n' >&2
            break
        fi
    fi
    check_cancel
    # One path, one window: the deadline opened here covers this node's
    # resolution, its candidate addresses and every request they make.
    path_deadline= slice_deadline=
    if [ "$path_budget" -gt 0 ]; then
        now=$(wall_now)
        [ -z "$now" ] || path_deadline=$((now + path_budget))
    fi
    port=$((base+slot))
    measured=0 stop_bad=0 row_saved=0 elig=false cut=0
    orig_addr=$("$JQ" -r --argjson i "$idx" '
        .nodes[$i].outbound as $o
        | ($o.settings.servers[0].address? // $o.settings.vnext[0].address?
           // $o.settings.address?) // empty
    ' "$w/snapshot.json" 2>/dev/null) || orig_addr=
    # Same token charset the resolver accepts: it is used unquoted below.
    case $orig_addr in ''|*[!A-Za-z0-9.:_-]*) orig_addr= ;; esac
    set_resolve_deadline
    cands=$(resolve_candidates "$idx") || cands=
    slice_deadline=
    [ -n "$cands" ] || cands=$orig_addr
    # "-" is the original address: last resort after every resolved candidate,
    # and pointless when the snapshot already names that very address.
    orig_dup=0
    if [ -n "$orig_addr" ]; then
        case " $(printf '%s' $cands) " in
            *" $orig_addr "*) orig_dup=1 ;;
        esac
    fi
    [ "$orig_dup" -eq 1 ] || cands="$cands -"
    cand_total=$(printf '%s\n' $cands | awk 'END {print NR}')
    cand_i=0
    for cand in $cands; do
        cand_i=$((cand_i + 1))
        # The previous address's slice is spent; only the path window and the
        # run budget still apply when this one starts.
        slice_deadline=
        # The run budget ends the batch; the path window only ends this node.
        if [ -n "$run_deadline" ]; then
            now=$(wall_now)
            if [ -n "$now" ] && [ "$now" -ge "$run_deadline" ]; then
                printf 'sample: budget-exhausted\n' >&2
                stop_bad=2
                break
            fi
        fi
        budget_refresh
        if [ "$left" -ge 0 ] && [ "$left" -lt 1 ]; then
            printf 'sample: path-budget-exhausted index=%s\n' "$idx" >&2
            cut=1
            break
        fi
        set_candidate_deadline $((cand_total - cand_i + 1))
        case $cand in
            -) probe_addr= ;;
            *) probe_addr=$cand ;;
        esac
        elig=false
        run_cut=0
        if start_probe; then
            if measure_node; then
                if [ "$run_cut" -eq 1 ]; then
                    # The batch window ended this schedule, not the path's own
                    # window: what it gathered is not a completed measurement
                    # and is not published as one.
                    printf 'sample: batch-window-cut index=%s\n' "$idx" >&2
                    stop_bad=2
                else
                    measured=1
                    if [ "$row_saved" -eq 0 ]; then
                        cp -- "$w/row" "$w/row.best" || fail record-write
                        row_saved=1
                    fi
                    elig=$("$JQ" -r '.value.eligible' "$w/row" 2>/dev/null) || elig=false
                    [ "$elig" != true ] || cp -- "$w/row" "$w/row.best" || fail record-write
                fi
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
    path_deadline= slice_deadline=
    # Paths whose window (or the run's) ran out mid-schedule: they are
    # reported, and the rows they did produce keep only what they measured.
    [ "$cut" -eq 0 ] || paths_cut=$((paths_cut + 1))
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
[ "$paths_cut" -le 0 ] || printf 'sample: budget-cut=%s\n' "$paths_cut" >&2

# Fill every unvisited/unmeasured index (in original snapshot order). A shard
# publishes only its own residue class; the caller merges by snapshot order.
"$JQ" -n --slurpfile tags "$w/tags.json" --slurpfile rows "$w/rows.ndjson" \
    --slurpfile defaults "$w/default-sites.json" \
    --argjson shard_i "$shard_i" --argjson shard_k "$shard_k" '
    ($rows|from_entries) as $by_index | $defaults[0] as $s |
    {measured:false,country:"",ip:"",rtt:null,speed:null,latency_successes:0,download_successes:0,
     reliability:0,eligible:false,sites:($s|map_values(.ok)),http:($s|map_values(.code)),
     site_attempts:($s|map_values(.attempts)),site_successes:($s|map_values(.successes))} as $unmeasured |
    $tags[0] | to_entries | map(select((.key % $shard_k) == $shard_i))
    | map({tag:.value} + ($by_index[(.key|tostring)] // $unmeasured))
' > "$stage/measurements.json" 2>/dev/null || fail output-build
check_cancel
mv -f -- "$stage/measurements.json" "$out/measurements.json" || fail output-publish
[ "$failed" -eq 0 ] || fail incomplete-probe-run
# A complete run may have no eligible nodes. Comparison must reject any row
# marked unmeasured, including rows skipped when the sampling budget expired.
