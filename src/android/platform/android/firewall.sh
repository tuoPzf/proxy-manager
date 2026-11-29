#!/system/bin/sh
# Android transparent data plane owned by this package.
#
# This script builds the capture plane itself so a freshly installed device does
# not depend on a legacy module for it. It manages only:
#   * nat PH_BG_NAT (loopback alias redirects) plus its OUTPUT jump, v4 only
#   * mangle PH_BG_OUT / PH_BG_PRE plus their OUTPUT / PREROUTING jumps (v4, v6)
#   * the configured ip rule (fwmark -> table) and the table's
#     `local default dev lo` route, per family
#   * the v4 lo route_localnet and accept_local sysctls, recorded before the
#     first change and restored by remove
# It never flushes or edits any other chain and never touches another table.
# A PH_BG_* chain that already exists (for example a legacy plane) is the same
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
write_plane_state() {
    wp_tmp=$(bb mktemp "$STATE/.plane.XXXXXXXX") || return 1
    if ! printf 'schema=1\nplane=%s\nbuilt=%s\n' "$OUT_CHAIN" \
            "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$wp_tmp" ||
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
    write_plane_state || fw_note 'could not record the plane marker'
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
    return 0
}

# --- status -----------------------------------------------------------------

DRIFT=
# One check per managed rule; the first miss names the drift.
ck_mg() { ck_d=$1; shift; i_mangle -C "$@" >/dev/null 2>&1 || { DRIFT=$ck_d; return 1; }; }
ck_nat() { ck_d=$1; shift; i_nat -C "$@" >/dev/null 2>&1 || { DRIFT=$ck_d; return 1; }; }

check_family() { # 4|6
    set_family_tools "$1" || { DRIFT=family-$1; return 1; }
    if [ "$HAVE_NAT" = 1 ]; then
        ck_nat nat-jump OUTPUT -j "$NAT_CHAIN" || return 1
        for cf_pair in "$ALIAS_SOCKS:$TO_SOCKS" "$ALIAS_HTTP:$TO_HTTP" "$ALIAS_HEALTH:$TO_HEALTH"; do
            cf_d=${cf_pair%%:*}; cf_t=${cf_pair#*:}
            ck_nat "nat-redirect-$cf_d" "$NAT_CHAIN" -d 127.0.0.1/32 -p tcp -m tcp \
                --dport "$cf_d" -j REDIRECT --to-ports "$cf_t" || return 1
        done
    fi
    ck_mg out-jump OUTPUT -j "$OUT_CHAIN" || return 1
    ck_mg pre-jump PREROUTING -i lo -m mark --mark "$MARK" -j "$PRE_CHAIN" || return 1
    for cf_u in $uids; do
        ck_mg "out-uid-$cf_u-mark" "$OUT_CHAIN" -m owner --uid-owner "$cf_u" \
            -j MARK --set-xmark "$CLEAR_MARK" || return 1
        ck_mg "out-uid-$cf_u" "$OUT_CHAIN" -m owner --uid-owner "$cf_u" -j RETURN || return 1
    done
    if [ "$FAM" = 4 ]; then cf_dests=$dest4; else cf_dests=$dest6; fi
    for cf_x in $cf_dests; do
        ck_mg "out-dest-$cf_x-mark" "$OUT_CHAIN" -d "$cf_x" \
            -j MARK --set-xmark "$CLEAR_MARK" || return 1
        ck_mg "out-dest-$cf_x" "$OUT_CHAIN" -d "$cf_x" -j RETURN || return 1
    done
    ck_mg out-established "$OUT_CHAIN" -m conntrack --ctstate RELATED,ESTABLISHED \
        -m connmark ! --mark "$MARK" -j RETURN || return 1
    ck_mg out-restore "$OUT_CHAIN" -m connmark --mark "$MARK" \
        -j CONNMARK --restore-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK" || return 1
    ck_mg out-mark-return "$OUT_CHAIN" -m connmark --mark "$MARK" -j RETURN || return 1
    for cf_p in tcp udp; do
        ck_mg "out-$cf_p-mark" "$OUT_CHAIN" -p "$cf_p" -j MARK --set-xmark "$SET_MARK" || return 1
        ck_mg "out-$cf_p-save" "$OUT_CHAIN" -p "$cf_p" \
            -j CONNMARK --save-mark --nfmask "$CONNMASK" --ctmask "$CONNMASK" || return 1
        ck_mg "out-$cf_p-return" "$OUT_CHAIN" -p "$cf_p" -j RETURN || return 1
        ck_mg "pre-$cf_p" "$PRE_CHAIN" -p "$cf_p" -m mark --mark "$SET_MARK" \
            -j TPROXY --on-port "$TPROXY_PORT" --on-ip "$LO_IP" \
            --tproxy-mark "$MARK" || return 1
    done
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
v6_present() { i_mangle -S "$OUT_CHAIN" >/dev/null 2>&1; }

# One verdict for both status and ensure; keeps the first drift name in $DRIFT.
plane_healthy() {
    check_family 4 || return 1
    vs=$(v6_state 2>/dev/null) || vs=
    case $vs in
        on) check_family 6 || return 1 ;;
        off|off:*) : ;;
        *)
            # Unknown recorded state: only enforce v6 when a chain already exists.
            FWTOOL=$IP6T
            if v6_present; then check_family 6 || return 1; fi ;;
    esac
    return 0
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
# the configured ip rule and table are indistinguishable from a legacy plane once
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
