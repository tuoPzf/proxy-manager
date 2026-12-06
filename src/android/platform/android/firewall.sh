#!/system/bin/sh
# Android transparent data plane owned by this package.
#
# This script builds the capture plane itself so a freshly installed device does
# not depend on another module for it. It manages only:
#   * nat PH_BG_NAT (loopback alias redirects) plus its OUTPUT jump, v4 only
#   * mangle PH_BG_OUT / PH_BG_PRE plus their OUTPUT / PREROUTING jumps (v4, v6)
#   * the configured ip rule (fwmark -> table) and the table's
#     `local default dev lo` route, per family
#   * the v4 lo route_localnet and accept_local sysctls, recorded before the
#     first change and restored by remove
#
# `apply` also records what the plane looked like once it was complete:
# state/firewall-plane-baseline.json (a read-only capture by
# platform/android/firewall-baseline.sh) and the marker state/firewall-plane
# with its digest. The guard tick classifies later drift against that capture
# and repairs only differences inside the chains this package builds; without
# the capture (or with a marker whose digests do not match) it treats the plane
# as unprovable and leaves it alone.
# It never flushes or edits any other chain and never touches another table.
# A PH_BG_* chain that already exists (for example a plane built by another tool) is the same
# plane: once this package attaches it, keeping and removing that plane is this
# package's job. A shared name is not evidence by itself, so remove only touches
# the shared names while state/firewall-plane records that we built the plane;
# without that record it changes nothing.
#
# Subcommands:
#   apply        idempotently (re)build the plane; on failure the family is left
#                detached (fail-open) rather than half-attached. Holds
#                state/firewall.lock.d and returns 75 when another run owns it.
#   ensure       cheap status; rebuild only on drift, zero change when healthy.
#   status       print "FW ok" or "FW drift:<item>"; exit 0 / 1
#   remove       detach and delete only the items this package recorded building.
#   exempt UID   record an extra owner uid (merged by the next apply/ensure)
#   exempt-host IP  record an extra exempt destination (address or CIDR)
#
# Every numeric value and list is read from config/android.conf through
# lib/paths.sh; nothing here carries a default of its own.
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
. "$root/lib/lock.sh"
conf_load "$root/config/android.conf"
conf_export

IPT=$SYSTEM_BIN/iptables
IP6T=$SYSTEM_BIN/ip6tables
IP=$SYSTEM_BIN/ip
SYSCTL=$SYSTEM_BIN/sysctl

NAT_CHAIN=PH_BG_NAT
OUT_CHAIN=PH_BG_OUT
PRE_CHAIN=PH_BG_PRE

# Single source of truth lives in config/android.conf. MARK is both the tproxy
# fibmark and the owner rule mark value.
MARK=$FW_MARK
CLEAR_MARK=$FW_CLEAR_MARK
SET_MARK=$FW_SET_MARK
CONNMASK=$FW_CONNMASK
TABLE=$FW_TABLE
PRIORITY=$FW_PRIORITY
TPROXY_PORT=$TPROXY_PORT
ALIAS_SOCKS=$FW_ALIAS_SOCKS_PORT
ALIAS_HTTP=$FW_ALIAS_HTTP_PORT
ALIAS_HEALTH=$FW_ALIAS_HEALTH_PORT
TO_SOCKS=$SOCKS_PORT
TO_HTTP=$HTTP_PORT
TO_HEALTH=$HEALTH_PORT
UIDS_SPEC=$EXEMPT_UIDS
DESTS_SPEC=$EXEMPT_DESTS
LO4=127.0.0.1
LO6=::1

UID_FILE=$STATE/firewall-exempt-uids
DEST_FILE=$STATE/firewall-exempt-dests
V6_FILE=$STATE/firewall-v6
RL_FILE=$STATE/firewall-route-localnet.orig
AL_FILE=$STATE/firewall-accept-local.orig
PLANE_FILE=$STATE/firewall-plane
PLANE_REF=$STATE/firewall-plane-baseline.json
TAKEOVER_FILE=$STATE/firewall-baseline.json
FW_LOCK=$STATE/firewall.lock.d

RL_KEY=net.ipv4.conf.lo.route_localnet
AL_KEY=net.ipv4.conf.lo.accept_local

usage() {
    printf '%s\n' 'usage: firewall.sh apply|ensure|status|remove|exempt UID|exempt-host IP' >&2
    exit 2
}

# Logs that never pollute `status` stdout: operator-facing notes go to stderr,
# and durable forensic lines go to the private log directory.
fw_note() { printf 'firewall: %s\n' "$*" >&2; }
fw_record() {
    [ "${FW_RECORD:-0}" = 1 ] || return 0
    [ -d "$LOG_DIR" ] || return 0
    printf '%s firewall: %s\n' "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" \
        >> "$LOG_DIR/firewall.log" 2>/dev/null || true
}

# --- tool wrappers ----------------------------------------------------------

# FWTOOL is set per family before these run.
i_mangle() { "$FWTOOL" -w 2 -t mangle "$@"; }
i_nat() { "$FWTOOL" -w 2 -t nat "$@"; }

set_family_tools() { # 4|6
    case $1 in
        4) FWTOOL=$IPT;  IPF=;   LO_IP=$LO4; HAVE_NAT=1; FAM=4 ;;
        6) FWTOOL=$IP6T; IPF=-6; LO_IP=$LO6; HAVE_NAT=0; FAM=6 ;;
        *) return 1 ;;
    esac
}

# -C before every -A/-I so a repeated call never duplicates a rule.
mg_add() { mg_c=$1; shift; i_mangle -C "$mg_c" "$@" >/dev/null 2>&1 || i_mangle -A "$mg_c" "$@"; }
mg_attach() { ma_c=$1; shift; i_mangle -C "$ma_c" "$@" >/dev/null 2>&1 || i_mangle -I "$ma_c" 1 "$@"; }
nat_add() { na_c=$1; shift; i_nat -C "$na_c" "$@" >/dev/null 2>&1 || i_nat -A "$na_c" "$@"; }
nat_attach() { naa_c=$1; shift; i_nat -C "$naa_c" "$@" >/dev/null 2>&1 || i_nat -I "$naa_c" 1 "$@"; }

mg_detach() { # CHAIN RULE...
    md_c=$1; shift
    while i_mangle -C "$md_c" "$@" >/dev/null 2>&1; do
        i_mangle -D "$md_c" "$@" || return 1
    done
}
nat_detach() {
    nd_c=$1; shift
    while i_nat -C "$nd_c" "$@" >/dev/null 2>&1; do
        i_nat -D "$nd_c" "$@" || return 1
    done
}

# A chain exists and is empty: -N creates it, an existing one is flushed.
ensure_chain() { i_mangle -N "$1" 2>/dev/null || i_mangle -F "$1" 2>/dev/null; }
ensure_chain_nat() { i_nat -N "$1" 2>/dev/null || i_nat -F "$1" 2>/dev/null; }

# --- exemption lists --------------------------------------------------------

uids=
dest4=
dest6=
add_uid() { case " $uids " in *" $1 "*) : ;; *) uids="$uids $1" ;; esac; }
add_dest4() { case " $dest4 " in *" $1 "*) : ;; *) dest4="$dest4 $1" ;; esac; }
add_dest6() { case " $dest6 " in *" $1 "*) : ;; *) dest6="$dest6 $1" ;; esac; }

# One spec is a single uid or one lo-hi range. The exemption files are plain
# text on disk, so a damaged line must be dropped instead of reaching
# `--uid-owner`, where it would fail every rule build.
valid_uid_spec() {
    case ${1:-} in ''|*[!0-9-]*) return 1 ;; esac
    case $1 in
        *-*)
            vu_lo=${1%%-*}; vu_hi=${1#*-}
            case $vu_lo in ''|*[!0-9]*) return 1 ;; esac
            case $vu_hi in ''|*[!0-9]*) return 1 ;; esac
            [ "$vu_lo" -le "$vu_hi" ] || return 1 ;;
    esac
    return 0
}

# Dotted quad, exactly four groups, no leading zero, each 0-255.
valid_ipv4() {
    printf '%s\n' "${1:-}" | bb awk -F. '
        NF != 4 { exit 1 }
        {
            for (i = 1; i <= 4; i++) {
                if ($i !~ /^(0|[1-9][0-9]{0,2})$/) exit 1
                if ($i + 0 > 255) exit 1
            }
        }'
}

# Hex groups separated by colons, at most one "::", no empty group outside it.
valid_ipv6() {
    printf '%s\n' "${1:-}" | bb awk '
        {
            s = $0
            if (s == "" || s !~ /^[0-9A-Fa-f:]+$/) exit 1
            if (index(s, ":::") > 0) exit 1
            if (s ~ /^:/ && s !~ /^::/) exit 1
            if (s ~ /:$/ && s !~ /::$/) exit 1
            n = split(s, part, "::")
            if (n > 2) exit 1
            c = 0
            if (n >= 1 && part[1] != "") {
                m = split(part[1], g, ":")
                for (i = 1; i <= m; i++) {
                    if (g[i] !~ /^[0-9A-Fa-f]{1,4}$/) exit 1
                    c++
                }
            }
            if (n == 2 && part[2] != "") {
                m = split(part[2], g2, ":")
                for (i = 1; i <= m; i++) {
                    if (g2[i] !~ /^[0-9A-Fa-f]{1,4}$/) exit 1
                    c++
                }
            }
            if (n == 2) { if (c > 7) exit 1 } else { if (c != 8) exit 1 }
        }'
}


# A host address, optionally with a prefix length.
valid_dest() {
    vd_raw=${1:-}
    case $vd_raw in
        */*)
            vd_p=${vd_raw##*/}; vd_a=${vd_raw%/*}
            case $vd_p in ''|*[!0-9]*) return 1 ;; esac ;;
        *) vd_a=$vd_raw; vd_p= ;;
    esac
    if valid_ipv4 "$vd_a"; then
        [ -z "$vd_p" ] || [ "$vd_p" -le 32 ] || return 1
        return 0
    fi
    if valid_ipv6 "$vd_a"; then
        [ -z "$vd_p" ] || [ "$vd_p" -le 128 ] || return 1
        return 0
    fi
    return 1
}

add_uid_spec() { # SOURCE VALUE
    if valid_uid_spec "${2:-}"; then
        add_uid "$2"
    else
        fw_note "ignoring invalid uid from $1: ${2:-<empty>}"
        fw_record "uid-invalid $1"
    fi
}

# The baseline exemption list is EXEMPT_UIDS from config/android.conf; the
# `exempt UID` operator file is merged on top.
build_uids() {
    uids=
    for bu_tok in $UIDS_SPEC; do
        add_uid_spec 'android.conf EXEMPT_UIDS' "$bu_tok"
    done
    if regular "$UID_FILE"; then
        while IFS= read -r ru_line; do
            case $ru_line in ''|'#'*) continue ;; esac
            add_uid_spec "$UID_FILE" "$ru_line"
        done < "$UID_FILE"
    fi
}

# The baseline exempt destinations are EXEMPT_DESTS from config/android.conf;
# the `exempt-host IP` operator file is merged on top.
build_dests() {
    dest4=
    dest6=
    for bd_tok in $DESTS_SPEC; do
        if ! valid_dest "$bd_tok"; then
            fw_note "ignoring invalid EXEMPT_DESTS entry: $bd_tok"
            fw_record 'dest-invalid android.conf'
            continue
        fi
        case $bd_tok in
            *:*) add_dest6 "$bd_tok" ;;
            *) add_dest4 "$bd_tok" ;;
        esac
    done
    if regular "$DEST_FILE"; then
        while IFS= read -r bd_line; do
            case $bd_line in ''|'#'*) continue ;; esac
            if ! valid_dest "$bd_line"; then
                fw_note "ignoring invalid exempt destination: $bd_line"
                fw_record 'dest-invalid'
                continue
            fi
            case $bd_line in
                *:*) add_dest6 "$bd_line" ;;
                *) add_dest4 "$bd_line" ;;
            esac
        done < "$DEST_FILE"
    fi
}

# --- chain population (ordered to match the captured device ruleset) ---------

populate_out() {
    if [ "$FAM" = 4 ]; then po_dests=$dest4; else po_dests=$dest6; fi
    for pu_u in $uids; do
        mg_add "$OUT_CHAIN" -m owner --uid-owner "$pu_u" -j MARK --set-xmark "$CLEAR_MARK" || return 1
        mg_add "$OUT_CHAIN" -m owner --uid-owner "$pu_u" -j RETURN || return 1
    done
    for pu_d in $po_dests; do
        mg_add "$OUT_CHAIN" -d "$pu_d" -j MARK --set-xmark "$CLEAR_MARK" || return 1
        mg_add "$OUT_CHAIN" -d "$pu_d" -j RETURN || return 1
    done
    # Established direct connections must not be hijacked mid-stream.
    mg_add "$OUT_CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED \
        -m connmark ! --mark "$MARK" -j RETURN || return 1
    mg_add "$OUT_CHAIN" -m connmark --mark "$MARK" \
        -j CONNMARK --restore-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK" || return 1
    mg_add "$OUT_CHAIN" -m connmark --mark "$MARK" -j RETURN || return 1
    for pu_p in tcp udp; do
        mg_add "$OUT_CHAIN" -p "$pu_p" -j MARK --set-xmark "$SET_MARK" || return 1
        mg_add "$OUT_CHAIN" -p "$pu_p" \
            -j CONNMARK --save-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK" || return 1
        mg_add "$OUT_CHAIN" -p "$pu_p" -j RETURN || return 1
    done
}

populate_pre() {
    for pp_p in tcp udp; do
        mg_add "$PRE_CHAIN" -p "$pp_p" -m mark --mark "$SET_MARK" \
            -j TPROXY --on-port "$TPROXY_PORT" --on-ip "$LO_IP" \
            --tproxy-mark "$MARK" || return 1
    done
}

populate_nat() { # v4 only
    for pn_pair in \
        "$ALIAS_SOCKS:$TO_SOCKS" \
        "$ALIAS_HTTP:$TO_HTTP" \
        "$ALIAS_HEALTH:$TO_HEALTH"; do
        pn_d=${pn_pair%%:*}; pn_t=${pn_pair#*:}
        nat_add "$NAT_CHAIN" -d 127.0.0.1/32 -p tcp -m tcp --dport "$pn_d" \
            -j REDIRECT --to-ports "$pn_t" || return 1
    done
}

# --- routing and sysctl -----------------------------------------------------

ip_rule_present() {
    # toybox `ip rule show` prints a trailing space before the newline; anchor
    # on the table token with optional trailing blanks instead of end-of-line.
    "$IP" $1 rule show 2>/dev/null | bb grep -q "^$PRIORITY:.*fwmark $MARK .*lookup $TABLE *\$"
}
ip_rule_add() {
    ip_rule_present "$1" || "$IP" $1 rule add priority "$PRIORITY" fwmark "$MARK" lookup "$TABLE"
}
ip_route_present() {
    "$IP" $1 route show table "$TABLE" 2>/dev/null | bb grep -q 'local default dev lo'
}
ip_route_add() {
    if [ "$1" = -6 ]; then
        ip_route_present "$1" || "$IP" -6 route add local default dev lo table "$TABLE"
    else
        ip_route_present "$1" || "$IP" route add local default dev lo scope host table "$TABLE"
    fi
}

read_route_localnet() {
    rl_v=$("$SYSCTL" -n "$RL_KEY" 2>/dev/null) && { printf '%s\n' "$rl_v"; return 0; }
    rl_v=$(cat /proc/sys/net/ipv4/conf/lo/route_localnet 2>/dev/null) && { printf '%s\n' "$rl_v"; return 0; }
    return 1
}
# Records the first observed value in $1 (never overwrite an earlier record, it
# is the only copy of what remove has to restore).
record_sysctl_orig() { # FILE CURRENT-VALUE
    regular "$1" && return 0
    rs_tmp=$(bb mktemp "$STATE/.sysctl.XXXXXXXX") || return 1
    if ! printf '%s\n' "$2" > "$rs_tmp" || ! bb chmod 600 "$rs_tmp" ||
       ! bb mv -fT -- "$rs_tmp" "$1"; then
        bb rm -f -- "$rs_tmp"; return 1
    fi
}
write_sysctl() { # KEY VALUE
    "$SYSCTL" -w "$1=$2" >/dev/null 2>&1 && return 0
    wv_path=/proc/sys/$(printf '%s\n' "$1" | bb tr '.' '/')
    printf '%s\n' "$2" > "$wv_path" 2>/dev/null && return 0
    return 1
}

set_route_localnet() {
    rl_cur=$(read_route_localnet) || rl_cur=
    case $rl_cur in ''|*[!01]*) rl_cur= ;; esac
    [ "$rl_cur" = 1 ] && return 0
    record_sysctl_orig "$RL_FILE" "${rl_cur:-0}" || return 1
    write_sysctl "$RL_KEY" 1
}

# accept_local is required for the same reason as route_localnet: the captured
# stream is redirected to a loopback alias, and the reply has a local source
# address. It is recorded and restored exactly like route_localnet.
read_accept_local() {
    al_v=$("$SYSCTL" -n "$AL_KEY" 2>/dev/null) && { printf '%s\n' "$al_v"; return 0; }
    al_v=$(cat /proc/sys/net/ipv4/conf/lo/accept_local 2>/dev/null) && { printf '%s\n' "$al_v"; return 0; }
    return 1
}
set_accept_local() {
    al_cur=$(read_accept_local) || al_cur=
    case $al_cur in ''|*[!01]*) al_cur= ;; esac
    [ "$al_cur" = 1 ] && return 0
    record_sysctl_orig "$AL_FILE" "${al_cur:-0}" || return 1
    write_sysctl "$AL_KEY" 1
}

# --- apply ------------------------------------------------------------------

detach_family() {
    if [ "$HAVE_NAT" = 1 ]; then nat_detach "$NAT_OUT" -j "$NAT_CHAIN" || return 1; fi
    mg_detach "$MANGLE_OUT" -j "$OUT_CHAIN" || return 1
    mg_detach "$MANGLE_PRE" -i lo -m mark --mark "$MARK" -j "$PRE_CHAIN" || return 1
}

cleanup_family() {
    detach_family || true
    i_mangle -F "$OUT_CHAIN" 2>/dev/null || true
    i_mangle -F "$PRE_CHAIN" 2>/dev/null || true
    if [ "$HAVE_NAT" = 1 ]; then i_nat -F "$NAT_CHAIN" 2>/dev/null || true; fi
}

attach_family() {
    if [ "$HAVE_NAT" = 1 ]; then nat_attach "$NAT_OUT" -j "$NAT_CHAIN" || return 1; fi
    mg_attach "$MANGLE_OUT" -j "$OUT_CHAIN" || return 1
    mg_attach "$MANGLE_PRE" -i lo -m mark --mark "$MARK" -j "$PRE_CHAIN" || return 1
}

apply_family() { # 4|6
    set_family_tools "$1" || return 1
    NAT_OUT=OUTPUT; MANGLE_OUT=OUTPUT; MANGLE_PRE=PREROUTING
    # Detach jumps, then flush/rebuild the chains: idempotent and never leaves a
    # jump pointing at a half-built chain.
    detach_family || { cleanup_family; return 1; }
    ensure_chain "$OUT_CHAIN" || { cleanup_family; return 1; }
    ensure_chain "$PRE_CHAIN" || { cleanup_family; return 1; }
    if [ "$HAVE_NAT" = 1 ]; then
        ensure_chain_nat "$NAT_CHAIN" || { cleanup_family; return 1; }
        populate_nat || { cleanup_family; return 1; }
    fi
    populate_out || { cleanup_family; return 1; }
    populate_pre || { cleanup_family; return 1; }
    if ! ip_rule_add "$IPF" || ! ip_route_add "$IPF"; then
        cleanup_family; return 1
    fi
    if [ "$1" = 4 ]; then
        if ! set_route_localnet; then
            fw_note 'route_localnet could not be enabled; IPv4 plane detached'
            cleanup_family; return 1
        fi
        if ! set_accept_local; then
            fw_note 'accept_local could not be enabled; IPv4 plane detached'
            cleanup_family; return 1
        fi
    fi
    # Jumps go on last: a failure before here never captures traffic.
    attach_family || { cleanup_family; return 1; }
    return 0
}

write_v6_state() { # on|off|off:REASON
    wv_tmp=$(bb mktemp "$STATE/.v6.XXXXXXXX") || return 1
    if ! printf '%s\n' "$1" > "$wv_tmp" || ! bb chmod 600 "$wv_tmp" ||
       ! bb mv -fT -- "$wv_tmp" "$V6_FILE"; then
        bb rm -f -- "$wv_tmp"; return 1
    fi
}

# Evidence that this package built the plane. It is written only after a
# successful IPv4 build and removed only after a successful remove; without it
# remove treats every PH_BG_* name, the configured ip rule and table as foreign.
# The marker is also the guard's proof that the plane is ours *and* which state
# it was built as: the digest of the post-build capture, the digest of the
# managed chains recorded there, and the digest of the pre-install takeover
# baseline the build was authorised by. A build whose capture fails still gets
# a marker (so remove keeps working) but no digests, and the guard then refuses
# to repair instead of guessing.
file_sha256() { # PATH -> digest | empty
    fh_v=$(bb sha256sum -- "$1" 2>/dev/null) || return 0
    printf '%s\n' "${fh_v%% *}"
}

plane_reference() { # DEST
    pr_tool=$root/platform/android/firewall-baseline.sh
    pr_conf=$root/config/android.conf
    [ -f "$pr_tool" ] && [ ! -L "$pr_tool" ] || return 1
    [ -f "$pr_conf" ] && [ ! -L "$pr_conf" ] || return 1
    bb sh "$pr_tool" --config "$pr_conf" capture "$1" >/dev/null 2>&1 || return 1
    regular "$1" || return 1
    bb chmod 600 -- "$1" || return 1
    return 0
}

# Summary of the chains this package builds, as the capture saw them: evidence
# that the marker belongs to a finished build rather than to a run that stopped
# halfway. The digest is produced by the baseline tool's --managed-digest so the
# build and the hooks that recompute it share exactly one definition of "the
# managed chains"; a build that cannot read the capture records no digest, and
# the guard then refuses to repair.
managed_chains_digest() { # REFERENCE
    [ -f "$1" ] || return 0
    mcd_tool=$root/platform/android/firewall-baseline.sh
    [ -f "$mcd_tool" ] && [ ! -L "$mcd_tool" ] || return 0
    bb sh "$mcd_tool" --config "$root/config/android.conf" \
        --managed-digest "$1" 2>/dev/null || :
    return 0
}

write_plane_state() {
    wp_ref_sha=
    wp_chain_sha=
    wp_base_sha=
    if plane_reference "$PLANE_REF"; then
        wp_ref_sha=$(file_sha256 "$PLANE_REF")
        wp_chain_sha=$(managed_chains_digest "$PLANE_REF")
    else
        bb rm -f -- "$PLANE_REF" 2>/dev/null || :
        fw_note 'could not capture the built plane; the guard will not repair it'
        fw_record 'plane-reference-failed'
    fi
    if regular "$TAKEOVER_FILE"; then
        wp_base_sha=$(file_sha256 "$TAKEOVER_FILE")
    fi
    wp_tmp=$(bb mktemp "$STATE/.plane.XXXXXXXX") || return 1
    if ! printf 'schema=2\nplane=%s\nbuilt=%s\nbaseline_sha256=%s\nplane_sha256=%s\nchains_sha256=%s\n' \
            "$OUT_CHAIN" "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" \
            "$wp_base_sha" "$wp_ref_sha" "$wp_chain_sha" > "$wp_tmp" ||
       ! bb chmod 600 "$wp_tmp" || ! bb mv -fT -- "$wp_tmp" "$PLANE_FILE"; then
        bb rm -f -- "$wp_tmp"; return 1
    fi
}

# yes: the target resolved; no: the kernel/tool set plainly lacks it; unknown:
# the probe itself failed and proves nothing, so the state must not be recorded
# as off. Only an explicit "no" is durable.
v6_support_probe() {
    [ -x "$IP6T" ] || { printf 'no\n'; return 0; }
    vp_out=$("$IP6T" -w 2 -t mangle -j TPROXY --help 2>&1) && { printf 'yes\n'; return 0; }
    case $vp_out in
        *"No chain/target/match"*|*"unknown option"*|*"not supported"*|*"Protocol not supported"*|*"No such file"*|*"not found"*)
            printf 'no\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

do_apply() {
    private_dir "$STATE" || die 'invalid private package state'
    FW_RECORD=1
    build_uids
    build_dests
    if ! apply_family 4; then
        fw_note 'IPv4 data plane failed; sequence left detached (traffic direct)'
        return 1
    fi
    if apply_family 6; then
        write_v6_state on || fw_note 'could not record IPv6 state'
    else
        v6p=$(v6_support_probe) || v6p=unknown
        case $v6p in
            no)
                write_v6_state 'off:no-tproxy' || fw_note 'could not record IPv6 state'
                fw_note 'IPv6 capture unsupported on this kernel (recorded off); IPv4 remains active'
                fw_record 'ipv6-unsupported' ;;
            *)
                # Transient: leave the recorded state (or its absence) alone so
                # the next apply retries instead of being marked off forever.
                fw_note 'IPv6 data plane failed this run; not recorded off, retried by the next apply'
                fw_record 'ipv6-transient' ;;
        esac
    fi
    # Last: the marker carries the digest of the plane as it now is, so it has
    # to be taken after every family this run attached. A failed capture leaves
    # the marker without digests (the guard then refuses to repair) instead of
    # recording a plane nobody measured.
    write_plane_state || fw_note 'could not record the plane marker'
    return 0
}

# --- status -----------------------------------------------------------------
#
# `-C` per managed rule used to be the only way to ask "is this rule still
# there": ~88 execs per tick on a built plane, and every exec costs a loader
# run and a read of the tool's pages. One `-S -t TABLE` dump answers the same
# question for every rule of that table at once, so the tick now spawns the
# tools O(tables) instead of O(rules) and does the comparison in one awk
# process. The matcher below reproduces `-C`'s judgement for the rules this
# script builds: presence of the chain, and one rule whose tokens (after the
# canonicalisations iptables applies, e.g. a bare address becoming /32 and a
# full mark mask being dropped) are identical. A rule that is absent, moved to
# another chain, or changed in any field does not match, and the result stays
# fail-closed.

DRIFT=

# The comparison program: first section is the `-A`/`-N`/`-P` dump, then a line
# `@@RULES`, then one `drift|chain|arg...` line per expected rule. It prints the
# first expected rule that is not present in its chain and exits 1, or exits 0
# when all of them are. Chain presence comes from the dump's `-N`/`-P` lines, so
# a missing chain is a miss for every rule that lives in it.
FW_CHECK_AWK='
function hexnorm(t,   p, n, out) {
    if (t !~ /^0[xX]/) return t
    n = split(t, p, "/")
    out = tolower(p[1])
    if (n > 1 && tolower(p[2]) != "0xffffffff") out = out "/" tolower(p[2])
    return out
}
function hexstrip(g) {
    sub(/^0+/, "", g)
    if (g == "") g = "0"
    return tolower(g)
}
function pow2(k,   v) {
    v = 1
    while (k > 0) { v = v * 2; k-- }
    return v
}
function hexval(h,   i, c, v) {
    v = 0
    h = tolower(h)
    for (i = 1; i <= length(h); i++) {
        c = index("0123456789abcdef", substr(h, i, 1)) - 1
        v = v * 16 + c
    }
    return v
}
# `-C` compares masked addresses, not the host bits as written: 10.1.2.3/8 and
# 10.0.0.0/8 are the same rule. Canonicalise both sides to the same network
# address so a configured host-bit prefix still matches the kernel form.
function ip4canon(a, pfx,   o, i, v, block) {
    split(a, o, ".")
    v = o[1] * 16777216 + o[2] * 65536 + o[3] * 256 + o[4]
    pfx = pfx + 0
    if (pfx < 32) {
        block = pow2(32 - pfx)
        v = v - (v % block)
    }
    return int(v / 16777216) "." int((v % 16777216) / 65536) "." \
        int((v % 65536) / 256) "." (v % 256) "/" pfx
}
function ip6canon(s, pfx,   pos, left, right, lg, rg, i, g, n, full, rem, \
                  mask, best, blen, cur, clen, out, l, r) {
    pos = index(s, "::")
    if (pos > 0) {
        left = substr(s, 1, pos - 1)
        right = substr(s, pos + 2)
    } else {
        left = s
        right = ""
    }
    for (i = 1; i <= 8; i++) n[i] = 0
    lg = 0
    if (left != "") lg = split(left, L, ":")
    for (i = 1; i <= lg; i++) n[i] = hexval(L[i])
    rg = 0
    if (right != "") rg = split(right, R, ":")
    for (i = 1; i <= rg; i++) n[8 - rg + i] = hexval(R[i])
    pfx = pfx + 0
    full = int(pfx / 16)
    rem = pfx % 16
    if (rem == 0) {
        for (i = full + 1; i <= 8; i++) n[i] = 0
    } else {
        for (i = full + 2; i <= 8; i++) n[i] = 0
        mask = pow2(16 - rem)
        n[full + 1] = n[full + 1] - (n[full + 1] % mask)
    }
    best = 0; blen = 0; cur = 0; clen = 0
    for (i = 1; i <= 8; i++) {
        g[i] = sprintf("%x", n[i])
        if (n[i] == 0) {
            if (clen == 0) cur = i
            clen++
            if (clen > blen) { blen = clen; best = cur }
        } else {
            clen = 0
        }
    }
    if (blen < 2) {
        out = g[1]
        for (i = 2; i <= 8; i++) out = out ":" g[i]
        return out "/" pfx
    }
    l = ""
    for (i = 1; i < best; i++) l = l (i == 1 ? "" : ":") g[i]
    r = ""
    for (i = best + blen; i <= 8; i++) r = r (i == best + blen ? "" : ":") g[i]
    if (l == "" && r == "") out = "::"
    else if (l == "") out = "::" r
    else if (r == "") out = l "::"
    else out = l "::" r
    return out "/" pfx
}
function normaddr(a,   n, p, pfx) {
    n = split(a, p, "/")
    if (n > 1) pfx = p[2] + 0
    else if (index(p[1], ":") > 0) pfx = 128
    else pfx = 32
    if (index(p[1], ":") > 0) return ip6canon(p[1], pfx)
    return ip4canon(p[1], pfx)
}
function tokenize(s, out,   n, i, c, cur, q, esc, started) {
    n = 0; cur = ""; q = 0; esc = 0; started = 0
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (esc) { cur = cur c; esc = 0; started = 1 }
        else if (c == "\\") { esc = 1; started = 1 }
        else if (q) { if (c == "\"") q = 0; else { cur = cur c; started = 1 } }
        else if (c == "\"") { q = 1; started = 1 }
        else if (c == " " || c == "\t") {
            if (started) { out[++n] = cur; cur = ""; started = 0 }
        } else { cur = cur c; started = 1 }
    }
    if (started) out[++n] = cur
    return n
}
function normlist(T, n, O,   i) {
    for (i = 1; i <= n; i++) {
        if (i > 1 && (T[i-1] == "-d" || T[i-1] == "-s")) O[i] = normaddr(T[i])
        else O[i] = hexnorm(T[i])
    }
}
function same(A, an, B, bn,   i) {
    if (an != bn) return 0
    for (i = 1; i <= an; i++) if (A[i] != B[i]) return 0
    return 1
}
BEGIN { sec = 0; dn = 0; en = 0 }
{
    if ($0 == "@@RULES") { sec = 1; next }
    if (sec == 0) { dn++; dump[dn] = $0 }
    else if (length($0) > 0) { en++; expl[en] = $0 }
}
END {
    for (i = 1; i <= dn; i++) {
        line = dump[i]
        if (line ~ /^-[PN] /) {
            split(line, f, " ")
            present[f[2]] = 1
        }
    }
    for (e = 1; e <= en; e++) {
        n = split(expl[e], p, "|")
        drift = p[1]; chain = p[2]
        if (!present[chain]) { print drift; exit 1 }
        etc = 0
        for (j = 3; j <= n; j++) etok[++etc] = p[j]
        normlist(etok, etc, E)
        found = 0
        for (i = 1; i <= dn; i++) {
            line = dump[i]
            if (line !~ /^-A /) continue
            t = substr(line, 4)
            sp = index(t, " ")
            if (sp == 0) { c = t; rest = "" }
            else { c = substr(t, 1, sp - 1); rest = substr(t, sp + 1) }
            if (c != chain) continue
            tc = tokenize(rest, T)
            normlist(T, tc, D)
            if (same(E, etc, D, tc)) { found = 1; break }
        }
        if (!found) { print drift; exit 1 }
    }
    exit 0
}
'

# One dump per family/table for the lifetime of this process. A second caller
# (`v6_present` followed by `check_family 6`) reuses the bytes instead of
# spawning the tool again. TD_RC is 0 only for a successful read.
D4M_SEEN=0; D4N_SEEN=0; D6M_SEEN=0
table_dump() { # 4|6 TABLE
    TD_RC=1
    TD_DUMP=
    case $1-$2 in
        4-mangle)
            if [ "$D4M_SEEN" = 0 ]; then
                D4M_SEEN=1
                if D4M_DUMP=$("$IPT" -w 2 -t mangle -S 2>/dev/null); then
                    D4M_RC=0
                else
                    D4M_RC=1
                fi
            fi
            TD_DUMP=$D4M_DUMP; TD_RC=$D4M_RC ;;
        4-nat)
            if [ "$D4N_SEEN" = 0 ]; then
                D4N_SEEN=1
                if D4N_DUMP=$("$IPT" -w 2 -t nat -S 2>/dev/null); then
                    D4N_RC=0
                else
                    D4N_RC=1
                fi
            fi
            TD_DUMP=$D4N_DUMP; TD_RC=$D4N_RC ;;
        6-mangle)
            if [ "$D6M_SEEN" = 0 ]; then
                D6M_SEEN=1
                if D6M_DUMP=$("$IP6T" -w 2 -t mangle -S 2>/dev/null); then
                    D6M_RC=0
                else
                    D6M_RC=1
                fi
            fi
            TD_DUMP=$D6M_DUMP; TD_RC=$D6M_RC ;;
        *) return 1 ;;
    esac
    return 0
}

# Expectations are accumulated as `drift|chain|arg...` lines in the same order
# the old per-rule checks ran, so the reported drift item is unchanged.
cr_rule() { # DRIFT CHAIN ARG...
    cr_d=$1; cr_c=$2
    shift 2
    cr_l=$cr_d'|'$cr_c
    for cr_x in "$@"; do cr_l=$cr_l'|'$cr_x; done
    EXPECT=$EXPECT$cr_l'
'
}

# --- verdict cache ----------------------------------------------------------
# A table dump that hashes to what was judged within the last 30 s (with the
# same expectation signature) gets its verdict reused, so an unchanged tick
# does not repeat the in-process comparison. The dump itself is always re-read:
# a changed table is detected immediately, and a failed dump or cache write
# falls back to the live comparison. The cache lives under state/ (private,
# 0600) and is written atomically; status still changes no kernel state.
#
# Each record also carries the judge version and a digest over every field, so
# a truncated, edited or older-version file is a miss (recompute), never a
# verdict. Bump FW_CHECK_VERSION whenever the comparison logic changes: old
# records then stop matching and are rebuilt on the next tick.
FW_CHECK_VERSION=2
FW_CACHE_TTL=30
CACHE_SIG=

expect_signature() {
    [ -n "$CACHE_SIG" ] && return 0
    CACHE_SIG=$(printf '%s\n' "$MARK" "$CLEAR_MARK" "$SET_MARK" "$CONNMASK" \
        "$TPROXY_PORT" "$LO4" "$LO6" "$ALIAS_SOCKS" "$ALIAS_HTTP" \
        "$ALIAS_HEALTH" "$TO_SOCKS" "$TO_HTTP" "$TO_HEALTH" \
        "$uids" "$dest4" "$dest6" | bb sha256sum 2>/dev/null) || CACHE_SIG=
    CACHE_SIG=${CACHE_SIG%% *}
    [ -n "$CACHE_SIG" ]
}

cache_file() { printf '%s/firewall-check-%s-%s.cache\n' "$STATE" "$1" "$2"; }

cache_lookup() { # FAM TABLE SIG SHA
    cache_hit=0
    [ -n "$STATE" ] && [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 1
    cl_f=$(cache_file "$1" "$2")
    [ -f "$cl_f" ] && [ ! -L "$cl_f" ] || return 1
    cl_want_sig=$3
    cl_want_sha=$4
    cl_line1= cl_line2=
    # Exactly two lines: the record and its integrity digest. No trailing
    # newline, a third line or a missing digest is a malformed record.
    { IFS= read -r cl_line1 <&3 &&
      IFS= read -r cl_line2 <&3 &&
      ! IFS= read -r cl_junk <&3; } 3<"$cl_f" 2>/dev/null || return 1
    # sig sha run ts verdict version, exactly six fields.
    cl_noglob=0
    case $- in *f*) cl_noglob=1 ;; esac
    set -f
    set -- $cl_line1
    [ "$cl_noglob" = 1 ] || set +f
    [ $# -eq 6 ] || return 1
    cl_sig=$1; cl_sha=$2; cl_run=$3; cl_ts=$4; cl_verdict=$5; cl_ver=$6
    [ "$cl_ver" = "$FW_CHECK_VERSION" ] || return 1
    [ "$cl_sig" = "$cl_want_sig" ] && [ "$cl_sha" = "$cl_want_sha" ] || return 1
    [ -n "$cl_verdict" ] || return 1
    case $cl_run$cl_ts in ''|*[!0-9]*) return 1 ;; esac
    case $cl_line2 in
        'sum '*) cl_sum=${cl_line2#sum } ;;
        *) return 1 ;;
    esac
    [ ${#cl_sum} -eq 64 ] || return 1
    case $cl_sum in *[!0-9a-f]*) return 1 ;; esac
    cl_actual=$(printf '%s' \
        "v$cl_ver|$cl_sig|$cl_sha|$cl_run|$cl_ts|$cl_verdict" |
        bb sha256sum 2>/dev/null) || return 1
    cl_actual=${cl_actual%% *}
    [ "$cl_actual" = "$cl_sum" ] || return 1
    cl_now=$(bb date +%s 2>/dev/null) || return 1
    case $cl_now in ''|*[!0-9]*) return 1 ;; esac
    [ "$cl_ts" -le "$cl_now" ] || return 1
    [ $((cl_now - cl_ts)) -le "$FW_CACHE_TTL" ] || return 1
    cache_hit=1
    CACHE_RUN=$cl_run
    CACHE_VERDICT=$cl_verdict
    return 0
}

cache_next_run() { # FAM TABLE
    cn_run=1
    cn_f=$(cache_file "$1" "$2")
    if [ -f "$cn_f" ] && [ ! -L "$cn_f" ]; then
        cn_prev=
        { IFS=' ' read -r _ _ cn_prev _ _ _ < "$cn_f"; } 2>/dev/null || cn_prev=
        case $cn_prev in ''|*[!0-9]*) cn_prev=0 ;; esac
        cn_run=$((cn_prev + 1))
    fi
    printf '%s\n' "$cn_run"
}

cache_store() { # FAM TABLE SIG SHA RUN VERDICT
    cs_out=$(cache_file "$1" "$2")
    cs_ts=$(bb date +%s 2>/dev/null) || return 0
    cs_sum=$(printf '%s' \
        "v$FW_CHECK_VERSION|$3|$4|$5|$cs_ts|$6" |
        bb sha256sum 2>/dev/null) || return 0
    cs_sum=${cs_sum%% *}
    [ -n "$cs_sum" ] || return 0
    cs_tmp=$(bb mktemp "$STATE/.fwcache.XXXXXXXX" 2>/dev/null) || return 0
    if ! printf '%s %s %s %s %s %s\n' "$3" "$4" "$5" "$cs_ts" "$6" "$FW_CHECK_VERSION" > "$cs_tmp" ||
        ! printf 'sum %s\n' "$cs_sum" >> "$cs_tmp" ||
        ! bb chmod 600 -- "$cs_tmp" 2>/dev/null ||
        ! bb mv -fT -- "$cs_tmp" "$cs_out"; then
        bb rm -f -- "$cs_tmp" 2>/dev/null || :
    fi
    return 0
}

# Judge one table's dump against EXPECT. 0 healthy, 1 drift (DRIFT set), and a
# comparison error is fail-closed drift as well (never "no drift").
check_table() { # FAM TABLE DUMP
    ct_f=$1; ct_t=$2; ct_dump=$3
    ct_sha=
    if expect_signature; then
        ct_sha=$(printf '%s\n' "$ct_dump" | bb sha256sum 2>/dev/null) || ct_sha=
        ct_sha=${ct_sha%% *}
    fi
    if [ -n "$ct_sha" ] && cache_lookup "$ct_f" "$ct_t" "$CACHE_SIG" "$ct_sha"; then
        case $CACHE_VERDICT in
            ok) return 0 ;;
            '') return 0 ;;
            *) DRIFT=$CACHE_VERDICT; return 1 ;;
        esac
    fi
    ct_rc=0
    ct_out=$(printf '%s\n@@RULES\n%s' "$ct_dump" "$EXPECT" | bb awk "$FW_CHECK_AWK") ||
        ct_rc=$?
    ct_run=$(cache_next_run "$ct_f" "$ct_t")
    if [ "$ct_rc" = 0 ]; then
        [ -n "$ct_sha" ] && cache_store "$ct_f" "$ct_t" "$CACHE_SIG" "$ct_sha" "$ct_run" ok
        return 0
    fi
    if [ "$ct_rc" = 1 ] && [ -n "$ct_out" ]; then
        DRIFT=$ct_out
        [ -n "$ct_sha" ] && cache_store "$ct_f" "$ct_t" "$CACHE_SIG" "$ct_sha" "$ct_run" "$DRIFT"
        return 1
    fi
    DRIFT=check-$ct_f-$ct_t
    return 1
}

check_family() { # 4|6
    set_family_tools "$1" || { DRIFT=family-$1; return 1; }
    if [ "$HAVE_NAT" = 1 ]; then
        table_dump 4 nat || { DRIFT=nat-dump; return 1; }
        [ "$TD_RC" = 0 ] || { DRIFT=nat-dump; return 1; }
        EXPECT=
        cr_rule nat-jump OUTPUT -j "$NAT_CHAIN"
        for cf_pair in "$ALIAS_SOCKS:$TO_SOCKS" "$ALIAS_HTTP:$TO_HTTP" "$ALIAS_HEALTH:$TO_HEALTH"; do
            cf_d=${cf_pair%%:*}; cf_t=${cf_pair#*:}
            cr_rule "nat-redirect-$cf_d" "$NAT_CHAIN" -d 127.0.0.1/32 -p tcp -m tcp \
                --dport "$cf_d" -j REDIRECT --to-ports "$cf_t"
        done
        check_table 4 nat "$TD_DUMP" || return 1
    fi
    table_dump "$1" mangle || { DRIFT=mangle-dump-$1; return 1; }
    [ "$TD_RC" = 0 ] || { DRIFT=mangle-dump-$1; return 1; }
    EXPECT=
    cr_rule out-jump OUTPUT -j "$OUT_CHAIN"
    cr_rule pre-jump PREROUTING -i lo -m mark --mark "$MARK" -j "$PRE_CHAIN"
    for cf_u in $uids; do
        cr_rule "out-uid-$cf_u-mark" "$OUT_CHAIN" -m owner --uid-owner "$cf_u" \
            -j MARK --set-xmark "$CLEAR_MARK"
        cr_rule "out-uid-$cf_u" "$OUT_CHAIN" -m owner --uid-owner "$cf_u" -j RETURN
    done
    if [ "$FAM" = 4 ]; then cf_dests=$dest4; else cf_dests=$dest6; fi
    for cf_x in $cf_dests; do
        cr_rule "out-dest-$cf_x-mark" "$OUT_CHAIN" -d "$cf_x" \
            -j MARK --set-xmark "$CLEAR_MARK"
        cr_rule "out-dest-$cf_x" "$OUT_CHAIN" -d "$cf_x" -j RETURN
    done
    cr_rule out-established "$OUT_CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED \
        -m connmark ! --mark "$MARK" -j RETURN
    cr_rule out-restore "$OUT_CHAIN" -m connmark --mark "$MARK" \
        -j CONNMARK --restore-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK"
    cr_rule out-mark-return "$OUT_CHAIN" -m connmark --mark "$MARK" -j RETURN
    for cf_p in tcp udp; do
        cr_rule "out-$cf_p-mark" "$OUT_CHAIN" -p "$cf_p" -j MARK --set-xmark "$SET_MARK"
        cr_rule "out-$cf_p-save" "$OUT_CHAIN" -p "$cf_p" \
            -j CONNMARK --save-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK"
        cr_rule "out-$cf_p-return" "$OUT_CHAIN" -p "$cf_p" -j RETURN
        cr_rule "pre-$cf_p" "$PRE_CHAIN" -p "$cf_p" -m mark --mark "$SET_MARK" \
            -j TPROXY --on-port "$TPROXY_PORT" --on-ip "$LO_IP" \
            --tproxy-mark "$MARK"
    done
    check_table "$1" mangle "$TD_DUMP" || return 1
    ip_rule_present "$IPF" || { DRIFT="iprule-$1"; return 1; }
    ip_route_present "$IPF" || { DRIFT="route-$1"; return 1; }
    if [ "$1" = 4 ]; then
        cf_rl=$(read_route_localnet) || cf_rl=
        [ "$cf_rl" = 1 ] || { DRIFT=route-localnet; return 1; }
        cf_al=$(read_accept_local) || cf_al=
        [ "$cf_al" = 1 ] || { DRIFT=accept-local; return 1; }
    fi
    return 0
}

v6_state() { if regular "$V6_FILE"; then bb cat -- "$V6_FILE" 2>/dev/null; fi; }

# Recorded IPv6 intent: on, off, missing or corrupt. Missing and corrupt are
# deliberately distinct: a missing record can still be resolved by an explicit
# "the chain is not there" read, while corrupt content proves nothing.
v6_record_state() {
    if regular "$V6_FILE"; then
        vr_v=$(bb cat -- "$V6_FILE" 2>/dev/null) || { printf 'corrupt\n'; return 0; }
        case $vr_v in
            on) printf 'on\n' ;;
            off|off:*) printf 'off\n' ;;
            *) printf 'corrupt\n' ;;
        esac
        return 0
    fi
    if [ -e "$V6_FILE" ] || [ -L "$V6_FILE" ]; then
        printf 'corrupt\n'
    else
        printf 'missing\n'
    fi
}

# Probe the owned v6 chain: 0 present, 1 explicitly absent (the table was read
# and has no such chain), 2 the question could not be answered (dump failed,
# timed out, was empty or was not a -S dump at all). 2 is fail-closed: "we
# could not look" must never be read as "nothing to check".
v6_chain_state() {
    table_dump 6 mangle || return 2
    [ "$TD_RC" = 0 ] || return 2
    [ -n "$TD_DUMP" ] || return 2
    if ! printf '%s\n' "$TD_DUMP" | bb awk '
        /^[[:space:]]*$/ { next }
        /^-[APN] [^[:space:]]/ { next }
        { exit 1 }
    ' 2>/dev/null; then
        return 2
    fi
    case '
'"$TD_DUMP"'
' in
        *'
-N '"$OUT_CHAIN"'
'*) return 0 ;;
    esac
    return 1
}

v6_present() {
    v6_chain_state || return 1
}

# One verdict for both status and ensure; keeps the first drift name in $DRIFT.
plane_healthy() {
    check_family 4 || return 1
    v6_rec=$(v6_record_state)
    case $v6_rec in
        on)
            check_family 6 || return 1
            return 0 ;;
        off)
            return 0 ;;
        missing)
            # Without a record, only a read that positively shows no v6 chain
            # can be skipped. A chain we cannot account for, or a probe that
            # failed, is unknown and must be repaired (which records the state).
            v6_cs=0
            v6_chain_state || v6_cs=$?
            case $v6_cs in
                1) return 0 ;;
                *) DRIFT=v6-unknown; return 1 ;;
            esac ;;
        *)
            DRIFT=v6-unknown
            return 1 ;;
    esac
}

# Full status. Keeps the first drift name in $DRIFT and prints one line. An off
# state is not drift, but the operator still needs to know why v6 is absent.
do_status() {
    FW_RECORD=0
    build_uids
    build_dests
    if ! plane_healthy; then printf 'FW drift:%s\n' "$DRIFT"; return 1; fi
    vs=$(v6_state 2>/dev/null) || vs=
    case $vs in
        off) printf 'FW ok (IPv6 capture off: recorded)\n' ;;
        off:*) printf 'FW ok (IPv6 capture off: %s)\n' "${vs#off:}" ;;
        *) printf 'FW ok\n' ;;
    esac
    return 0
}

# --- ensure -----------------------------------------------------------------

do_ensure() {
    FW_RECORD=0
    build_uids
    build_dests
    if plane_healthy; then return 0; fi
    fw_note "data plane drift ($DRIFT); rebuilding"
    do_apply
}

# --- remove -----------------------------------------------------------------

remove_family() {
    set_family_tools "$1" || return 1
    NAT_OUT=OUTPUT; MANGLE_OUT=OUTPUT; MANGLE_PRE=PREROUTING
    rf_rc=0
    detach_family || rf_rc=1
    if [ "$HAVE_NAT" = 1 ]; then
        i_nat -F "$NAT_CHAIN" 2>/dev/null || true
        i_nat -X "$NAT_CHAIN" 2>/dev/null || true
        if i_nat -S "$NAT_CHAIN" >/dev/null 2>&1; then rf_rc=1; fi
    fi
    i_mangle -F "$OUT_CHAIN" 2>/dev/null || true
    i_mangle -X "$OUT_CHAIN" 2>/dev/null || true
    if i_mangle -S "$OUT_CHAIN" >/dev/null 2>&1; then rf_rc=1; fi
    i_mangle -F "$PRE_CHAIN" 2>/dev/null || true
    i_mangle -X "$PRE_CHAIN" 2>/dev/null || true
    if i_mangle -S "$PRE_CHAIN" >/dev/null 2>&1; then rf_rc=1; fi
    return $rf_rc
}

del_rules_routes() { # ip family flag
    dr_n=0
    while ip_rule_present "$1" && [ "$dr_n" -lt 8 ]; do
        "$IP" $1 rule del priority "$PRIORITY" fwmark "$MARK" lookup "$TABLE" 2>/dev/null || break
        dr_n=$((dr_n + 1))
    done
    dr_n=0
    while ip_route_present "$1" && [ "$dr_n" -lt 8 ]; do
        "$IP" $1 route del local default dev lo table "$TABLE" 2>/dev/null || break
        dr_n=$((dr_n + 1))
    done
    if ip_rule_present "$1" || ip_route_present "$1"; then return 1; fi
    return 0
}

restore_route_localnet() {
    regular "$RL_FILE" || return 0
    rr_v=$(bb cat -- "$RL_FILE" 2>/dev/null) || return 1
    case $rr_v in
        0|1)
            if ! write_sysctl "$RL_KEY" "$rr_v"; then
                fw_note 'could not restore the recorded route_localnet value'
                return 1
            fi ;;
        *) fw_note 'ignoring invalid recorded route_localnet value' ;;
    esac
    bb rm -f -- "$RL_FILE"
}

restore_accept_local() {
    regular "$AL_FILE" || return 0
    ra_v=$(bb cat -- "$AL_FILE" 2>/dev/null) || return 1
    case $ra_v in
        0|1)
            if ! write_sysctl "$AL_KEY" "$ra_v"; then
                fw_note 'could not restore the recorded accept_local value'
                return 1
            fi ;;
        *) fw_note 'ignoring invalid recorded accept_local value' ;;
    esac
    bb rm -f -- "$AL_FILE"
}

# Removes only what this package can prove it built. The shared PH_BG_* names,
# the configured ip rule and table are indistinguishable from another tool's plane once
# our marker is gone, so without state/firewall-plane the safe answer is to
# change nothing. Returns the real rc; a partial failure keeps the marker so a
# later run (or uninstall) can retry the same evidence.
do_remove() {
    if ! regular "$PLANE_FILE"; then
        fw_note 'no package plane recorded'
        return 0
    fi
    FW_RECORD=1
    rc=0
    remove_family 4 || rc=1
    vs=$(v6_state 2>/dev/null) || vs=
    case $vs in
        off|off:*) : ;;
        on) remove_family 6 || rc=1 ;;
        *)
            FWTOOL=$IP6T
            if v6_present; then remove_family 6 || rc=1; fi ;;
    esac
    del_rules_routes '' || rc=1
    case $vs in
        off|off:*) : ;;
        *) del_rules_routes -6 || rc=1 ;;
    esac
    restore_route_localnet || rc=1
    restore_accept_local || rc=1
    if [ "$rc" = 0 ]; then
        bb rm -f -- "$V6_FILE"
        bb rm -f -- "$PLANE_REF"
        bb rm -f -- "$PLANE_FILE" || rc=1
    fi
    if [ "$rc" = 0 ]; then
        fw_note 'package data plane removed; other rules untouched'
    else
        fw_note 'package data plane removal incomplete; plane marker kept for retry'
    fi
    return $rc
}

# --- exempt -----------------------------------------------------------------

append_unique() { # FILE VALUE
    au_f=$1; au_v=$2
    if regular "$au_f"; then
        bb grep -qxF -- "$au_v" "$au_f" && return 0
    fi
    printf '%s\n' "$au_v" >> "$au_f" || return 1
    bb chmod 600 "$au_f" 2>/dev/null || true
    bb chown 0:0 "$au_f" 2>/dev/null || true
}

cmd_exempt_uid() {
    eu_v=${1:-}
    case $eu_v in
        ''|-|*[!0-9-]*) die 'exempt: invalid uid' ;;
        -*) die 'exempt: invalid uid range' ;;
        *-) die 'exempt: invalid uid range' ;;
        *-*-*) die 'exempt: invalid uid range' ;;
    esac
    private_dir "$STATE" || die 'invalid private package state'
    append_unique "$UID_FILE" "$eu_v" || die 'exempt: cannot record uid'
    fw_note "exempt uid $eu_v recorded; applied by the next ensure/apply"
}

cmd_exempt_host() {
    eh_v=${1:-}
    case $eh_v in
        ''|*[!0-9A-Fa-f:./]*) die 'exempt-host: invalid address' ;;
    esac
    case $eh_v in
        *.*|*:*) : ;;
        *) die 'exempt-host: invalid address' ;;
    esac
    # Normalise a bare address to a full-length prefix.
    case $eh_v in
        */*) : ;;
        *:*) eh_v=$eh_v/128 ;;
        *) eh_v=$eh_v/32 ;;
    esac
    private_dir "$STATE" || die 'invalid private package state'
    append_unique "$DEST_FILE" "$eh_v" || die 'exempt-host: cannot record address'
    fw_note "exempt host $eh_v recorded; applied by the next ensure/apply"
}

# --- dispatch ---------------------------------------------------------------

# apply/remove mutates the shared kernel state, so they take the package
# firewall lock themselves; ensure/status only read and never hold it. A busy
# lock returns 75 and the caller retries on its next tick.
take_lock() {
    private_dir "$STATE" || die 'invalid private package state'
    [ ! -L "$FW_LOCK" ] || return 1
    lock_acquire "$FW_LOCK" "$STATE" || return 1
    trap 'lock_release "$FW_LOCK"' 0
    trap 'exit 1' HUP INT TERM
    return 0
}

case ${1:-} in
    apply)
        take_lock || exit 75
        do_apply || exit 1 ;;
    ensure) do_ensure || exit 1 ;;
    status)
        if do_status; then exit 0; else exit 1; fi ;;
    remove)
        take_lock || exit 75
        rc=0; do_remove || rc=$?
        exit "$rc" ;;
    exempt) [ "$#" -eq 2 ] || usage; cmd_exempt_uid "$2" ;;
    exempt-host) [ "$#" -eq 2 ] || usage; cmd_exempt_host "$2" ;;
    *) usage ;;
esac
