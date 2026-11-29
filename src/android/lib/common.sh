#!/system/bin/sh
# Shared helpers for the Android package entry points (bin/*.sh and
# platform/android/*.sh). Sourced only, never executed. It contains functions
# only: every path, port and limit comes from lib/paths.sh.

umask 077

bb() { "$BUSYBOX_BIN" "$@"; }
die() { printf 'proxy-package: %s\n' "$*" >&2; exit "${DIE_STATUS:-1}"; }
note() { printf 'proxy-package: %s\n' "$*" >&2; }
log() { printf '%s proxy-package: %s\n' "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

abs_dir() { # DIR -> absolute physical path
    (CDPATH= cd -P -- "$1" 2>/dev/null && pwd)
}

require_root() {
    [ "$(id -u)" = 0 ] || die 'this entry point requires root'
}

have_bin() { # PATH
    [ -n "$1" ] && [ -f "$1" ] && [ ! -L "$1" ] && [ -x "$1" ]
}

file_mode() { bb stat -c '%a' -- "$1" 2>/dev/null; }
file_uid() { bb stat -c '%u' -- "$1" 2>/dev/null; }
file_mode_uid() { bb stat -c '%a:%u' -- "$1" 2>/dev/null; }
sha256_of() { # PATH -> digest only
    s256=$(bb sha256sum < "$1" 2>/dev/null) || return 1
    printf '%s\n' "${s256%% *}"
}

regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
private_dir() { [ -d "$1" ] && [ ! -L "$1" ] && [ "$(file_mode_uid "$1")" = '700:0' ]; }

valid_device() { # ID
    case $1 in
        ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 64 ]
}

valid_uint() { # VALUE MIN MAX
    case $1 in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 10 ] || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

valid_port() { # VALUE
    valid_uint "$1" 1 65535
}

valid_abs() { case $1 in /*) return 0 ;; *) return 1 ;; esac; }

# Copies SRC to DST at MODE, root owned, and never replaces different content.
publish_file() { # SRC DST MODE
    pf_src=$1
    pf_dst=$2
    pf_mode=$3
    pf_dir=${pf_dst%/*}
    [ -d "$pf_dir" ] && [ ! -L "$pf_dir" ] || die "missing directory: $pf_dir"
    if [ -e "$pf_dst" ] || [ -L "$pf_dst" ]; then
        regular "$pf_dst" || die "refusing to replace non-regular path: $pf_dst"
        bb cmp -s -- "$pf_src" "$pf_dst" ||
            die "refusing to replace different content: $pf_dst (use upgrade.sh)"
        [ "$(file_mode "$pf_dst")" = "$pf_mode" ] || bb chmod "$pf_mode" -- "$pf_dst" ||
            die "cannot set mode on $pf_dst"
        return 0
    fi
    pf_tmp=$(bb mktemp "$pf_dir/.publish.XXXXXXXX") || die "cannot stage $pf_dst"
    if ! bb cp -- "$pf_src" "$pf_tmp" || ! bb chmod "$pf_mode" "$pf_tmp" ||
        ! bb chown 0:0 "$pf_tmp" || ! bb mv -fT -- "$pf_tmp" "$pf_dst"; then
        bb rm -f -- "$pf_tmp"
        die "cannot publish $pf_dst"
    fi
    [ "$(sha256_of "$pf_dst")" = "$(sha256_of "$pf_src")" ] ||
        die "published file does not match its source: $pf_dst"
}

# Manifest entries are "sha256 mode relative-path", one per line.
manifest_verify() { # ROOT MANIFEST
    mvf_root=$1
    mvf_man=$2
    regular "$mvf_man" || die "missing manifest: $mvf_man"
    mvf_count=0
    while IFS= read -r mvf_line || [ -n "$mvf_line" ]; do
        case $mvf_line in ''|'#'*) continue ;; esac
        mvf_sum=${mvf_line%% *}
        mvf_rest=${mvf_line#* }
        mvf_mode=${mvf_rest%% *}
        mvf_rel=${mvf_rest#* }
        case $mvf_sum in [0-9a-f]*) ;; *) die "malformed manifest digest: $mvf_line" ;; esac
        [ "${#mvf_sum}" -eq 64 ] || die "malformed manifest digest: $mvf_rel"
        case $mvf_mode in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
            *) die "malformed manifest mode: $mvf_rel" ;;
        esac
        case $mvf_rel in
            ''|/*|*' '*) die "malformed manifest path: $mvf_rel" ;;
            *..*) die "malformed manifest path: $mvf_rel" ;;
        esac
        regular "$mvf_root/$mvf_rel" || die "manifest entry missing or not regular: $mvf_rel"
        [ "$(sha256_of "$mvf_root/$mvf_rel")" = "$mvf_sum" ] || die "checksum mismatch: $mvf_rel"
        [ "$(file_mode "$mvf_root/$mvf_rel")" = "$mvf_mode" ] ||
            die "mode mismatch: $mvf_rel (expected $mvf_mode)"
        mvf_count=$((mvf_count + 1))
    done < "$mvf_man"
    [ "$mvf_count" -gt 0 ] || die "empty manifest: $mvf_man"
}

manifest_extra_check() { # ROOT MANIFEST
    mec_root=$1
    mec_man=$2
    mec_list=$(bb mktemp) || die 'cannot stage manifest list'
    bb awk '{ if ($1 !~ /^#/) { sub(/^[^ ]+ [^ ]+ /, ""); print } }' "$mec_man" > "$mec_list" ||
        { bb rm -f -- "$mec_list"; die 'cannot read manifest'; }
    mec_bad=0
    for mec_dir in bin lib core schema platform docs config; do
        [ -d "$mec_root/$mec_dir" ] || continue
        while IFS= read -r mec_file; do
            mec_rel=${mec_file#"$mec_root"/}
            case $mec_rel in
                config/android.conf) continue ;;
            esac
            bb grep -Fqx -- "$mec_rel" "$mec_list" || {
                printf 'proxy-package: file not in manifest: %s\n' "$mec_rel" >&2
                mec_bad=1
            }
        done <<EOF
$(bb find "$mec_root/$mec_dir" \( -type f -o -type l \) -print 2>/dev/null)
EOF
    done
    bb rm -f -- "$mec_list"
    [ "$mec_bad" = 0 ] || die 'payload contains files the manifest does not list'
}

manifest_write_entry() { # OUT PATH
    mwe_sum=$(sha256_of "$2") || return 1
    mwe_mode=$(file_mode "$2") || return 1
    printf '%s %s %s\n' "$mwe_sum" "$mwe_mode" "$2" >> "$1"
}

# --- process identity -------------------------------------------------------

proc_pid() { # PIDFILE
    regular "$1" || return 1
    p=$(bb cat -- "$1") || return 1
    case $p in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#p}" -le 9 ] && [ "$p" -gt 1 ] || return 1
    printf '%s\n' "$p"
}

proc_start() { # PID
    bb awk '{sub(/^.*\) /, ""); if (NF>=20 && $1 !~ /^[ZXx]$/ && $20 ~ /^[0-9]+$/) print $20}' \
        "/proc/$1/stat" 2>/dev/null
}

boot_id() {
    [ -r /proc/sys/kernel/random/boot_id ] || return 1
    bi_boot=$(bb sed -n '1{s/[^0-9a-fA-F-]//g;p;}' /proc/sys/kernel/random/boot_id 2>/dev/null) || return 1
    case $bi_boot in ''|*[!0-9a-fA-F-]*) return 1 ;; esac
    printf '%s\n' "$bi_boot"
}

# --- runtime gates ----------------------------------------------------------

# A durable migration marker means a legacy transition is unfinished; the
# package runtime must not touch the data plane until the operator settles it
# with platform/android/legacy/migrate.sh.
migration_pending() {
    [ -e "$STATE/migration.json" ] || [ -L "$STATE/migration.json" ]
}

legacy_transaction_pending() {
    [ -e "$PHONE_ROOT/pool/state/transaction-dir" ] || [ -L "$PHONE_ROOT/pool/state/transaction-dir" ]
}

runtime_allowed() {
    regular "$STATE/package-owned" && absent "$PHONE_ROOT/paused" &&
        absent "$PHONE_ROOT/proxy-paused" && ! migration_pending && ! legacy_transaction_pending
}

apply_allowed() {
    runtime_allowed && absent "$PHONE_ROOT/refresh-paused" && absent "$PHONE_ROOT/refresh-disabled"
}

boot_registered() { regular "$BOOT_HOOK"; }

# --- listeners --------------------------------------------------------------

# True when one of the ports still owns a local socket in an ss listing.
sockets_busy() { # SS-OUTPUT "PORT PORT ..."
    printf '%s\n' "$1" | bb awk -v list="$2" '
      NF >= 4 {n=split($4,x,":"); m=split(list,want," ");
        for (i=1;i<=m;i++) if (x[n]==want[i]) found=1}
      END {exit found?1:0}'
}

ports_clear() {
    ss_bin=$SYSTEM_BIN/ss
    pc_tcp=$(bb timeout -k 1 2 "$ss_bin" -ltn 2>/dev/null) || return 1
    sockets_busy "$pc_tcp" "$SOCKS_PORT $HTTP_PORT $HEALTH_PORT $TPROXY_PORT" || return 1
    pc_udp=$(bb timeout -k 1 2 "$ss_bin" -lun 2>/dev/null) || return 1
    sockets_busy "$pc_udp" "$SOCKS_PORT $TPROXY_PORT"
}

# Prints the port when this configuration declares an inbound on it that also
# binds udp.
config_udp_port() { # PORT [CONFIG]
    cu_cfg=${2:-$CONFIG}
    regular "$cu_cfg" || return 1
    "$JQ_BIN" -er --argjson p "$1" '
        [.inbounds[]? | objects | select(.port == $p)
         | select((.settings.udp? == true) or
                  (([.network?, .settings.network?] | map(tostring) | join(",")) | test("udp")))]
        | select(length > 0) | $p' "$cu_cfg" >/dev/null 2>&1
}

listeners_ready() { # PID:START
    lr_p=${1%%:*}
    sockets=$(bb timeout -k 1 2 "$SYSTEM_BIN/ss" -ltnp 2>/dev/null) || return 1
    printf '%s\n' "$sockets" | bb awk -v pid="pid=$lr_p," -v a="127.0.0.1:$SOCKS_PORT" -v b="127.0.0.1:$HEALTH_PORT" '
        $1=="LISTEN" && index($0,pid) { if ($4==a) x=1; if ($4==b) y=1 }
        END { exit !(x && y) }' || return 1
    lu_udp=
    for lu_port in "$SOCKS_PORT" "$TPROXY_PORT"; do
        config_udp_port "$lu_port" || continue
        [ -n "$lu_udp" ] || lu_udp=$(bb timeout -k 1 2 "$SYSTEM_BIN/ss" -lunp 2>/dev/null) || return 1
        printf '%s\n' "$lu_udp" | bb awk -v pid="pid=$lr_p," -v want=":$lu_port" '
            index($0,pid) { n=split($4,x,":"); if (":" x[n]==want) f=1 }
            END { exit f?0:1 }' || return 1
    done
    exit 0
}

health_listener() {
    "$JQ_BIN" -er '[.inbounds[]|select(.tag=="pm-health-socks" or .port==$p)]|select(length==1)|.[0]
        | select(.tag=="pm-health-socks" and .listen=="127.0.0.1" and .protocol=="socks" and
                 .port==$p and .settings.auth=="noauth" and .settings.udp==false)|.port' \
        --argjson p "$HEALTH_PORT" "$CONFIG" >/dev/null 2>&1
}

# --- Xray process identity --------------------------------------------------

xray_identity() (
    p=$(proc_pid "$XRAY_PIDFILE") || exit 1
    regular "$XRAY_STARTTIME_FILE" || exit 1
    recorded=$(bb cat "$XRAY_STARTTIME_FILE") || exit 1
    case $recorded in ''|*[!0-9]*) exit 1 ;; esac
    s=$(proc_start "$p") && [ -n "$s" ] || exit 1
    [ "$s" = "$recorded" ] || exit 1
    [ "$(bb readlink "/proc/$p/exe" 2>/dev/null)" = "$XRAY_BIN" ] || exit 1
    printf '%s\0run\0-config\0%s\0' "$XRAY_BIN" "$CONFIG" |
        bb cmp -s - "/proc/$p/cmdline" || exit 1
    [ "$(proc_start "$p")" = "$s" ] && [ "$(proc_pid "$XRAY_PIDFILE")" = "$p" ] &&
        [ "$(bb cat "$XRAY_STARTTIME_FILE")" = "$s" ] || exit 1
    printf '%s:%s\n' "$p" "$s"
)

probe_cmdline_config() {
    bb tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | bb awk '
        { a[NR]=$0 }
        END {
            if (NR != 4 || a[2] != "run" || a[3] != "-config" || a[4] == "") exit 1
            print a[4]
        }'
}

probe_identity() (
    p=$1
    [ "$(bb stat -c '%u' "/proc/$p" 2>/dev/null)" = "$(id -u)" ] || exit 1
    exe=$(bb readlink "/proc/$p/exe" 2>/dev/null) || exit 1
    [ "${exe##*/}" = xray ] || exit 1
    private_dir "$STATE/probe-work" || exit 1
    for run in "$STATE"/probe-work/* "$STATE"/probe-work/.[!.]* "$STATE"/probe-work/..?*; do
        private_dir "$run" || continue
        [ "$(proc_pid "$run/probe.pid" 2>/dev/null)" = "$p" ] || continue
        regular "$run/probe.starttime" && regular "$run/probe.config" || continue
        start=$(bb cat "$run/probe.starttime") || continue
        case $start in ''|*[!0-9]*) continue ;; esac
        [ "$(proc_start "$p")" = "$start" ] || continue
        config=$(bb cat "$run/probe.config") || continue
        case $config in "$run"/*) ;; *) continue ;; esac
        regular "$config" || continue
        [ "$(bb readlink -f "$config" 2>/dev/null)" = "$config" ] || continue
        [ "$(bb stat -c '%u' "$config" 2>/dev/null)" = "$(id -u)" ] || continue
        printf '%s\0run\0-config\0%s\0' "$XRAY_BIN" "$config" |
            bb cmp -s - "/proc/$p/cmdline" || continue
        [ "$(proc_start "$p")" = "$start" ] &&
            [ "$(proc_pid "$run/probe.pid" 2>/dev/null)" = "$p" ] &&
            [ "$(bb cat "$run/probe.starttime")" = "$start" ] &&
            [ "$(bb cat "$run/probe.config")" = "$config" ] || continue
        exit 0
    done
    config=$(probe_cmdline_config "$p") || exit 1
    case $config in "$STATE"/probe-work/?*) ;; *) exit 1 ;; esac
    regular "$config" || exit 1
    [ "$(bb readlink -f "$config" 2>/dev/null)" = "$config" ] || exit 1
    [ "$(bb stat -c '%u' "$config" 2>/dev/null)" = 0 ] || exit 1
    [ "$exe" = "$XRAY_BIN" ] || exit 1
    printf '%s\0run\0-config\0%s\0' "$XRAY_BIN" "$config" |
        bb cmp -s - "/proc/$p/cmdline" || exit 1
    [ "$(bb readlink "/proc/$p/exe" 2>/dev/null)" = "$XRAY_BIN" ] || exit 1
    exit 0
)

xray_conflicts_clear() (
    owned=$(xray_identity 2>/dev/null) || owned=
    for d in /proc/[0-9]*; do
        p=${d##*/}
        [ -d "$d" ] || continue
        [ -r "$d/cmdline" ] || continue
        cmd=$(bb tr '\000' ' ' < "$d/cmdline" 2>/dev/null) || continue
        [ -n "$cmd" ] || continue
        exe=$(bb readlink "$d/exe" 2>/dev/null) || continue
        comm=$(bb cat "$d/comm" 2>/dev/null) || continue
        case "${exe##*/}:$comm" in *xray*)
            { [ -n "$owned" ] && [ "${owned%%:*}" = "$p" ] &&
                [ "$(xray_identity 2>/dev/null)" = "$owned" ]; } || probe_identity "$p" || exit 1 ;;
        esac
    done
)

xray_start() {
    # paths.sh already exports XRAY_LOCATION_ASSET; set it once more here so a
    # caller that pruned its environment still points Xray at the geo assets.
    XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR; export XRAY_LOCATION_ASSET
    "$BUSYBOX_BIN" setsid "$XRAY_BIN" run -config "$CONFIG" </dev/null >>"$GUARD_LOG" 2>&1 8>&- &
    pid=$!
    n=0; start=
    while [ "$n" -lt 10 ]; do
        start=$(proc_start "$pid") || start=
        if [ -n "$start" ] && [ "$(bb readlink "/proc/$pid/exe" 2>/dev/null)" = "$XRAY_BIN" ] &&
            printf '%s\0run\0-config\0%s\0' "$XRAY_BIN" "$CONFIG" | bb cmp -s - "/proc/$pid/cmdline"; then break; fi
        bb sleep 1; n=$((n+1))
    done
    if [ "$n" -ge 10 ] || [ "$(proc_start "$pid")" != "$start" ]; then
        kill -TERM "$pid" 2>/dev/null || true
        return 1
    fi
    printf '%s\n' "$start" > "$XRAY_STARTTIME_FILE" || return 1
    printf '%s\n' "$pid" > "$XRAY_PIDFILE" || return 1
    xray_identity >/dev/null
}
