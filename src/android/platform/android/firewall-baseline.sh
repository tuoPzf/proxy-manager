#!/system/bin/sh
# Read-only firewall baseline for the takeover comparison (v1.1 stage B).
#
# The capture plane is built by platform/android/firewall.sh. Before this
# package is allowed to take the plane over, the operator wants proof that the
# device's rules are still the ones that were recorded *before* the package
# existed: a plane built on top of a changed (or half-managed) rule set is how
# a capture path silently stops covering traffic.
#
# This script therefore only reads. It exports, as JSON:
#   * every managed chain: present/absent, rule count and the ordered rules
#     (`-A ...` lines) for both families, mangle + nat on IPv4 and mangle on
#     IPv6
#   * every chain reachable from those entry chains through a custom reference
#     (`-j` / `-g`, nested to any depth, cycle-safe), even one this package does
#     not build: a jump rule is part of the plane whichever tool created it, so
#     its drift has to be visible too. A target the tool reports as missing is
#     not a chain (RETURN, ACCEPT, MARK, ...) and is not recorded.
#   * `ip rule` and the configured routing table for both families
#   * the two sysctls the IPv4 plane changes (route_localnet, accept_local)
#   * the exemption set (config lists + the operator exempt files)
# Nothing here writes kernel state, creates a state directory or starts
# anything; the output file is the only artifact.
#
# A probe that fails is not silently "absent": only the tool saying the chain
# does not exist records an absence. A missing or failing tool, a permission
# error or an unreadable sysctl fails the whole collection, because a baseline
# built on a failed read would let a takeover "match" rules nobody measured.
#
# Subcommands:
#   capture OUT            write the baseline JSON to OUT (atomic replace)
#   --diff A B             compare two baselines; 0 identical, 1 drift
#                          (captured_at is ignored, everything else counts)
#   --check BASELINE       capture the live state to a temporary file, compare
#                          against BASELINE and remove the temporary. This is
#                          the hook-facing form: 0 matches, 1 differs,
#                          2 the live state could not be read
#   --check-managed BASELINE
#                          capture, then classify the drift against BASELINE:
#                          0 nothing changed or only the chains this package
#                          builds differ (repairable by `ensure`), 1 something
#                          outside them changed (entry rules, an extra rule, a
#                          reordering, routing, sysctl, exemptions, another
#                          chain an entry rule reaches), 2 the live state could
#                          not be read. With `--live FILE` the capture is read
#                          from FILE instead of the kernel: that is how the
#                          guard tick reuses the capture `--check-owned` just
#                          took instead of walking every vendor chain twice.
#   --check-owned BASELINE
#                          capture, then compare only the objects this package
#                          itself builds: its five chains (ordered content,
#                          presence, duplicates), its five entry jumps (exactly
#                          one, as the first rule of the chain), every ip rule
#                          whose priority is lower than plane.priority (the
#                          whole set, in order: a rule that runs earlier can end
#                          routing before our lookup), its routing rule (exactly
#                          one at plane.priority, its text exactly `from all
#                          fwmark <mark> lookup <table>`), the full route set of
#                          plane.table, the two sysctls, the exemption set, and
#                          the IPv6 state. Both sides must satisfy the plane's
#                          invariants before they are compared; one that does
#                          not is not evidence. Everything else (other chains,
#                          rules of a higher priority, other tables) is a
#                          diagnostic line only.
#                          0 owned objects intact, 1 owned drift (one
#                          `owned-drift: <item>` line each), 2 the state could
#                          not be read or judged, including a baseline that
#                          violates the invariants itself. With `--capture-out
#                          FILE` the live capture this verdict was computed from
#                          is published to FILE (0600, atomic replace), so a
#                          caller that also wants the managed-chain diagnosis
#                          does not have to measure the device a second time.
#   --managed-digest REF   print the digest of the managed chains as REF records
#                          them. This is the filter the build uses to record the
#                          marker, exposed so the hooks recompute it from the
#                          capture instead of trusting the recorded value.
#   --config FILE          read FILE instead of PREFIX/config/android.conf
#
# A drift report is printed as "- path=old" / "+ path=new" leaf lines, one
# pair per changed path, so the caller can log exactly which rule moved.
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"

usage() {
    printf '%s\n' 'usage: firewall-baseline.sh [--config FILE] capture OUT
       firewall-baseline.sh [--config FILE] --diff BEFORE AFTER
       firewall-baseline.sh [--config FILE] --check BASELINE
       firewall-baseline.sh [--config FILE] --check-managed BASELINE [--live FILE]
       firewall-baseline.sh [--config FILE] --check-owned BASELINE [--capture-out FILE]' >&2
    exit 2
}

conf_file=
opt_live=
opt_capture_out=
while [ "$#" -gt 0 ]; do
    case $1 in
        --config)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$conf_file" ] || usage
            conf_file=$2; shift 2 ;;
        --live)
            # Reuse a capture another run already took (see --capture-out).
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$opt_live" ] || usage
            opt_live=$2; shift 2 ;;
        --capture-out)
            # Publish the capture this run judged for a later --live run.
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$opt_capture_out" ] || usage
            opt_capture_out=$2; shift 2 ;;
        *) break ;;
    esac
done
[ "$#" -gt 0 ] || usage
conf_load "${conf_file:-$root/config/android.conf}"
conf_export
# Only the configured jq may be used; never fall back to PATH.
JQ_BUILTIN=$JQ_BIN
[ -x "$JQ_BUILTIN" ] || JQ_BUILTIN=$(command -v jq 2>/dev/null || true)
[ -n "$JQ_BUILTIN" ] && [ -x "$JQ_BUILTIN" ] || die 'no jq available to build the baseline'

IPT=$SYSTEM_BIN/iptables
IP6T=$SYSTEM_BIN/ip6tables
IP=$SYSTEM_BIN/ip
SYSCTL=$SYSTEM_BIN/sysctl

OUT_CHAIN=PH_BG_OUT
PRE_CHAIN=PH_BG_PRE
NAT_CHAIN=PH_BG_NAT

# The chains this package both writes and rewrites: the only ones a rebuild may
# touch, named per family/table/chain. A name prefix is not good enough - a
# chain called PH_BG_* that this package does not build is somebody else's
# plane, so its drift must stay outside. The build records its marker with the
# same filter (--managed-digest), and the hooks recompute it before any repair.
JQ_MANAGED="def managed(\$n):
    \$n == \"v4/iptables/mangle/$OUT_CHAIN\"
    or \$n == \"v4/iptables/mangle/$PRE_CHAIN\"
    or \$n == \"v4/iptables/nat/$NAT_CHAIN\"
    or \$n == \"v6/ip6tables/mangle/$OUT_CHAIN\"
    or \$n == \"v6/ip6tables/mangle/$PRE_CHAIN\";"
JQ_MANAGED_VIEW='[.probes[]? | select(managed(.name)) | {name, lines}]'

UID_FILE=$STATE/firewall-exempt-uids
DEST_FILE=$STATE/firewall-exempt-dests

# Android has no /tmp, so the staging area is the caller's TMPDIR when it is a
# usable directory and the private state directory otherwise (install creates
# it before the first capture; every hook entry point already owns it).
tmp_base=${TMPDIR:-}
[ -n "$tmp_base" ] && [ -d "$tmp_base" ] || tmp_base=$STATE
tmpd=$(mktemp -d "${tmp_base%/}/fw-baseline.XXXXXXXX") || die 'cannot stage the baseline'
cleanup() { rm -rf -- "$tmpd" 2>/dev/null || :; }
trap cleanup 0
trap 'exit 1' HUP INT TERM

# --- collection -------------------------------------------------------------
# Every probe becomes one JSON object {name, rc, present, absent, count, lines}.
# A missing chain/table is recorded (rc != 0, present=false, absent=true):
# "absent" is a fact the comparison must see. Any other failure fails the
# collection, so a half-readable device can never produce a baseline that
# "matches".
_seq=0
probed=' '
probe_seen() { case $probed in *" $1 "*) return 0 ;; esac; return 1; }

# The only non-zero exit that is a fact about the rules: the chain or table is
# not there. Anything else the tool printed is a failed read.
probe_absent_err() { # ERRFILE
    [ -s "$1" ] || return 1
    bb grep -q -i -E 'no chain|does not exist|bad rule|no such (chain|table|target)' \
        "$1" 2>/dev/null
}

probe() { # NAME CMD...
    _p_name=$1
    shift
    probe_seen "$_p_name" && return 0
    _seq=$((_seq + 1))
    _p_base=$tmpd/s$(printf '%04d' "$_seq")
    _p_rc=0
    "$@" > "$_p_base.raw" 2> "$_p_base.err" || _p_rc=$?
    case $_p_rc in
        0) _p_present=true; _p_absent=false ;;
        126|127)
            # The tool itself is missing or not executable: no fact about rules.
            return 1 ;;
        *)
            probe_absent_err "$_p_base.err" || return 1
            _p_present=false; _p_absent=true ;;
    esac
    probed="$probed$_p_name "
    "$JQ_BUILTIN" -R -s 'split("\n") | map(select(length > 0))' \
        < "$_p_base.raw" > "$_p_base.lines" || return 1
    "$JQ_BUILTIN" -n --arg name "$_p_name" --argjson rc "$_p_rc" \
        --argjson present "$_p_present" --argjson absent "$_p_absent" \
        --slurpfile lines "$_p_base.lines" '
        {name: $name, rc: $rc, present: $present, absent: $absent,
         count: ([$lines[0][] | select(startswith("-A "))] | length),
         lines: $lines[0]}' > "$_p_base.json" || return 1
    return 0
}

# Values that are not command output are written the same way, so the shape of
# a probe object never depends on its source.
value_probe() { # NAME VALUE
    _v_name=$1
    probe_seen "$_v_name" && return 0
    _seq=$((_seq + 1))
    _v_base=$tmpd/s$(printf '%04d' "$_seq")
    printf '%s\n' "${2-}" > "$_v_base.raw" || return 1
    probed="$probed$_v_name "
    "$JQ_BUILTIN" -R -s 'split("\n") | map(select(length > 0))' \
        < "$_v_base.raw" > "$_v_base.lines" || return 1
    "$JQ_BUILTIN" -n --arg name "$_v_name" --argjson rc 0 \
        --slurpfile lines "$_v_base.lines" '
        {name: $name, rc: 0, present: true, absent: false,
         count: ([$lines[0][] | select(startswith("-A "))] | length),
         lines: $lines[0]}' > "$_v_base.json" || return 1
    return 0
}

# A sysctl that cannot be read is a failed read, not a value of "": the plane
# depends on both keys and a blank would compare equal to another failed read.
read_sysctl() { # KEY -> value | 1
    _rs_key=$1
    if [ -x "$SYSCTL" ]; then
        if _rs_val=$("$SYSCTL" -n "$_rs_key" 2>/dev/null); then
            case $_rs_val in ''|*[!0-9]*) return 1 ;; esac
            printf '%s\n' "$_rs_val"
            return 0
        fi
    fi
    _rs_path=/proc/sys/$(printf '%s\n' "$_rs_key" | bb tr '.' '/')
    [ -r "$_rs_path" ] || return 1
    _rs_val=$(cat "$_rs_path" 2>/dev/null) || return 1
    case $_rs_val in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_rs_val"
}

# The exemption set is the two config lists merged with the two operator files,
# de-duplicated and sorted. Rule order inside a chain is a separate probe; this
# only answers "which uids/destinations are exempt".
collect_uids() {
    for _cu_tok in $EXEMPT_UIDS; do
        printf '%s\n' "$_cu_tok"
    done
    if [ -f "$UID_FILE" ] && [ ! -L "$UID_FILE" ]; then
        while IFS= read -r _cu_line; do
            case $_cu_line in ''|'#'*) continue ;; esac
            printf '%s\n' "$_cu_line"
        done < "$UID_FILE"
    fi
}

collect_dests() {
    for _cd_tok in $EXEMPT_DESTS; do
        printf '%s\n' "$_cd_tok"
    done
    if [ -f "$DEST_FILE" ] && [ ! -L "$DEST_FILE" ]; then
        while IFS= read -r _cd_line; do
            case $_cd_line in ''|'#'*) continue ;; esac
            printf '%s\n' "$_cd_line"
        done < "$DEST_FILE"
    fi
}

# One `-S -t TABLE` dump answers every chain question for that table: the old
# walk ran `-S <chain>` once per chain (20+7+20 chains), and each of those execs
# costs a loader run and a full read of the tool. The dump already contains the
# chain headers (`-P`/`-N`) and each chain's rules in kernel order, so the
# reachable closure is computed in one jq process per table. The probe objects
# it emits are byte-for-byte the ones the per-chain reads produced: same names,
# same `rc`, `present`, `absent`, `count` and ordered `lines`, because a slice
# of the dump for one chain is exactly what `-S <chain>` prints (`-P`/`-N` line
# first, then its `-A` rules). That keeps old baselines comparable: schema
# stays 1 and `--diff`/`--check-owned` need no migration marker.
#
# Only a successful table read is a measurement. A table error that names a
# missing table/chain is a fact about the rules and records every entry chain of
# that table as absent with that rc; any other error fails the whole capture, so
# a baseline is never built on a half-read table.
JQ_TABLE_PROBES='
def tok:
    . as $s
    | ($s | length) as $n
    | reduce range(0; $n) as $i
        ({toks: [], cur: null, curq: false, q: 0, esc: false};
         ($s[$i:$i + 1]) as $ch
         | if .esc then
               .cur = ((.cur // "") + $ch) | .esc = false
           elif $ch == "\\" then
               .cur = (.cur // "") | .esc = true
           elif .q == 1 then
               if $ch == "\"" then .q = 0 | .cur = (.cur // "")
               else .cur = ((.cur // "") + $ch) end
           elif $ch == "\"" then
               .q = 1 | .curq = true | .cur = (.cur // "")
           elif $ch == " " or $ch == "\t" then
               if .cur == null then .
               else .toks = (.toks + [{t: .cur, q: .curq}])
                    | .cur = null | .curq = false end
           else .cur = ((.cur // "") + $ch) end)
    | if .esc or .q == 1 then error("unterminated token")
      elif .cur == null then .toks
      else .toks + [{t: .cur, q: .curq}] end;
def jtok: . == "-j" or . == "--jump" or . == "-g" or . == "--goto";
def jlike: (jtok | not)
    and (startswith("-j") or startswith("-g")
         or startswith("--jump") or startswith("--goto"));
def jtarget: test("^[A-Za-z0-9_][A-Za-z0-9_.:@-]*$");
def targets:
    [ .[]
      | tok as $tk
      | ([range(0; $tk | length) | select($tk[.] | .q | not)]) as $unq
      | ([$unq[] as $i | $tk[$i].t]) as $ut
      | ([range(0; $ut | length) | select($ut[.] | jlike)]) as $odd
      | ([range(0; $ut | length) | select($ut[.] | jtok)]) as $hit
      | if ($odd | length) > 0 then error("unparsable jump token")
        elif ($hit | length) > 1 then error("more than one jump target")
        elif ($hit | length) == 1 then
            ($tk[$unq[$hit[0]] + 1] // null) as $c
            | if $c == null then error("missing jump target")
              elif $c.q then error("quoted jump target")
              elif ($c.t | jtarget | not) then error("unparsable jump target")
              else $c.t end
        else empty end
    ]
    | unique;
def walk($chains; $rules; $start):
    {q: $start, seen: {}, out: []}
    | until((.q | length) == 0;
        (.q[0]) as $n
        | .q = (.q[1:])
        | if (.seen[$n] // false) then .
          else .seen[$n] = true
            | if ($chains[$n] // false) then
                .out = (.out + [$n])
                | (.seen) as $seen
                | .q = (.q + [ ($rules[$n] // [] | targets[]) as $t
                               | select(($seen[$t] // false) | not) | $t ])
              else . end
          end)
    | .out;
. as $raw
| (if $tbl_present == 1
   then ($raw | split("\n") | map(select(length > 0)))
   else [] end) as $lines
| (reduce $lines[] as $l ({chains: {}, lines: {}};
     ($l | split(" ") | map(select(length > 0))) as $f
     | if ($f | length) == 0 then .
       elif ($f | length) < 2 then error("unparsable rule line")
       elif ($f[0] == "-P" or $f[0] == "-N") then
           .chains[$f[1]] = true
           | .lines[$f[1]] = ((.lines[$f[1]] // []) + [$l])
       elif $f[0] == "-A" then
           .lines[$f[1]] = ((.lines[$f[1]] // []) + [$l])
       else . end)) as $m
| ($entries | split(" ") | map(select(length > 0))) as $entrylist
| ((walk($m.chains; $m.lines; $entrylist) + $entrylist) | unique) as $nodes
| [ $nodes[] as $n
    | if ($m.chains[$n] // false) then
        {name: ($prefix + "/" + $n), rc: 0, present: true, absent: false,
         count: ((($m.lines[$n] // []) | map(select(startswith("-A ")))) | length),
         lines: ($m.lines[$n] // [])}
      else
        {name: ($prefix + "/" + $n), rc: $rc, present: false, absent: true,
         count: 0, lines: []}
      end ]
'

probe_table() { # PREFIX TOOL TABLE ENTRY...
    _pt_prefix=$1
    _pt_tool=$2
    _pt_table=$3
    shift 3
    [ "$#" -gt 0 ] || return 1
    _seq=$((_seq + 1))
    _pt_base=$tmpd/pt$(printf '%04d' "$_seq")
    _pt_rc=0
    "$_pt_tool" -w 2 -t "$_pt_table" -S \
        > "$_pt_base.raw" 2> "$_pt_base.err" || _pt_rc=$?
    _pt_present=0
    _pt_arc=1
    case $_pt_rc in
        0) _pt_present=1 ;;
        126|127)
            # The tool itself is missing or not executable: no fact about rules.
            return 1 ;;
        *)
            probe_absent_err "$_pt_base.err" || return 1
            _pt_arc=$_pt_rc ;;
    esac
    "$JQ_BUILTIN" -R -s --arg prefix "$_pt_prefix" --argjson rc "$_pt_arc" \
        --argjson tbl_present "$_pt_present" --arg entries "$*" \
        "$JQ_TABLE_PROBES" < "$_pt_base.raw" > "$_pt_base.json" || return 1
    return 0
}

probe_plane4() {
    probe_table 'v4/iptables/mangle' "$IPT" mangle \
        OUTPUT PREROUTING "$OUT_CHAIN" "$PRE_CHAIN" || return 1
    probe_table 'v4/iptables/nat' "$IPT" nat \
        OUTPUT "$NAT_CHAIN" || return 1
    return 0
}

probe_plane6() {
    probe_table 'v6/ip6tables/mangle' "$IP6T" mangle \
        OUTPUT PREROUTING "$OUT_CHAIN" "$PRE_CHAIN" || return 1
    return 0
}

collect_probes() {
    probe_plane4 || return 1
    probe_plane6 || return 1
    # Routing: the rule and the table the plane depends on, per family.
    probe 'v4/ip/rule' "$IP" -4 rule show || return 1
    probe 'v4/ip/route-table' "$IP" -4 route show table "$FW_TABLE" || return 1
    probe 'v6/ip/rule' "$IP" -6 rule show || return 1
    probe 'v6/ip/route-table' "$IP" -6 route show table "$FW_TABLE" || return 1
    # The two sysctls the IPv4 plane sets; an unreadable one fails the capture.
    _cp_rl=$(read_sysctl net.ipv4.conf.lo.route_localnet) || return 1
    value_probe 'sysctl/route_localnet' "$_cp_rl" || return 1
    _cp_al=$(read_sysctl net.ipv4.conf.lo.accept_local) || return 1
    value_probe 'sysctl/accept_local' "$_cp_al" || return 1
    return 0
}

collect_exempt_json() { # OUT
    _ce_out=$1
    collect_uids | LC_ALL=C sort -u > "$tmpd/uids.txt" || return 1
    collect_dests | LC_ALL=C sort -u > "$tmpd/dests.txt" || return 1
    "$JQ_BUILTIN" -R -s 'split("\n") | map(select(length > 0))' \
        < "$tmpd/uids.txt" > "$tmpd/uids.json" || return 1
    "$JQ_BUILTIN" -R -s 'split("\n") | map(select(length > 0))' \
        < "$tmpd/dests.txt" > "$tmpd/dests.json" || return 1
    "$JQ_BUILTIN" -n --slurpfile uids "$tmpd/uids.json" \
        --slurpfile dests "$tmpd/dests.json" \
        '{uids: $uids[0], dests: $dests[0]}' > "$_ce_out" || return 1
    return 0
}

assemble() { # OUT
    _as_out=$1
    collect_probes || return 1
    collect_exempt_json "$tmpd/exempt.json" || return 1
    # Table dumps emit one array per family/table; the single-value and command
    # probes still emit one object each. Flatten both shapes, then sort by name:
    # the capture bytes do not depend on which probe produced them.
    "$JQ_BUILTIN" -s '[.[] | if type == "array" then .[] else . end] | sort_by(.name)' \
        "$tmpd"/pt[0-9]*.json "$tmpd"/s[0-9]*.json > "$tmpd/probes.json" || return 1
    "$JQ_BUILTIN" -n \
        --arg at "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        --arg mark "$FW_MARK" --argjson table "$FW_TABLE" \
        --argjson priority "$FW_PRIORITY" --argjson tproxy "$TPROXY_PORT" \
        --slurpfile probes "$tmpd/probes.json" \
        --slurpfile exempt "$tmpd/exempt.json" '
        ($probes[0]) as $p
        | def rules($n): ($p[] | select(.name == $n) | .lines) // [];
          def count($n): ($p[] | select(.name == $n) | .count);
        {schema: 1,
         captured_at: $at,
         plane: {mark: $mark, table: $table, priority: $priority,
                 tproxy_port: $tproxy},
         probes: $p,
         counts: (reduce $p[] as $x ({}; .[$x.name] = $x.count)),
         rules: {v4: rules("v4/ip/rule"), v6: rules("v6/ip/rule")},
         routes: {v4: rules("v4/ip/route-table"),
                  v6: rules("v6/ip/route-table")},
         sysctl: {route_localnet: (rules("sysctl/route_localnet") | .[0] // ""),
                  accept_local: (rules("sysctl/accept_local") | .[0] // "")},
         exempt: $exempt[0]}' > "$_as_out" || return 1
    return 0
}

# --- capture ----------------------------------------------------------------
cmd_capture() { # OUT
    _cc_out=${1:-}
    [ -n "$_cc_out" ] || usage
    case $_cc_out in /*) ;; *) _cc_out=$PWD/$_cc_out ;; esac
    _cc_dir=${_cc_out%/*}
    [ -n "$_cc_dir" ] || _cc_dir=/
    [ -d "$_cc_dir" ] && [ ! -L "$_cc_dir" ] || die "baseline directory is not a plain directory: $_cc_dir"
    _cc_tmp=$tmpd/capture.json
    assemble "$_cc_tmp" || die 'cannot build the baseline'
    _cc_pub=$_cc_dir/.fw-baseline.$$.tmp
    if ! cp -- "$_cc_tmp" "$_cc_pub" 2>/dev/null ||
        ! bb chmod 600 -- "$_cc_pub" 2>/dev/null ||
        ! bb mv -fT -- "$_cc_pub" "$_cc_out"; then
        bb rm -f -- "$_cc_pub" 2>/dev/null || :
        die "cannot publish the baseline: $_cc_out"
    fi
    printf 'baseline: %s\n' "$_cc_out"
    return 0
}

# --- comparison -------------------------------------------------------------
# Leaf-level difference between two canonical forms: one "- path=old" line for
# a value only/most recently seen before, one "+ path=new" line after. Array
# indices are part of the path, so a moved rule is reported, not hidden.
diff_canonical() { # A_CANON B_CANON
    "$JQ_BUILTIN" -n --slurpfile a "$1" --slurpfile b "$2" '
        def kv:
            reduce (paths(scalars) as $p
                    | {k: ($p | map(tostring) | join(".")), v: getpath($p)})
                   as $x ({}; .[$x.k] = $x.v);
        ($a[0] | kv) as $A
        | ($b[0] | kv) as $B
        | ([($A | keys[]), ($B | keys[])] | unique[]) as $k
        | select(($A | has($k)) != ($B | has($k))
                 or (($A | has($k)) and ($A[$k] != $B[$k])))
        | (if ($A | has($k)) then "- " + $k + "=" + ($A[$k] | tojson)
           else "- " + $k + "=<absent>" end),
          (if ($B | has($k)) then "+ " + $k + "=" + ($B[$k] | tojson)
           else "+ " + $k + "=<absent>" end)'
}

cmd_diff() { # BEFORE AFTER
    _df_a=${1:-}
    _df_b=${2:-}
    [ -n "$_df_a" ] && [ -n "$_df_b" ] || usage
    [ -f "$_df_a" ] && [ ! -L "$_df_a" ] || die "baseline is not a regular file: $_df_a"
    [ -f "$_df_b" ] && [ ! -L "$_df_b" ] || die "baseline is not a regular file: $_df_b"
    "$JQ_BUILTIN" -S 'del(.captured_at)' "$_df_a" > "$tmpd/a.canon" 2>/dev/null ||
        die "cannot parse baseline: $_df_a"
    "$JQ_BUILTIN" -S 'del(.captured_at)' "$_df_b" > "$tmpd/b.canon" 2>/dev/null ||
        die "cannot parse baseline: $_df_b"
    if cmp -s -- "$tmpd/a.canon" "$tmpd/b.canon"; then
        printf 'baseline: identical\n'
        return 0
    fi
    printf 'baseline: drift\n'
    diff_canonical "$tmpd/a.canon" "$tmpd/b.canon" || :
    return 1
}

# BASELINE must be a readable capture; anything else cannot be compared.
baseline_readable() { # PATH
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    "$JQ_BUILTIN" -e 'type == "object" and (.probes | type == "array")' \
        "$1" >/dev/null 2>&1
}

cmd_check() { # BASELINE
    _ck_base=${1:-}
    [ -n "$_ck_base" ] || usage
    [ -f "$_ck_base" ] && [ ! -L "$_ck_base" ] ||
        { printf 'baseline: missing %s\n' "$_ck_base"; return 1; }
    _ck_now=$tmpd/live.json
    assemble "$_ck_now" || { printf 'baseline: cannot capture live state\n'; return 2; }
    cmd_diff "$_ck_base" "$_ck_now"
}

# Which side of the package's own boundary a changed leaf lives on. A leaf is
# managed only when its probe names one of the chains this package builds - an
# exact family/table/chain list, not a name prefix - so a foreign PH_BG_* chain,
# an entry chain, an ip rule, a route, a sysctl, an exemption or a plane
# parameter is always outside. Managed means "a rule this package both writes
# and rewrites": a difference there is what `ensure` may rebuild.
CLASSIFY_JQ='
    def norm:
        . as $d
        | {probes: (reduce (($d.probes // [])[]) as $p ({}; .[$p.name] = ($p | del(.name)))),
           counts: ($d.counts // {}),
           rules: ($d.rules // {}),
           routes: ($d.routes // {}),
           sysctl: ($d.sysctl // {}),
           exempt: ($d.exempt // {}),
           plane: ($d.plane // {})};
    def kv:
        reduce (paths(scalars) as $p
                | {k: ($p | map(tostring) | join(".")), v: getpath($p)})
               as $x ({}; .[$x.k] = $x.v);
    ($a[0] | norm | kv) as $A
    | ($b[0] | norm | kv) as $B
    | ([($A | keys[]), ($B | keys[])] | unique[]) as $k
    | select(($A | has($k)) != ($B | has($k))
             or (($A | has($k)) and ($A[$k] != $B[$k])))
    | ($k | split(".")) as $part
    | (if (($part[0] == "probes" or $part[0] == "counts")
           and managed($part[1] // ""))
       then "managed" else "outside" end) as $scope
    | $scope + " " + $k
'

cmd_check_managed() { # BASELINE
    _ckm_base=${1:-}
    [ -n "$_ckm_base" ] || usage
    [ -f "$_ckm_base" ] && [ ! -L "$_ckm_base" ] ||
        { printf 'baseline: missing %s\n' "$_ckm_base"; return 1; }
    baseline_readable "$_ckm_base" ||
        { printf 'baseline: cannot parse %s\n' "$_ckm_base"; return 2; }
    if [ -n "$opt_live" ]; then
        # Reuse a capture another run took moments ago (`--check-owned
        # --capture-out`): the same measurement, not a second one. A file that
        # does not parse is still "cannot read", never "no drift".
        baseline_readable "$opt_live" ||
            { printf 'baseline: cannot parse %s\n' "$opt_live"; return 2; }
        _ckm_now=$opt_live
    else
        _ckm_now=$tmpd/live.json
        assemble "$_ckm_now" || { printf 'baseline: cannot capture live state\n'; return 2; }
    fi
    if ! "$JQ_BUILTIN" -r -n --slurpfile a "$_ckm_base" --slurpfile b "$_ckm_now" \
            "$JQ_MANAGED$CLASSIFY_JQ" > "$tmpd/classified" 2>/dev/null; then
        printf 'baseline: cannot classify the drift\n'
        return 2
    fi
    if [ ! -s "$tmpd/classified" ]; then
        printf 'managed-drift: none\n'
        return 0
    fi
    if bb grep -q '^outside ' "$tmpd/classified"; then
        printf 'managed-drift: outside\n'
        bb sed -n 's/^/- /p' "$tmpd/classified"
        return 1
    fi
    printf 'managed-drift: managed\n'
    bb sed -n 's/^/- /p' "$tmpd/classified"
    return 0
}

# --- owned view -------------------------------------------------------------
# The hot path may only be gated on what this package itself built. The capture
# above measures the whole rule closure, which is what a takeover needs; but a
# running plane is judged on a much smaller set, because a netd or vendor update
# that adds a rule somewhere else must not freeze the device:
#
#   * the five chains this package builds, as ordered rule lines (presence and
#     duplicates included: a chain that appears twice, or gains a rule, is a
#     change of our own object);
#   * the five entry jumps, each exactly one and as the first rule of its chain.
#     That says the jump is the first rule of that hook chain and nothing more:
#     it does not promise the capture path sees every packet. A RETURN from our
#     own chain, a later rule of the same hook chain, another table or another
#     hook can still act on traffic after us;
#   * every ip rule whose priority is lower than plane.priority, as an ordered
#     list of full lines. A rule that runs before our lookup can match
#     already-marked traffic and end routing before plane.priority is reached,
#     so the whole earlier segment is compared, not only our own rule;
#   * the routing rule at plane.priority: exactly one, its text exactly
#     `from all fwmark <mark> lookup <table>`, and carrying the configured
#     fwmark base and table. A second rule at the same priority could shadow
#     ours and is therefore drift;
#   * the complete route set of plane.table (not just `local default dev lo`:
#     a more specific route or a throw in that table changes where captured
#     traffic goes);
#   * the two sysctls, the exemption set, and the IPv6 state.
#
# Both sides must satisfy those invariants before they are compared: presence of
# the chains, one entry at index 0, one exact routing rule, a terminating
# `local default dev lo` and no `throw` in the table, and both sysctls at 1. An
# equal-but-invalid pair (both missing the chain, both with the entry at index 1,
# both with mark_ok=false) is not "no drift": a bad baseline cannot authorise a
# takeover (exit 2), and a bad live state is owned drift (exit 1).
#
# Every other leaf of the capture (other chains, other ip rules, other tables)
# is deliberately absent from the view: it can change without a verdict, and
# cmd_check_owned prints one diagnostic line when the full captures still
# differ. A capture that cannot answer one of the questions above (a missing
# probe, a section that is not the expected shape, a sysctl read as a number)
# is exit 2, never "no drift": an unreadable owned object proves nothing.
#
# The verdict covers only this capture plane's own routing/marking/capture
# invariants. It is not a statement about the rest of the device's firewall.
OWNED_VALIDATE_JQ='
def pok($by; $n):
    (($by[$n] // null) | type) == "object"
    and (($by[$n].lines | type) == "array")
    and (($by[$n].present | type) == "boolean");
. as $doc
| (if (($doc | type) != "object") then "document"
   elif (($doc.rules | type) != "object") then "rules"
   elif (($doc.rules.v4 | type) != "array") then "rules.v4"
   elif (($doc.rules.v6 | type) != "array") then "rules.v6"
   elif (($doc.routes | type) != "object") then "routes"
   elif (($doc.routes.v4 | type) != "array") then "routes.v4"
   elif (($doc.routes.v6 | type) != "array") then "routes.v6"
   elif (($doc.sysctl | type) != "object") then "sysctl"
   elif (($doc.exempt | type) != "object") then "exempt"
   elif (($doc.plane | type) != "object") then "plane"
   else null end) as $bad
| if $bad != null then $bad else
  (if (($doc.probes | type) == "array") then $doc.probes else [] end) as $ps
  | ([$ps[] | {(.name): .}] | add // {}) as $by
  | (if (($doc.rules.v6 | length) > 0) then "on" else "off" end) as $v6
  | (["v4/iptables/mangle/OUTPUT", "v4/iptables/mangle/PREROUTING",
      "v4/iptables/nat/OUTPUT", "v4/iptables/mangle/PH_BG_OUT",
      "v4/iptables/mangle/PH_BG_PRE", "v4/iptables/nat/PH_BG_NAT",
      "v4/ip/rule", "v4/ip/route-table"]
     + (if $v6 == "on"
        then ["v6/ip6tables/mangle/OUTPUT", "v6/ip6tables/mangle/PREROUTING",
              "v6/ip6tables/mangle/PH_BG_OUT", "v6/ip6tables/mangle/PH_BG_PRE",
              "v6/ip/rule", "v6/ip/route-table"]
        else [] end)) as $need
  | ([$need[] | select((pok($by; .)) | not)] | first) as $badprobe
  | if $badprobe != null then "probe " + $badprobe
    elif (($doc.sysctl.route_localnet | type) != "string")
         or ($doc.sysctl.route_localnet == "") then "sysctl.route_localnet"
    elif (($doc.sysctl.accept_local | type) != "string")
         or ($doc.sysctl.accept_local == "") then "sysctl.accept_local"
    elif (($doc.exempt.uids | type) != "array") then "exempt.uids"
    elif (($doc.exempt.dests | type) != "array") then "exempt.dests"
    elif (($doc.plane.mark | type) != "string") or ($doc.plane.mark == "") then "plane.mark"
    elif (($doc.plane.table | type) != "number") then "plane.table"
    else "ok" end
  end
'

# The view itself. $pri/$table/$mark are the configuration this run uses, $v6
# is the state both captures agreed on. When IPv6 is off the v6 objects are not
# part of the plane and are deleted, so a v6 stack that is simply not there
# cannot compare unequal to another capture of the same device.
OWNED_VIEW_JQ='
def tok:
    . as $s
    | ($s | length) as $n
    | reduce range(0; $n) as $i
        ({toks: [], cur: null, curq: false, q: 0, esc: false};
         ($s[$i:$i + 1]) as $ch
         | if .esc then .cur = ((.cur // "") + $ch) | .esc = false
           elif $ch == "\\" then .cur = (.cur // "") | .esc = true
           elif .q == 1 then
               if $ch == "\"" then .q = 0 | .cur = (.cur // "")
               else .cur = ((.cur // "") + $ch) end
           elif $ch == "\"" then .q = 1 | .curq = true | .cur = (.cur // "")
           elif $ch == " " or $ch == "\t" then
               if .cur == null then .
               else .toks = (.toks + [{t: .cur, q: .curq}])
                    | .cur = null | .curq = false end
           else .cur = ((.cur // "") + $ch) end)
    | if .esc or .q == 1 then error("unterminated token")
      elif .cur == null then .toks
      else .toks + [{t: .cur, q: .curq}] end;
def jidx($target):
    (try (tok) catch null) as $t
    | if $t == null then []
      else [range(0; ($t | length) - 1) as $i
            | select(($t[$i].q | not)
                     and ($t[$i].t == "-j" or $t[$i].t == "--jump"
                          or $t[$i].t == "-g" or $t[$i].t == "--goto"))
            | select(($t[$i + 1].q | not) and $t[$i + 1].t == $target)
            | $i]
      end;
def entry($p; $target):
    (($p.lines // []) | map(select(startswith("-A ")))) as $r
    | [range(0; $r | length) as $i
       | select(($r[$i] | jidx($target)) | length > 0)
       | $i] as $hits
    # `index` is deliberately absent from the compared view: the position of our
    # jump inside OUTPUT is decided by whatever else writes that chain, and a
    # prepended jump by another manager must not look like our own drift.
    | {count: ($hits | length),
       line: (if ($hits | length) > 0 then $r[$hits[0]] else "" end)};
def chain($p):
    {present: (($p.present // false) == true),
     lines: (($p.lines // []) | map(select(startswith("-A "))))};
def fields($l): ($l | gsub("\t"; " ") | split(" ") | map(select(length > 0)));
def field($l; $n):
    (fields($l)) as $f
    | ([range(0; $f | length) | select($f[.] == $n) | $f[. + 1]] | first) // null;
# Priority of an `ip rule show` line (`<number>:\t...`), null when unparsable.
def prio($l):
    (try ($l | capture("^(?<p>[0-9]+):").p) catch null) as $p
    | if $p == null then null else ($p | tonumber) end;
# Every rule that runs before the priority of this plane, in the order the
# kernel prints them. A rule there can match already-marked traffic and end
# routing before our lookup is reached, so the whole segment is compared as an
# ordered list, not just our line.
def before($lines; $pri):
    [($lines // [])[] | (prio(.)) as $p | select($p != null and $p < $pri)];
def ruletext($line):
    # `ip rule show` pads the line (a trailing space after the table); both ends
    # are trimmed so the comparison is against the words, not the formatting.
    ($line | sub("^[0-9]+:"; "") | gsub("[ \t]+"; " ")
           | sub("^ "; "") | sub(" $"; ""))
    // "";
def ruleview($lines; $pri; $table; $mark):
    ([($lines // [])[] | select(test("^" + ($pri | tostring) + ":"))]) as $hit
    | (($hit | length) == 1) as $one
    | (if $one then (field($hit[0]; "fwmark") // "") else "" end) as $m
    | (if $one then (field($hit[0]; "lookup") // "") else "" end) as $lk
    | {count: ($hit | length),
       line: (if $one then $hit[0]
              elif ($hit | length) > 1 then ($hit | join(" | ")) else "" end),
       mark_ok: ($one and (($m | split("/")[0]) == ($mark | split("/")[0]))),
       lookup_ok: ($one and ($lk == ($table | tostring))),
       text_ok: ($one and ((ruletext($hit[0])) ==
                           ("from all fwmark " + $mark + " lookup " + ($table | tostring))))};
. as $d
| ($d.probes // []) as $ps
| ([$ps[] | {(.name): .}] | add // {}) as $by
| ($pri | tonumber) as $pn
| {v6: $v6,
   chains: {
       "v4/nat/PH_BG_NAT": chain($by["v4/iptables/nat/PH_BG_NAT"] // {}),
       "v4/mangle/PH_BG_OUT": chain($by["v4/iptables/mangle/PH_BG_OUT"] // {}),
       "v4/mangle/PH_BG_PRE": chain($by["v4/iptables/mangle/PH_BG_PRE"] // {}),
       "v6/mangle/PH_BG_OUT": chain($by["v6/ip6tables/mangle/PH_BG_OUT"] // {}),
       "v6/mangle/PH_BG_PRE": chain($by["v6/ip6tables/mangle/PH_BG_PRE"] // {})},
   entries: {
       "v4/nat/OUTPUT": entry($by["v4/iptables/nat/OUTPUT"] // {}; "PH_BG_NAT"),
       "v4/mangle/OUTPUT": entry($by["v4/iptables/mangle/OUTPUT"] // {}; "PH_BG_OUT"),
       "v4/mangle/PREROUTING": entry($by["v4/iptables/mangle/PREROUTING"] // {}; "PH_BG_PRE"),
       "v6/mangle/OUTPUT": entry($by["v6/ip6tables/mangle/OUTPUT"] // {}; "PH_BG_OUT"),
       "v6/mangle/PREROUTING": entry($by["v6/ip6tables/mangle/PREROUTING"] // {}; "PH_BG_PRE")},
   rpdb_before: (({v4: before($d.rules.v4; $pn)})
                 + (if $v6 == "on" then {v6: before($d.rules.v6; $pn)} else {} end)),
   rpdb: (({v4: ruleview($d.rules.v4; $pri; $table; $mark)})
          + (if $v6 == "on" then {v6: ruleview($d.rules.v6; $pri; $table; $mark)} else {} end)),
   routes: (({v4: ($d.routes.v4 // [])})
            + (if $v6 == "on" then {v6: ($d.routes.v6 // [])} else {} end)),
   sysctl: {route_localnet: $d.sysctl.route_localnet,
            accept_local: $d.sysctl.accept_local},
   exempt: {uids: ($d.exempt.uids // []), dests: ($d.exempt.dests // [])}}
| if $v6 == "on" then .
  else del(.chains["v6/mangle/PH_BG_OUT"], .chains["v6/mangle/PH_BG_PRE"],
           .entries["v6/mangle/OUTPUT"], .entries["v6/mangle/PREROUTING"],
           .rpdb_before.v6)
  end
'

# Invariants of the owned view, one violated path per line. These are checked
# on each side *before* the two views are compared: equality alone is not
# validity (two captures can agree on a missing chain, on an entry at index 1,
# or on mark_ok=false). A bad baseline is exit 2 (it cannot authorise anything);
# a bad live state is exit 1.
OWNED_INVARIANTS_JQ='
def rtokens: gsub("\t"; " ") | split(" ") | map(select(length > 0));
def is_default:
    rtokens as $f
    | (($f | index("local")) != null)
      and (($f | index("default")) != null)
      and (($f | index("dev")) as $i
           | $i != null and ($f[$i + 1] // "") == "lo");
def has_default: any(.[]; is_default);
def any_throw: any(.[]; (rtokens[0] // "") == "throw");
. as $v
| [
    ($v.chains | to_entries[]
     | select(.value.present != true) | "chains." + .key + ".present"),
    ($v.entries | to_entries[]
     | select(.value.count != 1) | "entries." + .key + ".count"),
    # The entry must exist exactly once with its recorded text; its position is
    # not an invariant. Another manager (the Xiaomi wmsctrl ruleset, a VPN app) legitimately
    # prepends its own jump to OUTPUT, and requiring index 0 would reject every
    # such device forever. A preceding jump can shadow the redirect, so the
    # actual index is reported as a diagnostic instead.
    # A present but empty chain cannot implement any marking or capture: the
    # baseline of a real build is never empty, so an empty one is not "valid".
    ($v.chains | to_entries[]
     | select((.value.present == true) and ((.value.lines | length) == 0))
     | "chains." + .key + ".empty"),
    ($v.rpdb | to_entries[]
     | select(.value.count != 1) | "rpdb." + .key + ".count"),
    ($v.rpdb | to_entries[]
     | select((.value.count == 1) and ((.value.mark_ok | not)))
     | "rpdb." + .key + ".mark_ok"),
    ($v.rpdb | to_entries[]
     | select((.value.count == 1) and ((.value.lookup_ok | not)))
     | "rpdb." + .key + ".lookup_ok"),
    ($v.rpdb | to_entries[]
     | select((.value.count == 1) and ((.value.text_ok | not)))
     | "rpdb." + .key + ".line"),
    ($v.routes | to_entries[]
     | select((.value | has_default) | not) | "routes." + .key + ".default"),
    ($v.routes | to_entries[]
     | select(.value | any_throw) | "routes." + .key + ".throw"),
    (if $v.sysctl.route_localnet != "1" then "sysctl.route_localnet" else empty end),
    (if $v.sysctl.accept_local != "1" then "sysctl.accept_local" else empty end)
  ]
| .[]
'

# One changed leaf of the owned view per line, as a dotted path. Indices are
# part of the path, so a reordered rule is reported where it moved.
OWNED_DIFF_JQ='
def kv:
    reduce (paths(scalars) as $p
            | {k: ($p | map(tostring) | join(".")), v: getpath($p)})
           as $x ({}; .[$x.k] = $x.v);
($a[0] | kv) as $A
| ($b[0] | kv) as $B
| ([($A | keys[]), ($B | keys[])] | unique[]) as $k
| select(($A | has($k)) != ($B | has($k))
         or (($A | has($k)) and ($A[$k] != $B[$k])))
| $k
'

# on|off for one capture; empty when the rules section cannot be read.
owned_v6_state() { # FILE
    "$JQ_BUILTIN" -r '
        if ((.rules.v6 // null) | type) != "array" then ""
        elif ((.rules.v6 | length) > 0) then "on" else "off" end' "$1" 2>/dev/null
}

owned_validate() { # FILE -> "ok" or a reason
    "$JQ_BUILTIN" -r "$OWNED_VALIDATE_JQ" "$1" 2>/dev/null
}

owned_view() { # FILE OUT V6
    "$JQ_BUILTIN" -S "$OWNED_VIEW_JQ" --arg pri "$FW_PRIORITY" \
        --argjson table "$FW_TABLE" --arg mark "$FW_MARK" --arg v6 "$3" \
        "$1" > "$2" || return 1
    # An empty view would compare equal to another empty one; a capture that
    # produced no view is a failed read, never "no drift".
    [ -s "$2" ]
}

cmd_check_owned() { # BASELINE
    _co_base=${1:-}
    [ -n "$_co_base" ] || usage
    [ -f "$_co_base" ] && [ ! -L "$_co_base" ] ||
        { printf 'owned: missing %s\n' "$_co_base"; return 2; }
    baseline_readable "$_co_base" ||
        { printf 'owned: cannot parse %s\n' "$_co_base"; return 2; }
    _co_now=$tmpd/owned-live-capture.json
    assemble "$_co_now" || { printf 'owned: cannot capture live state\n'; return 2; }
    # Publish the bytes this verdict is computed from before judging them: a
    # caller that also wants the managed-chain classification reuses them
    # (`--check-managed --live`) instead of measuring the kernel again. The
    # capture is written even when the verdict below is "drift": it is the same
    # measurement either way, and the consumer's verdict is its own.
    if [ -n "$opt_capture_out" ]; then
        if ! bb cp -f -- "$_co_now" "$opt_capture_out" 2>/dev/null ||
            ! bb chmod 600 -- "$opt_capture_out" 2>/dev/null; then
            printf 'owned: cannot publish the live capture\n'
            return 2
        fi
    fi

    # The baseline must describe the plane this configuration builds; a capture
    # recorded under another mark/table cannot be compared with the live rules
    # of this one (it would silently "match" a plane we never built).
    _co_mark=$("$JQ_BUILTIN" -r '.plane.mark // ""' "$_co_base" 2>/dev/null) || _co_mark=
    _co_table=$("$JQ_BUILTIN" -r '.plane.table // ""' "$_co_base" 2>/dev/null) || _co_table=
    _co_pri=$("$JQ_BUILTIN" -r '.plane.priority // ""' "$_co_base" 2>/dev/null) || _co_pri=
    if [ "$_co_mark" != "$FW_MARK" ] || [ "$_co_table" != "$FW_TABLE" ] ||
        [ "$_co_pri" != "$FW_PRIORITY" ]; then
        printf 'owned: baseline plane does not match the configuration\n'
        return 2
    fi

    _co_why=$(owned_validate "$_co_base") || _co_why=
    [ "$_co_why" = ok ] ||
        { printf 'owned: cannot judge baseline (%s)\n' "${_co_why:-unreadable}"; return 2; }
    _co_why=$(owned_validate "$_co_now") || _co_why=
    [ "$_co_why" = ok ] ||
        { printf 'owned: cannot judge live state (%s)\n' "${_co_why:-unreadable}"; return 2; }

    # IPv6 is judged only when both captures agree that it is there: a stack
    # that appeared or disappeared between them is not drift of our resources,
    # and the v6 objects are not comparable, so the answer is "unknown", not 0.
    _co_b6=$(owned_v6_state "$_co_base") || _co_b6=
    _co_l6=$(owned_v6_state "$_co_now") || _co_l6=
    case $_co_b6 in
        on|off) ;;
        *) printf 'owned: cannot judge the IPv6 state of the baseline\n'; return 2 ;;
    esac
    case $_co_l6 in
        on|off) ;;
        *) printf 'owned: cannot judge the IPv6 state of the live rules\n'; return 2 ;;
    esac
    if [ "$_co_b6" != "$_co_l6" ]; then
        printf 'owned: cannot judge the IPv6 state (baseline %s, live %s)\n' \
            "$_co_b6" "$_co_l6"
        return 2
    fi

    owned_view "$_co_base" "$tmpd/owned-base-view.json" "$_co_b6" ||
        { printf 'owned: cannot build the baseline view\n'; return 2; }
    owned_view "$_co_now" "$tmpd/owned-live-view.json" "$_co_l6" ||
        { printf 'owned: cannot build the live view\n'; return 2; }

    # Validity before equality: each side must satisfy the plane's invariants.
    # A baseline that does not is not evidence and cannot authorise anything
    # (2); a live side that does not is owned drift (1).
    _co_ibad=$("$JQ_BUILTIN" -r "$OWNED_INVARIANTS_JQ" \
        "$tmpd/owned-base-view.json" 2>/dev/null) ||
        { printf 'owned: cannot judge the baseline invariants\n'; return 2; }
    if [ -n "$_co_ibad" ]; then
        printf 'owned: baseline violates the plane invariants: %s\n' \
            "$(printf '%s\n' "$_co_ibad" | bb sed -n '1p')"
        return 2
    fi
    _co_ilive=$("$JQ_BUILTIN" -r "$OWNED_INVARIANTS_JQ" \
        "$tmpd/owned-live-view.json" 2>/dev/null) ||
        { printf 'owned: cannot judge the live invariants\n'; return 2; }

    # One diagnostic line when the full captures differ: the caller logs it so
    # an operator can see what changed outside the plane. It never gates.
    _co_external=
    if "$JQ_BUILTIN" -S 'del(.captured_at)' "$_co_base" > "$tmpd/owned-a.canon" 2>/dev/null &&
        "$JQ_BUILTIN" -S 'del(.captured_at)' "$_co_now" > "$tmpd/owned-b.canon" 2>/dev/null &&
        ! cmp -s -- "$tmpd/owned-a.canon" "$tmpd/owned-b.canon"; then
        _co_external=1
    fi

    "$JQ_BUILTIN" -r -n --slurpfile a "$tmpd/owned-base-view.json" \
        --slurpfile b "$tmpd/owned-live-view.json" "$OWNED_DIFF_JQ" \
        > "$tmpd/owned.paths.diff" 2>/dev/null ||
        { printf 'owned: cannot compare the owned objects\n'; return 2; }
    if [ -n "$_co_ilive" ]; then
        printf '%s\n' "$_co_ilive" > "$tmpd/owned.paths.inv"
    else
        : > "$tmpd/owned.paths.inv"
    fi
    # Invariant and diff paths can name the same leaf; report each once.
    bb cat "$tmpd/owned.paths.diff" "$tmpd/owned.paths.inv" |
        bb sort -u > "$tmpd/owned.paths"
    if [ -s "$tmpd/owned.paths" ]; then
        while IFS= read -r _co_item; do
            [ -n "$_co_item" ] || continue
            printf 'owned-drift: %s\n' "$_co_item"
        done < "$tmpd/owned.paths"
        return 1
    fi
    [ -n "$_co_external" ] && printf 'owned: changes outside the plane ignored\n'
    printf 'owned: ok\n'
    return 0
}

# The digest the build writes into state/firewall-plane (chains_sha256): the
# managed chains of a capture, in the same canonical shape. The hooks recompute
# it from the capture, so a capture whose managed chains were edited in place is
# refused even though its own bytes still hash to plane_sha256. A capture that
# does not parse yields no digest (non-zero), never an empty one that could
# compare equal to an empty marker field.
cmd_managed_digest() { # REFERENCE
    _md_ref=${1:-}
    [ -n "$_md_ref" ] || usage
    baseline_readable "$_md_ref" || die "cannot parse baseline: $_md_ref"
    _md_view=$("$JQ_BUILTIN" -S "$JQ_MANAGED$JQ_MANAGED_VIEW" "$_md_ref" 2>/dev/null) ||
        die "cannot read managed chains from: $_md_ref"
    [ -n "$_md_view" ] || die "no managed chains in: $_md_ref"
    printf '%s\n' "$_md_view" | bb sha256sum | bb sed -n 's/ .*//p'
    return 0
}

case $1 in
    capture)
        shift
        [ -z "$opt_live$opt_capture_out" ] || usage
        [ "$#" -eq 1 ] || usage
        cmd_capture "$1" ;;
    --diff)
        shift
        [ -z "$opt_live$opt_capture_out" ] || usage
        [ "$#" -eq 2 ] || usage
        cmd_diff "$1" "$2" ;;
    --check)
        shift
        [ -z "$opt_live$opt_capture_out" ] || usage
        [ "$#" -eq 1 ] || usage
        cmd_check "$1" ;;
    --check-managed)
        shift
        [ -z "$opt_capture_out" ] || usage
        [ "$#" -ge 1 ] || usage
        _arg=$1; shift
        # The option may follow the positional (the guard tick writes it that
        # way); anything else there is a typo, not a second baseline.
        while [ "$#" -gt 0 ]; do
            case $1 in
                --live)
                    [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$opt_live" ] || usage
                    opt_live=$2; shift 2 ;;
                *) usage ;;
            esac
        done
        cmd_check_managed "$_arg" ;;
    --check-owned)
        shift
        [ -z "$opt_live" ] || usage
        [ "$#" -ge 1 ] || usage
        _arg=$1; shift
        while [ "$#" -gt 0 ]; do
            case $1 in
                --capture-out)
                    [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$opt_capture_out" ] || usage
                    opt_capture_out=$2; shift 2 ;;
                *) usage ;;
            esac
        done
        cmd_check_owned "$_arg" ;;
    --managed-digest)
        shift
        [ -z "$opt_live$opt_capture_out" ] || usage
        [ "$#" -eq 1 ] || usage
        cmd_managed_digest "$1" ;;
    *) usage ;;
esac
