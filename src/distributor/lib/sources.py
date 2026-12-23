#!/usr/bin/env python3
"""Fetch the enabled private subscriptions into a fresh per-run directory.

Exit 0 = every enabled source ok; 1 = partial (>=1 ok, >=1 failed);
3 = every source failed; 2 = stage crash (configuration/output dir/internal).

The private directory, the report names and the subscription egress all come
from the configuration; the subscription engine is vendored under ``lib/v2`` and
imported in place. The vendored modules hold no remote-control code: only fetch,
parse and reconcile.
"""
import argparse
import json
import os
import re
import stat
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
V2 = HERE / 'v2'
for entry in (str(HERE), str(V2)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

import contract  # noqa: E402
import egress  # noqa: E402
import import_nodes  # noqa: E402
import parse as payload  # noqa: E402
import subscription_fetch  # noqa: E402
import subscription_nodes  # noqa: E402

SOURCE_ID = re.compile(contract.SOURCE_ID_RE + r'\Z')
REASON = re.compile(contract.ERROR_TOKEN_RE + r'\Z')

# Fixed vocabulary for on-disk error reports. Raw upstream reasons are folded
# into these buckets so a report never carries provider text or payload bytes.
DOWNLOAD_REASONS = frozenset((
    'source-fetch-failed', 'source-http-status', 'source-auth-rejected',
    'source-rate-limited', 'source-redirect-refused', 'invalid-source-file',
    'missing-pyyaml',
))
PARSE_REASONS = frozenset((
    'malformed-node', 'malformed-base64', 'invalid-reality-key', 'invalid-tag',
    'unsupported-node-protocol', 'invalid-node-endpoint', 'private-node-endpoint',
    'unsafe-skipped-node', 'invalid-source', 'report-write-failed',
    'no-ss-nodes', 'invalid-ss-rotation-origin',
))
SCHEMA_REASONS = frozenset((
    'fetch-or-report-failed', 'invalid-report', 'empty-source', 'source-limit',
    'invalid-private-source-config', 'invalid-source-egress',
))
SHRINK_REASONS = frozenset(('large-shrink',))


def private_directory(path):
    path = Path(os.path.abspath(str(path)))
    info = path.lstat()
    if (path.resolve() != path or not stat.S_ISDIR(info.st_mode) or
            info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise ValueError('unprotected-output-directory')
    return path


def validate_sources(config):
    """Validate a parsed sources.json document and return its source mapping.

    Both the fetch stage and the doctor read the registry through this rule so
    the doctor accepts exactly the layouts the runtime accepts: schema 1, valid
    source ids, object settings and a boolean ``enabled`` (default true).
    """
    if (not isinstance(config, dict) or config.get('schema') != contract.SCHEMA_VERSION or
            not isinstance(config.get('sources'), dict)):
        raise ValueError('invalid-private-source-config')
    sources = config['sources']
    for source, settings in sources.items():
        if (not isinstance(source, str) or not SOURCE_ID.fullmatch(source) or
                not isinstance(settings, dict) or
                type(settings.get('enabled', True)) is not bool):
            raise ValueError('invalid-private-source-config')
    return sources


def load_sources(private_dir):
    try:
        config = json.loads(import_nodes.read_file(Path(private_dir) / 'sources.json', protected=True))
        return validate_sources(config)
    except (OSError, UnicodeError, ValueError, TypeError):
        raise ValueError('invalid-private-source-config') from None


def url_file(private_dir, settings):
    """Resolve one source's private .url path the same way the fetch stage does."""
    name = settings.get('url_file')
    if not isinstance(name, str):
        raise import_nodes.Rejected('invalid-source-file')
    path = Path(name)
    if path.parent != Path(private_dir) or path.suffix != '.url' or path.name in ('.url', '..url'):
        raise import_nodes.Rejected('invalid-source-file')
    return path


def fetch_report(private_dir, settings, route):
    raw = subscription_fetch.fetch_source(url_file(private_dir, settings), route)
    report = payload.parse_source_payload(raw, settings)
    _, reason = subscription_nodes._report(report)
    if reason is not None:
        raise import_nodes.Rejected(reason)
    report = subscription_nodes.apply_quarantine(report, settings.get('quarantined_node_hashes', []))
    _, reason = subscription_nodes._report(report)
    if reason is not None:
        raise import_nodes.Rejected(reason)
    return report


def reason_code(exc):
    """Reduce a stage failure to one fixed, content-free reason code."""
    reason = None
    if isinstance(exc, (ValueError, RuntimeError)) and REASON.fullmatch(str(exc)):
        reason = str(exc)
    if reason in DOWNLOAD_REASONS:
        return 'download-failed'
    if reason in PARSE_REASONS:
        return 'parse-failed'
    if reason in SCHEMA_REASONS:
        return 'schema-invalid'
    if reason in SHRINK_REASONS:
        return 'shrunk'
    return 'internal-stage-error'


def run(config, output_dir):
    """Fetch every enabled source; exit 0 all ok, 1 partial, 3 none ok."""
    private_dir = config.must('sources.private_dir')
    manifest_name = config.must('sources.manifest')
    try:
        route = egress.normalize(config.get('sources.egress'))
    except ValueError:
        raise ValueError('invalid-source-egress') from None
    sources = load_sources(private_dir)
    root = private_directory(output_dir)
    # The fixed id whitelist is written before the first fetch, so even a total
    # failure leaves the configured ids behind; only configured ids appear.
    subscription_fetch._write_report(root / manifest_name, {'schema': contract.SCHEMA_VERSION,
                                                          'ids': sorted(sources)})
    destination = root / 'sources'
    try:
        destination.mkdir(mode=0o700)
    except FileExistsError:
        pass
    destination = private_directory(destination)
    if any(destination.iterdir()):
        raise ValueError('output-directory-not-empty')
    succeeded = failed = 0
    for source, settings in sorted(sources.items()):
        if not settings.get('enabled', True):
            continue
        try:
            report = fetch_report(private_dir, settings, route)
        except Exception as exc:  # one source failing must not stop the others
            failed += 1
            subscription_fetch._write_report(destination / (source + '.error.json'),
                                             {'schema': contract.SCHEMA_VERSION,
                                              'reason': reason_code(exc)})
        else:
            subscription_fetch._write_report(destination / (source + '.json'), report)
            succeeded += 1
    if succeeded and failed:
        return 1
    return 0 if succeeded else 3


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--config', required=True)
    parser.add_argument('--output-dir', required=True, help='existing private per-run directory')
    args = parser.parse_args(argv)
    os.umask(0o077)
    import config as config_module
    try:
        cfg = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('sources: %s' % exc, file=sys.stderr)
        return 2
    try:
        return run(cfg, args.output_dir)
    except Exception as exc:
        print(reason_code(exc), file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
