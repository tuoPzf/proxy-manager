"""Private file-transfer action and POSIX publication step.

Alternate transport for the POSIX platforms: instead of the shell publishers,
an operator playbook can call this action with an explicit package root. No
target Python is required; the bundle bytes never appear in argv.

Task arguments:
    bundle         controller path holding snapshot.json/devices.json/rules.json
    platform       linux (android is refused; see below)
    package_root   installed package root on the target
    stage_dir      parent directory for the private transfer stage
    stage_prefix   stage directory name prefix

The publication step follows the same claim contract as the shell publishers:
a previous unfinished attempt is refused with exit 75 unless the device reports
a terminal last_result, and this attempt writes ``.attempted`` before ``.ready``.
Fixed names come from ``lib/contract.py`` through PD_ROOT.

The swap runs under ``flock`` on ``state/operation.lock``. That is the Linux
package's lock. The Android package locks ``state/operation.lock.d`` with its
own ``lib/lock.sh`` owner record, and a ``flock`` on the same path does not
exclude that holder, so this action refuses ``platform=android`` instead of
taking the wrong lock; use ``platform/posix/publish-android.sh`` (it probes the
package lock and needs BusyBox from the configuration).
"""
import hashlib
import os
import re
import shlex
import sys

from ansible.plugins.action import ActionBase

_ROOT = os.environ.get('PD_ROOT', '')
if _ROOT and os.path.join(_ROOT, 'lib') not in sys.path:
    sys.path.insert(0, os.path.join(_ROOT, 'lib'))
try:
    import contract  # noqa: E402
except ImportError:  # the controller always exports PD_ROOT; fail closed otherwise
    contract = None


class ActionModule(ActionBase):
    TRANSFERS_FILES = True

    def run(self, tmp=None, task_vars=None):
        result = super().run(tmp, task_vars)
        args = self._task.args
        platform = args.get('platform')
        bundle = args.get('bundle')
        package_root = args.get('package_root')
        stage_dir = args.get('stage_dir')
        stage_prefix = args.get('stage_prefix')
        if contract is None:
            return dict(result, failed=True, msg='PD_ROOT is not set')
        if platform not in ('linux', 'android') or not all(
                isinstance(value, str) and value for value in
                (bundle, package_root, stage_dir, stage_prefix)):
            return dict(result, failed=True, msg='invalid arguments')
        if platform == 'android':
            # See the module docstring: flock cannot exclude the Android
            # package's owner-record lock, so this transport is Linux only.
            return dict(result, failed=True,
                        msg='android publishing requires platform/posix/publish-android.sh')
        for value in (package_root, stage_dir):
            if not re.fullmatch(r'/[A-Za-z0-9_./:-]+', value):
                return dict(result, failed=True, msg='invalid path argument')
        if not re.fullmatch(r'[A-Za-z0-9._-]{1,32}', stage_prefix):
            return dict(result, failed=True, msg='invalid stage prefix')
        sources = [os.path.join(bundle, name) for name in contract.BUNDLE_FILES]
        try:
            hashes = [hashlib.sha256(open(path, 'rb').read()).hexdigest() for path in sources]
        except OSError:
            return dict(result, failed=True, msg='unreadable bundle')

        def run_remote(command):
            res = self._low_level_execute_command(command, sudoable=(platform == 'linux'))
            if isinstance(res, dict):
                return int(res.get('rc', 1))
            if isinstance(res, (tuple, list)):
                return int(res[0])
            return int(res)

        rc, stdout, _ = self._connection.exec_command(
            'umask 077; mktemp -d %s' % shlex.quote(stage_dir.rstrip('/') + '/' + stage_prefix + 'XXXXXXXX'))
        remote = stdout.decode().strip() if isinstance(stdout, bytes) else stdout.strip()
        if rc or not re.fullmatch(re.escape(stage_dir.rstrip('/') + '/' + stage_prefix) + r'[A-Za-z0-9]{8}', remote):
            return dict(result, failed=True, msg='remote-stage-failed')
        try:
            for source, name in zip(sources, contract.BUNDLE_FILES):
                self._connection.put_file(source, remote + '/' + name)
            checks = ' && '.join(
                'test "$(sha256sum {0} | cut -d " " -f 1)" = {1}'.format(
                    shlex.quote(remote + '/' + name), digest)
                for name, digest in zip(contract.BUNDLE_FILES, hashes))
            files = ' '.join(contract.BUNDLE_FILES)
            terminal = '|'.join(contract.TERMINAL_APPLY)
            script = r'''set -eu
umask 077
root={root}
stage={stage}
token=${{stage##*.}}
files={files}
terminal='{terminal}'
test -d "$root/state" && test -d "$root/inbox" || exit 1
exec 9>>"$root/state/{oplock}"
flock -n 9 || exit {busy}
[ ! -e "$root/inbox/{ready}" ] && [ ! -L "$root/inbox/{ready}" ] || exit {busy}
[ ! -e "$root/state/{pending}" ] && [ ! -L "$root/state/{pending}" ] || exit {busy}
if [ -e "$root/inbox/{attempted}" ] || [ -L "$root/inbox/{attempted}" ]; then
  [ -f "$root/inbox/{attempted}" ] && [ ! -L "$root/inbox/{attempted}" ] || exit 1
  [ -f "$root/state/{last}" ] && [ ! -L "$root/state/{last}" ] || exit {busy}
  res=$(cat -- "$root/state/{last}" 2>/dev/null || true)
  case $res in
    $terminal) rm -f -- "$root/inbox/{attempted}" ;;
    *) exit {busy} ;;
  esac
fi
{checks} || exit 1
for n in $files; do
  [ ! -L "$root/inbox/$n" ] || exit 1
  [ ! -e "$root/inbox/{new}$token-$n" ] && [ ! -L "$root/inbox/{new}$token-$n" ] || exit 1
  cp "$stage/$n" "$root/inbox/{new}$token-$n"
  chmod 600 "$root/inbox/{new}$token-$n"
done
for n in $files; do mv -f "$root/inbox/{new}$token-$n" "$root/inbox/$n"; done
[ ! -e "$root/inbox/{new}{attempted}-$token" ] && [ ! -L "$root/inbox/{new}{attempted}-$token" ] || exit 1
: > "$root/inbox/{new}{attempted}-$token"
chmod 600 "$root/inbox/{new}{attempted}-$token"
mv "$root/inbox/{new}{attempted}-$token" "$root/inbox/{attempted}"
[ ! -e "$root/inbox/{new}{ready}-$token" ] && [ ! -L "$root/inbox/{new}{ready}-$token" ] || exit 1
: > "$root/inbox/{new}{ready}-$token"
chmod 600 "$root/inbox/{new}{ready}-$token"
mv "$root/inbox/{new}{ready}-$token" "$root/inbox/{ready}"
'''.format(root=shlex.quote(package_root), stage=shlex.quote(remote), files=files,
           terminal=terminal, checks=checks, oplock=contract.STATUS_OPERATION_LOCK,
           busy=contract.EXIT_BUSY, ready=contract.INBOX_READY,
           pending=contract.STATE_PENDING, attempted=contract.INBOX_ATTEMPTED,
           last=contract.STATE_LAST_RESULT, new=contract.INBOX_NEW_PREFIX)
            if run_remote(script):
                raise RuntimeError('publish-failed')
            # Cleanup only this run's private stage, never unknown remote material.
            if run_remote('rm -rf -- ' + shlex.quote(remote)):
                raise RuntimeError('publish-succeeded-cleanup-unconfirmed')
        except (RuntimeError, OSError):
            result.update(failed=True, msg='publish-failed-or-outcome-unknown')
            return result
        result.update(changed=True)
        return result
