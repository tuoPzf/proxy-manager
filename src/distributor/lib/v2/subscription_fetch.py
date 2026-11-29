#!/usr/bin/env python3
"""Fetch and stage subscriptions privately; never activate a configuration.

Reports contain node credentials and must not be logged. The request goes
through the egress configured as ``sources.egress`` (or ``PD_SOURCE_EGRESS``);
with mode ``none`` it goes direct and every proxy environment variable is
ignored. When a proxy is used, DNS is resolved by the proxy, so private DNS
answers cannot be independently verified here; use only owner-trusted
subscription hosts and an appropriately restricted proxy.
"""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
from collections import Counter
from datetime import datetime, timezone
from urllib.parse import urlsplit

import egress as egress_module
import import_nodes as importer

MAX_ENTRIES = 128


def _require(condition, reason):
    if not condition:
        raise importer.Rejected(reason)


def parse(raw, allow_stricter_tls=False):
    """Parse in memory, returning importer-compatible nodes and quality counts.

    Only Clash rows are eligible for the opt-in transformation. Share links
    retain the importer's existing security behavior, including pin policy.
    """
    _require(isinstance(allow_stricter_tls, bool), 'invalid-policy')
    _require(isinstance(raw, str) and len(raw.encode('utf-8')) <= importer.MAX_BYTES,
             'input-too-large')
    raw = raw.lstrip('\ufeff').strip()
    _require(bool(raw), 'empty-input')
    try:
        import yaml
    except ImportError:
        raise importer.Rejected('missing-pyyaml') from None

    class UniqueLoader(yaml.SafeLoader):
        def construct_mapping(self, node, deep=False):
            self.flatten_mapping(node)
            result = {}
            for key_node, value_node in node.value:
                key = self.construct_object(key_node, deep=deep)
                _require(isinstance(key, str), 'invalid-yaml-key')
                _require(key not in result, 'duplicate-yaml-key')
                result[key] = self.construct_object(value_node, deep=deep)
            return result

    try:
        document = yaml.load(raw, Loader=UniqueLoader)
    except (yaml.YAMLError, RecursionError):
        document = None
    if isinstance(document, dict):
        _require(isinstance(document.get('proxies'), list), 'invalid-clash-document')
        entries, kind = document['proxies'], 'clash'
    else:
        _require(not isinstance(document, list), 'invalid-clash-document')
        source = raw if re.search(r'^[a-zA-Z][a-zA-Z0-9+.-]*://', raw, re.M) else (
            document if isinstance(document, str) else raw)
        kind = 'links'
        if not re.search(r'^[a-zA-Z][a-zA-Z0-9+.-]*://', source, re.M):
            source = importer.b64decode(source)
            kind = 'base64-links'
        entries = [line.strip() for line in source.splitlines()
                   if line.strip() and not line.lstrip().startswith('#')]
    _require(len(entries) <= MAX_ENTRIES, 'too-many-nodes')
    skipped, nodes = Counter(), {}
    tightened = 0
    for entry in entries:
        try:
            p = entry if kind == 'clash' else importer.parse_link(entry)
            changed = False
            if (kind=='clash' and allow_stricter_tls and isinstance(p,dict) and
                    p.get('type') in ('trojan','vmess','vless')):
                # An empty TLS hostname means no explicit override, not an
                # instruction to accept any certificate. Keep full verification
                # against the server hostname instead; never synthesize trust.
                p=dict(p)
                for key in ('sni','servername'):
                    if p.get(key) == '':
                        del p[key]
                        changed=True
            if (kind == 'clash' and allow_stricter_tls and isinstance(p, dict)
                    and p.get('type') in ('trojan', 'vmess', 'vless')
                    and p.get('skip-cert-verify') is True):
                if 'reality-opts' in p and p.get('type') == 'vless':
                    p = dict(p)
                    del p['skip-cert-verify']
                    changed = True
                elif 'reality-opts' not in p and p.get('tls', p['type'] == 'trojan') is True:
                    p = dict(p, **{'skip-cert-verify': False})
                    changed = True
            outbound = importer.clash_to_outbound(p)
            data = importer.canonical(outbound)
            tag = 'proxy-' + hashlib.sha256(data.encode('utf-8')).hexdigest()[:16]
            if tag in nodes:
                _require(importer.canonical(nodes[tag]) == data, 'tag-collision')
                skipped['duplicate-node'] += 1
                continue
            outbound['tag'] = tag
            nodes[tag] = outbound
            tightened += int(changed)
        except importer.Rejected as exc:
            skipped[str(exc)] += 1
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
            skipped['malformed-node'] += 1
    count = len(entries)
    return {'schema': 1, 'format': kind, 'input_count': count,
            'imported_count': len(nodes), 'usable_fraction': len(nodes) / count if count else 0.0,
            'tightened_security_count': tightened,
            'unsupported_count': skipped['unsupported-protocol'],
            'nodes': [nodes[k] for k in sorted(nodes)],
            'skipped': [{'reason': reason, 'count': n} for reason, n in sorted(skipped.items()) if n]}


def _source_url(path):
    try:
        url = importer.read_file(path, protected=True).strip()
        _require(not any(ord(c) < 33 or ord(c) == 127 for c in url), 'invalid-source-url')
        parsed = urlsplit(url)
        host = parsed.hostname
        _require(parsed.scheme == 'https' and host and not parsed.fragment and
                 parsed.username is None and parsed.password is None and
                 (parsed.port is None or 1 <= parsed.port <= 65535), 'invalid-source-url')
        host = host.rstrip('.').lower()
        _require(host != 'localhost' and not host.endswith(('.localhost', '.local', '.internal')),
                 'invalid-source-url')
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            _require(bool(re.fullmatch(r'[a-z0-9.-]+', host)) and
                     not re.fullmatch(r'[0-9.x]+', host), 'invalid-source-url')
        else:
            _require(ip.is_global, 'invalid-source-url')
        return url
    except importer.Rejected:
        raise
    except (OSError, ValueError, UnicodeError):
        raise importer.Rejected('invalid-source-file') from None


def fetch_source(url_file, egress=None):
    """Fetch through the configured egress; no redirects or secret argv.

    ``egress`` is the validated ``sources.egress`` mapping; when omitted the
    ``PD_SOURCE_EGRESS`` environment value is used, and without either the
    request goes direct. The URL never appears in argv or in an error.
    """
    url = _source_url(url_file)
    try:
        route = egress_module.resolve(egress)
    except ValueError:
        raise importer.Rejected('invalid-source-egress') from None
    proxy = egress_module.curl_args(route)
    config = 'url = "' + url.replace('\\', '\\\\').replace('"', '\\"') + '"\n'
    for agent in ('clash.meta', 'v2rayN'):
        try:
            proc = subprocess.run(
                ['curl', '--disable', '--config', '-'] + proxy +
                ['--proto', '=https', '--silent', '--connect-timeout', '10', '--max-time', '45',
                 '--max-filesize', str(importer.MAX_BYTES), '--user-agent', agent,
                 '--write-out', '\n%{http_code}'], input=config, capture_output=True,
                text=True, encoding='utf-8', errors='strict', timeout=50)
        except (OSError, subprocess.SubprocessError, UnicodeError):
            raise importer.Rejected('source-fetch-failed') from None
        body, separator, status = proc.stdout.rpartition('\n')
        if proc.returncode != 0:
            raise importer.Rejected('source-fetch-failed')
        _require(separator and re.fullmatch(r'[0-9]{3}', status), 'source-fetch-failed')
        if status.startswith('2'):
            _require(len(body.encode('utf-8')) <= importer.MAX_BYTES, 'input-too-large')
            return body
        # Changing exits/UA cannot repair an explicit authorization rejection,
        # and hammering a rate limit risks making the recovery window longer.
        if status in ('401', '429'):
            raise importer.Rejected('source-auth-rejected' if status == '401'
                                    else 'source-rate-limited')
        # Never follow redirects, even on the second request.
        if status.startswith('3'):
            raise importer.Rejected('source-redirect-refused')
    raise importer.Rejected('source-http-status')


def _write_report(path, report):
    path = Path(os.path.abspath(path))
    parent = path.parent
    _require(path.suffix == '.json' and 'config' not in path.name.lower() and
             parent.resolve() == parent, 'unsafe-output-path')
    forbidden = (Path('/etc'), Path('/usr/local/etc'), Path('/data/adb'), Path('/var/lib/xray'))
    _require(not any(path == root or root in path.parents for root in forbidden), 'unsafe-output-path')
    try:
        info = parent.stat()
        _require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and
                 not info.st_mode & 0o077, 'unprotected-output-directory')
        try:
            info = path.lstat()
        except FileNotFoundError:
            pass
        else:
            _require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and
                     not info.st_mode & 0o077 and info.st_nlink == 1, 'unsafe-output-path')
        fd, temporary = tempfile.mkstemp(prefix='.subscription-', dir=parent)
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as stream:
                json.dump(report, stream, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
                stream.write('\n')
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    except importer.Rejected:
        raise
    except (OSError, ValueError, TypeError):
        raise importer.Rejected('report-write-failed') from None


def stage_source(url_file, output_report, allow_stricter_tls=False):
    """Fetch, parse and atomically stage a report; failures preserve the old one.

    Returns a non-secret summary. The private report contains nodes and hashes;
    the caller is responsible for quality thresholds and last-good promotion.
    """
    raw = fetch_source(url_file)
    report = parse(raw, allow_stricter_tls=allow_stricter_tls)
    _require(bool(report['nodes']), 'no-usable-nodes')
    report['source_sha256'] = hashlib.sha256(raw.encode('utf-8')).hexdigest()
    report['nodes_sha256'] = hashlib.sha256(json.dumps(
        report['nodes'], sort_keys=True, ensure_ascii=False, separators=(',', ':')
    ).encode('utf-8')).hexdigest()
    report['fetched_at'] = datetime.now(timezone.utc).isoformat()
    _write_report(output_report, report)
    return {key: value for key, value in report.items() if key != 'nodes'}
