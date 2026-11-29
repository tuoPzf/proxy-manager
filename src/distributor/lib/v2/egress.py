"""Subscription egress taken from the configuration, never from code.

One source of truth for how the fetch stage reaches the subscription host. The
distributor reads ``sources.egress`` (``{mode, host, port}``) and passes the
validated mapping to the fetch functions; a standalone run of the vendored
modules reads the same mapping from the ``PD_SOURCE_EGRESS`` environment
variable as JSON. There is no built-in proxy: without a configuration the mode
is ``none`` and the request goes direct, with every proxy environment variable
explicitly ignored.

``mode`` values:

* ``none``   no proxy; curl runs with ``--noproxy *``.
* ``socks5`` SOCKS5 with remote DNS (``socks5h://``), the setting a local Xray
             or similar client exposes.
* ``http``   plain HTTP CONNECT proxy (``http://``).

Failures raise ``ValueError('invalid-egress')``; callers fold that into their
own fixed reason vocabulary.
"""
import json
import os
import re

ENV = 'PD_SOURCE_EGRESS'
MODES = ('none', 'socks5', 'http')
DEFAULT = {'mode': 'none'}

_HOST = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,252}\Z')


def normalize(value):
    """Validate one egress mapping and return a fresh copy of it."""
    if value is None:
        return dict(DEFAULT)
    if not isinstance(value, dict):
        raise ValueError('invalid-egress')
    mode = value.get('mode', 'none')
    if mode not in MODES:
        raise ValueError('invalid-egress')
    if mode == 'none':
        if set(value) - {'mode'}:
            raise ValueError('invalid-egress')
        return {'mode': 'none'}
    host = value.get('host')
    port = value.get('port')
    if (not isinstance(host, str) or not _HOST.fullmatch(host) or
            not isinstance(port, int) or isinstance(port, bool) or
            not 1 <= port <= 65535):
        raise ValueError('invalid-egress')
    return {'mode': mode, 'host': host, 'port': port}


def from_env(environ=None):
    """Egress from ``PD_SOURCE_EGRESS``; absent or empty means ``none``."""
    environ = os.environ if environ is None else environ
    raw = environ.get(ENV, '')
    if not raw.strip():
        return dict(DEFAULT)
    try:
        return normalize(json.loads(raw))
    except (ValueError, TypeError):
        raise ValueError('invalid-egress') from None


def resolve(config_value=None, environ=None):
    """Explicit configuration first, then the environment, then ``none``."""
    if config_value is not None:
        return normalize(config_value)
    return from_env(environ)


def proxy_url(egress):
    """The curl ``--proxy`` value, or None for a direct connection."""
    if egress['mode'] == 'none':
        return None
    scheme = 'socks5h' if egress['mode'] == 'socks5' else 'http'
    return '%s://%s:%d' % (scheme, egress['host'], egress['port'])


def curl_args(egress):
    """Arguments that pin the route and stop the environment from changing it."""
    url = proxy_url(egress)
    if url is None:
        return ['--noproxy', '*']
    return ['--proxy', url, '--noproxy', '']
