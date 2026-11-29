#!/bin/sh
# Android publisher. The bundle is uploaded with scp into a device-side stage and
# the swap runs over ssh as `su -c '<script>'` under the package's own
# ownership-record lock. No descriptor is inherited into a child, so this works
# under /system/bin/sh (mksh). No device-side Python is required.
#
# The .attempted claim rules are identical to the Linux and Windows publishers
# and come from lib/contract.py.
set -eu
umask 077

PD_ROOT=${PD_ROOT:?PD_ROOT is required}
. "$PD_ROOT/lib/generated/shell.env"

host=${PUBLISH_HOST:?}
port=${PUBLISH_PORT:?}
user=${PUBLISH_USER:?}
key=${PUBLISH_KEY:?}
proxy=${PUBLISH_PROXY:-}
bundle=${PUBLISH_BUNDLE:?}
root=$PD_ANDROID_ROOT
bb=$PD_ANDROID_BUSYBOX
stage_dir=$PD_ANDROID_STAGE_DIR
stage_prefix=$PD_ANDROID_STAGE_PREFIX
terminal=$(printf '%s' "$PD_TERMINAL_APPLY" | tr ' ' '|')
files=$PD_BUNDLE_FILES
known_hosts=$PD_SSH_KNOWN_HOSTS
connect_timeout=$PD_SSH_CONNECT_TIMEOUT
strict=$PD_SSH_STRICT_HOST_KEY

case $root in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid package root' >&2; exit 1 ;; esac
case $stage_dir in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid stage directory' >&2; exit 1 ;; esac
case $stage_prefix in ''|*[!A-Za-z0-9._-]*) echo 'invalid stage prefix' >&2; exit 1 ;; esac
case $port in ''|*[!0-9]*) echo 'invalid port' >&2; exit 1 ;; esac
case $connect_timeout in ''|*[!0-9]*) echo 'invalid connect timeout' >&2; exit 1 ;; esac
case $strict in yes|no|accept-new) ;; *) echo 'invalid strict host key mode' >&2; exit 1 ;; esac

for n in $files; do
    [ -f "$bundle/$n" ] && [ ! -L "$bundle/$n" ] || { echo 'invalid bundle' >&2; exit 1; }
done

# Device lock helper. The current agent package merged every lock into
# <root>/lib/lock.sh; older installs still carry the publisher's own copy at
# <root>/platform/android/lockutil.sh. The package file wins. Probing happens
# before anything is uploaded or claimed, so a package without either file is
# refused with stage-invalid and no inbox write.
lock_pkg=${PD_DEVICE_LOCK:?PD_DEVICE_LOCK is missing; regenerate lib/generated}
lock_legacy=${PD_DEVICE_LOCKUTIL:?PD_DEVICE_LOCKUTIL is missing; regenerate lib/generated}
case $lock_pkg in ''|*[!A-Za-z0-9_./-]*) echo 'invalid package lock path' >&2; exit 1 ;; esac
case $lock_legacy in ''|*[!A-Za-z0-9_./-]*) echo 'invalid legacy lock path' >&2; exit 1 ;; esac

# POSIX single-quote a value for the remote shell (`su -c`).
shquote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

ssh_do() { # REMOTE-COMMAND
    if [ -n "$proxy" ]; then
        ssh -p "$port" -i "$key" -o BatchMode=yes -o "ConnectTimeout=$connect_timeout" \
            -o "StrictHostKeyChecking=$strict" -o "UserKnownHostsFile=$known_hosts" \
            -o "ProxyCommand=$proxy" "$user@$host" "$1"
    else
        ssh -p "$port" -i "$key" -o BatchMode=yes -o "ConnectTimeout=$connect_timeout" \
            -o "StrictHostKeyChecking=$strict" -o "UserKnownHostsFile=$known_hosts" \
            "$user@$host" "$1"
    fi
}

android_do() { # REMOTE-COMMAND (runs under su)
    ssh_do "su -c $(shquote "$1")"
}

scp_put() { # LOCAL-FILE
    if [ -n "$proxy" ]; then
        scp -P "$port" -i "$key" -o BatchMode=yes -o "ConnectTimeout=$connect_timeout" \
            -o "StrictHostKeyChecking=$strict" -o "UserKnownHostsFile=$known_hosts" \
            -o "ProxyCommand=$proxy" "$1" "$user@$host:$stage/"
    else
        scp -P "$port" -i "$key" -o BatchMode=yes -o "ConnectTimeout=$connect_timeout" \
            -o "StrictHostKeyChecking=$strict" -o "UserKnownHostsFile=$known_hosts" \
            "$1" "$user@$host:$stage/"
    fi
}

probe_script="if [ -f '$root/$lock_pkg' ]; then echo PDPROBE:package; \
elif [ -f '$root/$lock_legacy' ]; then echo PDPROBE:legacy; \
else echo PDPROBE:missing; fi"
if ! probe_out=$(android_do "$probe_script" 2>&1); then
    printf 'PUBLISH-ERROR:publish-failed\n' >&2
    exit 1
fi
probe=$(printf '%s\n' "$probe_out" | tr -d '\r' |
    grep -xE 'PDPROBE:(package|legacy|missing)' | tail -n 1) || true
probe=${probe#PDPROBE:}
case $probe in
    package) lock_rel=$lock_pkg ;;
    legacy) lock_rel=$lock_legacy ;;
    *) printf 'PUBLISH-ERROR:stage-invalid\n' >&2; exit 1 ;;
esac

stage=
cleanup() {
    [ -n "$stage" ] || return 0
    case "$stage" in
        "$stage_dir/$stage_prefix"????????) ;;
        *) return 0 ;;
    esac
    case "${stage#"$stage_dir/$stage_prefix"}" in
        *[!A-Za-z0-9]*|'') return 0 ;;
    esac
    ssh_do "if [ -d '$stage' ]; then $bb rm -rf -- $stage; fi" >/dev/null 2>&1 || true
}
trap 'rc=$?; trap - EXIT HUP INT TERM; cleanup; exit "$rc"' EXIT
trap 'exit 1' HUP INT TERM

stage_pattern=$(printf '%s' "$stage_dir/$stage_prefix" | sed 's/[.]/\\./g')
stage_raw=$(ssh_do "umask 077; $bb mktemp -d '$stage_dir/$stage_prefix'XXXXXXXX") ||
    { echo 'stage creation failed' >&2; exit 1; }
stage=$(printf '%s\n' "$stage_raw" | tr -d '\r' |
    grep -xE "$stage_pattern[A-Za-z0-9]{8}" | tail -n 1) || true
case "$stage" in
    "$stage_dir/$stage_prefix"????????) ;;
    *) echo 'invalid stage path' >&2; exit 1 ;;
esac
suffix=${stage#"$stage_dir/$stage_prefix"}
case "$suffix" in
    *[!A-Za-z0-9]*|'') echo 'invalid stage suffix' >&2; exit 1 ;;
esac
token=$suffix

# The stage may be written by the SSH user; if the Android user cannot write the
# stage directory the scp fails and the trap removes the stage.
for f in $files; do
    scp_put "$bundle/$f" >/dev/null
done

# One ownership record at state/operation.lock.d; refusals exit 75 with nothing
# written. Once writing starts, an EXIT trap removes only this attempt's
# token-named temp files. .attempted is written before .ready, so the claim is
# visible before the bundle is published.
script=$(sed -e "s~@ROOT@~$root~g" -e "s~@BB@~$bb~g" -e "s~@STAGE@~$stage~g" \
    -e "s~@TOKEN@~$token~g" -e "s~@TERMINAL@~$terminal~g" -e "s~@FILES@~$files~g" \
    -e "s|@LOCKREL@|$lock_rel|g" -e "s|@OPLOCK@|$PD_STATUS_LOCK_DIR|g" \
    -e "s|@READY@|$PD_INBOX_READY|g" -e "s|@ATTEMPTED@|$PD_INBOX_ATTEMPTED|g" \
    -e "s|@NEW@|$PD_INBOX_NEW_PREFIX|g" -e "s|@PENDING@|$PD_STATE_PENDING|g" \
    -e "s|@LAST@|$PD_STATE_LAST_RESULT|g" -e "s|@BUSY@|$PD_EXIT_BUSY|g" <<'EOS'
set -eu
root=@ROOT@
bb=@BB@
stage=@STAGE@
token=@TOKEN@
files='@FILES@'
test -d "$root/state" -a -d "$root/inbox"
# Lock adapter. Two device layouts are supported and both expose the same
# public functions, so the call shape is fixed here and the file only supplies
# the implementation:
#   package : <root>/lib/lock.sh                 lock_acquire PATH TMP-PARENT
#                                                lock_release PATH
#   legacy  : <root>/platform/android/lockutil.sh  same names and arguments
# Both read the BusyBox binary from BUSYBOX_BIN; a variant that takes only PATH
# ignores the extra positional argument.
lockfile=$root/@LOCKREL@
test -f "$lockfile" || { printf 'PUBLISH-ERROR:stage-invalid\n' >&2; exit 1; }
BUSYBOX_BIN=$bb
export BUSYBOX_BIN
. "$lockfile"
command -v lock_acquire >/dev/null 2>&1 && command -v lock_release >/dev/null 2>&1 ||
  { printf 'PUBLISH-ERROR:stage-invalid\n' >&2; exit 1; }
publish_lock_take() { lock_acquire "$1" "$2"; }
publish_lock_drop() { lock_release "$1"; }
opl=$root/state/@OPLOCK@
[ ! -L "$opl" ] || exit 1
cleanup_token() {
  for n in $files; do "$bb" rm -f -- "$root/inbox/@NEW@$token-$n"; done
  "$bb" rm -f -- "$root/inbox/@NEW@@READY@-$token"
  "$bb" rm -f -- "$root/inbox/@NEW@@ATTEMPTED@-$token"
}
trap 'rc=$?; trap - EXIT HUP INT TERM; if [ "$rc" -ne 0 ]; then cleanup_token || true; fi; publish_lock_drop "$opl"; exit "$rc"' EXIT HUP INT TERM
publish_lock_take "$opl" "$root/state" || exit @BUSY@
[ ! -e "$root/inbox/@READY@" ] && [ ! -L "$root/inbox/@READY@" ] || exit @BUSY@
[ ! -e "$root/state/@PENDING@" ] && [ ! -L "$root/state/@PENDING@" ] || exit @BUSY@
if [ -e "$root/inbox/@ATTEMPTED@" ] || [ -L "$root/inbox/@ATTEMPTED@" ]; then
  [ -f "$root/inbox/@ATTEMPTED@" ] && [ ! -L "$root/inbox/@ATTEMPTED@" ] || exit 1
  [ -f "$root/state/@LAST@" ] && [ ! -L "$root/state/@LAST@" ] || exit @BUSY@
  res=$("$bb" cat -- "$root/state/@LAST@" 2>/dev/null || true)
  case $res in
    @TERMINAL@) "$bb" rm -f -- "$root/inbox/@ATTEMPTED@" ;;
    *) exit @BUSY@ ;;
  esac
fi
for n in $files; do
  [ ! -L "$root/inbox/$n" ] || exit 1
  "$bb" cp -- "$stage/$n" "$root/inbox/@NEW@$token-$n"
  "$bb" chmod 600 "$root/inbox/@NEW@$token-$n"
done
for n in $files; do "$bb" mv -f -- "$root/inbox/@NEW@$token-$n" "$root/inbox/$n"; done
: > "$root/inbox/@NEW@@ATTEMPTED@-$token"
"$bb" chmod 600 "$root/inbox/@NEW@@ATTEMPTED@-$token"
"$bb" mv -- "$root/inbox/@NEW@@ATTEMPTED@-$token" "$root/inbox/@ATTEMPTED@"
: > "$root/inbox/@NEW@@READY@-$token"
"$bb" chmod 600 "$root/inbox/@NEW@@READY@-$token"
"$bb" mv -- "$root/inbox/@NEW@@READY@-$token" "$root/inbox/@READY@"
trap - EXIT HUP INT TERM
publish_lock_drop "$opl"
"$bb" rm -rf -- "$stage"
EOS
)

rc=0
publish_out=$(android_do "$script" 2>&1) || rc=$?
if [ "$rc" -ne 0 ]; then
    case $publish_out in
        *rc=75*|*'"rc": 75'*) exit "$PD_EXIT_BUSY" ;;
    esac
    if [ "$rc" -eq "$PD_EXIT_BUSY" ]; then
        exit "$PD_EXIT_BUSY"
    fi
    token_out=$(printf '%s\n' "$publish_out" |
        sed -n 's/.*PUBLISH-ERROR:\([a-z][a-z0-9-]*\).*/\1/p' | tail -n 1)
    [ -n "$token_out" ] || token_out=publish-failed
    printf 'PUBLISH-ERROR:%s\n' "$token_out" >&2
    exit 1
fi
# The remote script removed the stage on success; skip the redundant cleanup.
stage=
