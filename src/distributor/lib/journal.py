"""Atomic journal documents.

A journal is written once with ``O_EXCL`` when the run starts and renamed into
place afterwards, so a torn write can never leave half a JSON document at the
final path. Nothing in this module knows where the journal lives.
"""
import json
import os


class JournalError(Exception):
    """The journal could not be written or read back."""


def _encode(data):
    return (json.dumps(data, sort_keys=True) + '\n').encode('utf-8')


def _fsync_file(path, payload, exclusive):
    tmp = path.with_name(path.name + '.tmp')
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW
    flags |= os.O_EXCL if exclusive else os.O_TRUNC
    fd = os.open(tmp, flags, 0o600)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def create(path, data):
    """Publish the first journal atomically; never overwrite an existing one."""
    try:
        _fsync_file(path, _encode(data), exclusive=True)
    except OSError as exc:
        raise JournalError(str(exc))


def replace(path, data):
    """Replace an already-created journal atomically."""
    try:
        _fsync_file(path, _encode(data), exclusive=False)
    except OSError as exc:
        raise JournalError(str(exc))


def read(path):
    try:
        with open(path, 'rb') as stream:
            return json.loads(stream.read().decode('utf-8'))
    except (OSError, ValueError) as exc:
        raise JournalError(str(exc))
