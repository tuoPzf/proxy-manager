#!/bin/sh
# Linux publisher: copy the bundle into a private stage over the configured
# connection, then publish it under the package operation lock.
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
bundle=${PUBLISH_BUNDLE:?}
root=$PD_LINUX_ROOT
stage_dir=$PD_LINUX_STAGE_DIR
stage_prefix=$PD_LINUX_STAGE_PREFIX
terminal=$(printf '%s' "$PD_TERMINAL_APPLY" | tr ' ' '|')
files=$PD_BUNDLE_FILES

case $root in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid package root' >&2; exit 1 ;; esac
case $stage_dir in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid stage directory' >&2; exit 1 ;; esac
case $stage_prefix in ''|*[!A-Za-z0-9._-]*) echo 'invalid stage prefix' >&2; exit 1 ;; esac

case " $PD_ANSIBLE_LOCAL_HOSTS " in
    *" $host "*) common_args="-i localhost, -c local"; target=localhost ;;
    *) common_args="-i $PD_ANSIBLE_INVENTORY -b"; target=$host ;;
esac

stage_pattern=$(printf '%s' "$stage_dir/$stage_prefix" | sed 's/[.]/\\./g')
stage=$(ansible "$target" $common_args -m shell \
    -a "mktemp -d '$stage_dir/$stage_prefix'XXXXXXXX" |
    grep -xE "$stage_pattern[A-Za-z0-9]{8}")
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
    ansible "$target" $common_args -m shell -a "rm -rf -- '$stage'" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

for f in $files; do
    ansible "$target" $common_args -m copy -a "src=$bundle/$f dest=$stage/$f mode=0600" >/dev/null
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

ansible "$target" $common_args -m shell -a "$script" >/dev/null
