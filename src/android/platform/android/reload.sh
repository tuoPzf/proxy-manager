#!/system/bin/sh
# Android reload: ensure the package data plane before starting Xray, then
# replace the Xray process/config. The data plane itself (capture chains, the ip
# rule/table and the loopback sysctls) is owned by firewall.sh; this file only
# calls its `ensure`, which changes nothing while the plane is healthy.
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
. "$root/lib/lock.sh"
conf_load "$root/config/android.conf"
conf_export

[ "$#" -eq 0 ] && [ "$adapter" = "$PACKAGE_DIR/platform/android" ] && [ "$(id -u)" = 0 ] || die 'reload-invalid-context'
private_dir "$STATE" && private_dir "$LOG_DIR" && boot_registered && runtime_allowed || die 'reload-not-allowed'

# Stop the package-owned Xray with identity checks (pid + start time + argv).
identity=$(xray_identity 2>/dev/null) || identity=
if [ -n "$identity" ]; then
    pid=${identity%%:*}; start=${identity#*:}
    kill -TERM "$pid" 2>/dev/null || true
    n=0
    while [ -d "/proc/$pid" ] && [ "$(proc_start "$pid")" = "$start" ]; do
        [ "$n" -lt 15 ] || { kill -KILL "$pid" 2>/dev/null || true; break; }
        bb sleep 1; n=$((n+1))
    done
fi
# A remaining listener is a reason not to start.
ports_clear || die 'reload-port-busy'

# The transparent data plane must exist before Xray serves it.
"$ANDROID_SH" "$adapter/firewall.sh" ensure || die 'reload-firewall-failed'
xray_start || die 'reload-start-failed'
pid=$(proc_pid "$XRAY_PIDFILE" 2>/dev/null) || pid=

n=0; ok=0
while [ "$n" -lt 20 ]; do
    if [ -n "$pid" ]; then
        ok=1
        for port in "$SOCKS_PORT" "$HTTP_PORT" "$HEALTH_PORT" "$TPROXY_PORT"; do
            if ! "$SYSTEM_BIN/ss" -ltnp 2>/dev/null | bb grep -q ":$port .*pid=$pid,"; then
                ok=0; break
            fi
        done
        [ "$ok" = 1 ] && break
        ok=0
    fi
    bb sleep 1; n=$((n+1))
done
if [ "$ok" != 1 ]; then
    [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
    bb sleep 1
    die 'reload-listen-failed'
fi
# Start the supervisor only when no live guard owns its lock. A stale lock is
# reclaimed by the new supervisor.
case $(lock_status "$STATE/guard.lock.d") in
    absent|stale)
        "$BUSYBOX_BIN" setsid "$ANDROID_SH" "$adapter/guard.sh" --supervise >/dev/null 2>&1 & ;;
esac
exit 0
