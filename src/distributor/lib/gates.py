"""Pre-flight gates: the controller lock, the retired-writer check, the engine
asset check and the strict output-directory walk.

All values (lock root, unit names, engine paths) are parameters. The lock root
is the same directory the run uses for its journal, so ``--state`` decides both
and a run can never take a lock in one state tree while writing into another.
"""
import fcntl
import os
import stat
import subprocess
import sys


class GateError(Exception):
    """A gate refused the run; the message is a fixed token, never prose."""


def controller_lock(state, name):
    """Open and exclusively lock ``state/name`` (0700 dir, 0600 file).

    Returns the descriptor. ``BlockingIOError`` propagates so the caller can
    report the busy exit code instead of inventing a verdict.
    """
    root = os.path.abspath(str(state))
    info = os.lstat(root)
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or
            stat.S_IMODE(info.st_mode) != 0o700 or os.path.realpath(root) != root):
        raise GateError('unsafe-lock-root')
    fd = os.open(os.path.join(root, name), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
            stat.S_IMODE(info.st_mode) != 0o600):
        os.close(fd)
        raise GateError('unsafe-lock')
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return fd


def release_lock(fd):
    if fd is None:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    except OSError:
        pass
    try:
        os.close(fd)
    except OSError:
        pass


def _systemctl(args):
    return subprocess.run(['systemctl'] + args, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True)


def old_writer_stopped(units):
    """True only when every retired unit is inactive/failed or really deleted.

    A unit that is running, activating, in an unknown state, or whose state
    cannot be queried keeps the gate closed.
    """
    for unit in units:
        try:
            result = _systemctl(['is-active', unit])
        except OSError:
            return False
        state = result.stdout.strip()
        if result.returncode == 3 and state in ('inactive', 'failed'):
            continue
        if result.returncode == 4:
            try:
                shown = _systemctl(['show', '-p', 'LoadState', '--value', unit])
            except OSError:
                return False
            if shown.returncode == 0 and shown.stdout.strip() == 'not-found':
                continue
        return False
    return True


def require_engine(config):
    """Every configured engine asset must exist before a build is attempted."""
    for key in ('engine.validate', 'engine.sample', 'engine.score', 'engine.jq_lib'):
        path = config.engine_path(key)
        if not path.exists():
            raise GateError('missing-engine-asset: %s' % key)
    return True


def validate_document(config, kind, path):
    """Run the shared validator on a devices/rules/snapshot document."""
    cmd = [config.must('engine.shell'), str(config.engine_path('engine.validate')),
           kind, str(path)]
    env = dict(os.environ)
    env['JQ'] = str(config.get('engine.jq'))
    try:
        return subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, env=env).returncode == 0
    except OSError:
        return False


def safe_output_dir(path):
    """Walk from / without following links, creating missing components.

    Every ancestor must be owned by root or the current user and must not be
    group/other writable (a sticky root-owned ancestor is accepted). The final
    directory must be owned by the current user with mode 0700.
    """
    target = os.path.abspath(str(path))
    if '..' in target.split(os.sep):
        raise GateError('invalid-output-path')
    directory = os.open('/', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = None
        parts = target.split(os.sep)
        for index, part in enumerate(parts):
            if index == 0 or not part:
                continue
            try:
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                                dir_fd=directory)
            except FileNotFoundError:
                os.mkdir(part, 0o700, dir_fd=directory)
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                                dir_fd=directory)
            os.close(directory)
            directory = child
            info = os.fstat(directory)
            final = index == len(parts) - 1
            if final:
                if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
                    raise GateError('unsafe-output-directory')
            elif (info.st_uid not in (0, os.getuid()) or
                  (info.st_mode & 0o022 and
                   not (info.st_uid == 0 and info.st_mode & stat.S_ISVTX))):
                raise GateError('unsafe-output-ancestor')
        if info is None:
            raise GateError('invalid-output-path')
    finally:
        os.close(directory)
    return target


def fail(message):
    print('distributor: %s' % message, file=sys.stderr)
