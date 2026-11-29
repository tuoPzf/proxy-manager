#!/bin/sh
# Linux publisher: copy the bundle into a private remote stage with scp, then
# run the swap script over ssh. The remote stage is created with mktemp -d; the
# publish script optionally runs under `sudo -n` (transport.sudo=true).
#
# Claim protocol (shared with Android and Windows, defined in lib/contract.py):
#   * a previous unfinished attempt is refused with exit 75 unless the device
#     reports a terminal last_result, in which case .attempted is cleared;
#   * this attempt writes .attempted before it swaps the bundle, and .ready is
#     still written last, so a partial swap is never published.
set -eu
umask 077

PD_ROOT=${PD_ROOT:?PD_ROOT is required}
. "$PD_ROOT/lib/generated/shell.env"

host=${PUBLISH_HOST:?}
port=${PUBLISH_PORT:?}
user=${PUBLISH_USER:?}
key=${PUBLISH_KEY:?}
proxy=${PUBLISH_PROXY:-}
sudo=${PUBLISH_SUDO:-0}
bundle=${PUBLISH_BUNDLE:?}
root=$PD_LINUX_ROOT
stage_dir=$PD_LINUX_STAGE_DIR
stage_prefix=$PD_LINUX_STAGE_PREFIX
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

# POSIX single-quote a value for the remote shell (`su -c`, `sudo -n sh -c`).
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

stage_pattern=$(printf '%s' "$stage_dir/$stage_prefix" | sed 's/[.]/\\./g')
stage_raw=$(ssh_do "umask 077; mktemp -d '$stage_dir/$stage_prefix'XXXXXXXX") ||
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

cleanup() {
    [ "$stage" = "$stage_dir/$stage_prefix$suffix" ] || return 0
    ssh_do "rm -rf -- '$stage'" >/dev/null 2>&1 || true
}
trap 'rc=$?; trap - EXIT HUP INT TERM; cleanup; exit "$rc"' EXIT
trap 'exit 1' HUP INT TERM

for f in $files; do
    scp_put "$bundle/$f" >/dev/null
done

script=$(sed -e "s~@ROOT@~$root~g" -e "s~@STAGE@~$stage~g" -e "s~@TOKEN@~$token~g" \
    -e "s~@TERMINAL@~$terminal~g" -e "s~@FILES@~$files~g" \
    -e "s|@OPLOCK@|$PD_STATUS_OPERATION_LOCK|g" -e "s|@READY@|$PD_INBOX_READY|g" \
    -e "s|@ATTEMPTED@|$PD_INBOX_ATTEMPTED|g" -e "s|@NEW@|$PD_INBOX_NEW_PREFIX|g" \
    -e "s|@PENDING@|$PD_STATE_PENDING|g" -e "s|@LAST@|$PD_STATE_LAST_RESULT|g" \
    -e "s|@BUSY@|$PD_EXIT_BUSY|g" <<'EOS'
set -eu
root=@ROOT@
stage=@STAGE@
token=@TOKEN@
files='@FILES@'
test -d "$root/state" -a -d "$root/inbox"
exec 9>>"$root/state/@OPLOCK@"
flock -n 9 || exit @BUSY@
[ ! -e "$root/inbox/@READY@" ] && [ ! -L "$root/inbox/@READY@" ] || exit @BUSY@
[ ! -e "$root/state/@PENDING@" ] && [ ! -L "$root/state/@PENDING@" ] || exit @BUSY@
if [ -e "$root/inbox/@ATTEMPTED@" ] || [ -L "$root/inbox/@ATTEMPTED@" ]; then
  [ -f "$root/inbox/@ATTEMPTED@" ] && [ ! -L "$root/inbox/@ATTEMPTED@" ] || exit 1
  [ -f "$root/state/@LAST@" ] && [ ! -L "$root/state/@LAST@" ] || exit @BUSY@
  res=$(cat -- "$root/state/@LAST@" 2>/dev/null || true)
  case $res in
    @TERMINAL@) rm -f -- "$root/inbox/@ATTEMPTED@" ;;
    *) exit @BUSY@ ;;
  esac
fi
cleanup_token() {
  for n in $files; do rm -f -- "$root/inbox/@NEW@$token-$n"; done
  rm -f -- "$root/inbox/@NEW@@READY@-$token"
  rm -f -- "$root/inbox/@NEW@@ATTEMPTED@-$token"
}
trap 'rc=$?; if [ "$rc" -ne 0 ]; then cleanup_token || true; fi; exit "$rc"' EXIT HUP INT TERM
for n in $files; do
  [ ! -L "$root/inbox/$n" ] || exit 1
  cp "$stage/$n" "$root/inbox/@NEW@$token-$n"
  chmod 600 "$root/inbox/@NEW@$token-$n"
done
for n in $files; do mv -f "$root/inbox/@NEW@$token-$n" "$root/inbox/$n"; done
: > "$root/inbox/@NEW@@ATTEMPTED@-$token"
chmod 600 "$root/inbox/@NEW@@ATTEMPTED@-$token"
mv "$root/inbox/@NEW@@ATTEMPTED@-$token" "$root/inbox/@ATTEMPTED@"
: > "$root/inbox/@NEW@@READY@-$token"
chmod 600 "$root/inbox/@NEW@@READY@-$token"
mv "$root/inbox/@NEW@@READY@-$token" "$root/inbox/@READY@"
trap - EXIT HUP INT TERM
rm -rf -- "$stage"
EOS
)

if [ "$sudo" = 1 ]; then
    remote_cmd="sudo -n sh -c $(shquote "$script")"
else
    remote_cmd=$script
fi

rc=0
publish_out=$(ssh_do "$remote_cmd" 2>&1) || rc=$?
if [ "$rc" -ne 0 ]; then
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
