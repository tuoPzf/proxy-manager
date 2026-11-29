#!/bin/sh
# Android publisher. The connection comes from the Ansible inventory (same
# host, port, user, key and jump host as `ansible`); the bundle is uploaded
# with scp into a device-side stage and the swap runs under the package's own
# ownership-record lock. No descriptor is inherited into a child, so this works
# under /system/bin/sh (mksh). No device-side Python is required.
#
# The .attempted claim rules are identical to the Linux and Windows publishers
# and come from lib/contract.py.
set -eu
umask 077

PD_ROOT=${PD_ROOT:?PD_ROOT is required}
# allexport: the inventory probe runs as a child Python process and reads
# PD_ANSIBLE_* from its environment, not from this shell's variables.
set -a
. "$PD_ROOT/lib/generated/shell.env"
set +a

host=${PUBLISH_HOST:?}
bundle=${PUBLISH_BUNDLE:?}
inv=$PD_ANSIBLE_INVENTORY
known_hosts=$PD_ANSIBLE_KNOWN_HOSTS
root=$PD_ANDROID_ROOT
bb=$PD_ANDROID_BUSYBOX
stage_dir=$PD_ANDROID_STAGE_DIR
stage_prefix=$PD_ANDROID_STAGE_PREFIX
terminal=$(printf '%s' "$PD_TERMINAL_APPLY" | tr ' ' '|')
files=$PD_BUNDLE_FILES

case $root in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid package root' >&2; exit 1 ;; esac
case $stage_dir in ''|*[!A-Za-z0-9_./:-]*) echo 'invalid stage directory' >&2; exit 1 ;; esac
case $stage_prefix in ''|*[!A-Za-z0-9._-]*) echo 'invalid stage prefix' >&2; exit 1 ;; esac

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

if ! probe_out=$(ansible "$host" -i "$inv" -m raw -a \
        "if [ -f '$root/$lock_pkg' ]; then echo PDPROBE:package; \
         elif [ -f '$root/$lock_legacy' ]; then echo PDPROBE:legacy; \
         else echo PDPROBE:missing; fi" 2>&1); then
    printf 'PUBLISH-ERROR:publish-failed\n' >&2
    exit 1
fi
probe=$(printf '%s\n' "$probe_out" | tr -d '\r' |
    grep -xE 'PDPROBE:(package|legacy|missing)' | tail -n 1)
case $probe in
    PDPROBE:package) lock_rel=$lock_pkg ;;
    PDPROBE:legacy) lock_rel=$lock_legacy ;;
    *) printf 'PUBLISH-ERROR:stage-invalid\n' >&2; exit 1 ;;
esac

conn=$(mktemp "$PD_LOCAL_TEMP/proxy-conn.XXXXXXXX") || { echo 'cannot create temp file' >&2; exit 1; }
stage=

cleanup() {
    rm -f -- "$conn"
    [ -n "$stage" ] || return 0
    case "$stage" in
        "$stage_dir/$stage_prefix"????????) ;;
        *) return 0 ;;
    esac
    case "${stage#"$stage_dir/$stage_prefix"}" in
        *[!A-Za-z0-9]*|'') return 0 ;;
    esac
    ansible "$host" -i "$inv" -m raw -a "$bb rm -rf -- $stage" >/dev/null 2>&1 || true
}
trap 'rc=$?; trap - EXIT HUP INT TERM; cleanup; exit "$rc"' EXIT
trap 'exit 1' HUP INT TERM

# Resolve ansible_host/ansible_port/ansible_user/ansible_ssh_private_key_file
# and the inventory ProxyCommand. Values are validated here and stay out of
# argv. `ansible-inventory --host X --list` is rejected by ansible-core, so
# --list is used and the host is looked up in _meta.hostvars.
"$PD_PYTHON" - "$inv" "$host" >"$conn" <<'PY' || { echo 'inventory resolution failed' >&2; exit 1; }
import json, os, re, shlex, subprocess, sys

inventory, host = sys.argv[1], sys.argv[2]

def fail(message):
    print('publish_android: ' + message, file=sys.stderr)
    sys.exit(1)

try:
    proc = subprocess.run(
        ['ansible-inventory', '-i', inventory, '--list'],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        timeout=120, check=False)
except (OSError, subprocess.SubprocessError):
    fail('inventory lookup failed')
if proc.returncode:
    fail('inventory lookup failed')
try:
    data = json.loads(proc.stdout.decode('utf-8'))
except (UnicodeDecodeError, ValueError):
    fail('inventory output is not JSON')

hostvars = data.get('_meta', {}).get('hostvars')
if not isinstance(hostvars, dict) or not isinstance(hostvars.get(host), dict):
    fail('unknown inventory host')
hostvars = hostvars[host]

def text(name, default=''):
    value = hostvars.get(name)
    if value is None or value == '':
        return default
    if isinstance(value, bool) or not isinstance(value, (str, int)):
        fail('invalid inventory variable: ' + name)
    return str(value)

target = text('ansible_host', host)
port = text('ansible_port', os.environ['PD_ANSIBLE_DEFAULT_PORT'])
user = text('ansible_user', os.environ['PD_ANSIBLE_DEFAULT_USER'])
key = os.path.expanduser(text('ansible_ssh_private_key_file', os.environ['PD_ANSIBLE_DEFAULT_KEY']))
common = text('ansible_ssh_common_args', '')

if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,252}', target):
    fail('invalid ansible_host')
if not re.fullmatch(r'[0-9]{1,5}', port) or not 1 <= int(port) <= 65535:
    fail('invalid ansible_port')
if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9._-]{0,63}', user):
    fail('invalid ansible_user')
if not re.fullmatch(r'/[A-Za-z0-9._/-]{1,512}', key) or '/../' in key + '/' or key.endswith('/'):
    fail('invalid ansible_ssh_private_key_file')
if not os.path.isfile(key):
    fail('private key not found')

proxy = ''
try:
    tokens = shlex.split(common)
except ValueError:
    fail('invalid ansible_ssh_common_args')
for token in tokens:
    for prefix in ('ProxyCommand=', '-oProxyCommand='):
        if token.startswith(prefix):
            proxy = token[len(prefix):]
if any(ord(char) < 32 or ord(char) == 127 for char in proxy):
    fail('invalid ProxyCommand')

sys.stdout.write('\n'.join((target, port, user, key, proxy)) + '\n')
PY

{
    IFS= read -r target &&
    IFS= read -r port &&
    IFS= read -r user &&
    IFS= read -r key &&
    IFS= read -r proxycmd
} <"$conn" || { echo 'connection parameters could not be read' >&2; exit 1; }

stage_pattern=$(printf '%s' "$stage_dir/$stage_prefix" | sed 's/[.]/\\./g')
stage=$(ansible "$host" -i "$inv" -m raw \
    -a "umask 077; $bb mktemp -d '$stage_dir/$stage_prefix'XXXXXXXX" |
    tr -d '\r' |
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

case $target in
    *:*) dest="[$target]" ;;
    *) dest=$target ;;
esac
files_as_args=
for n in $files; do
    files_as_args="$files_as_args $bundle/$n"
done
upload() {
    if [ -n "$proxycmd" ]; then
        scp -P "$port" -i "$key" -o BatchMode=yes -o StrictHostKeyChecking=yes \
            -o UserKnownHostsFile="$known_hosts" -o "ProxyCommand=$proxycmd" \
            $files_as_args "$user@$dest:$stage/" >/dev/null
    else
        scp -P "$port" -i "$key" -o BatchMode=yes -o StrictHostKeyChecking=yes \
            -o UserKnownHostsFile="$known_hosts" \
            $files_as_args "$user@$dest:$stage/" >/dev/null
    fi
}
upload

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

if ! publish_out=$(ansible "$host" -i "$inv" -m raw -a "$script" 2>&1); then
    # The remote stage is still in place; the trap below removes it.
    case $publish_out in
        *rc=75*|*'"rc": 75'*) exit "$PD_EXIT_BUSY" ;;
    esac
    token_out=$(printf '%s\n' "$publish_out" |
        sed -n 's/.*PUBLISH-ERROR:\([a-z][a-z0-9-]*\).*/\1/p' | tail -n 1)
    [ -n "$token_out" ] || token_out=publish-failed
    printf 'PUBLISH-ERROR:%s\n' "$token_out" >&2
    exit 1
fi
# The remote script removed the stage on success; skip the redundant cleanup.
stage=
