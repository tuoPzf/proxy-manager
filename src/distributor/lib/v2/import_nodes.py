#!/usr/bin/env python3
"""Offline conversion to a NEW, private staged JSON report; never activate nodes.

Supports a deliberately small subset of Clash and share links. Unknown options
are rejected, not silently discarded. A supplied pinnedPeerCertSha256 is treated
as an explicitly approved certificate pin; certificates are never auto-fetched.
Report files contain credentials: keep them private. Diagnostics contain counts
and fixed reason codes only. Requires PyYAML for Clash input.
"""
import argparse
import base64
from collections import Counter
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from urllib.parse import parse_qsl, unquote, urlsplit
import uuid

import egress as egress_module

MAX_BYTES = 8 * 1024 * 1024
SS_CIPHERS = {'aes-128-gcm', 'aes-256-gcm', 'chacha20-ietf-poly1305'}
VMESS_CIPHERS = {'auto', 'aes-128-gcm', 'chacha20-poly1305', 'none'}
FINGERPRINTS = {'chrome', 'firefox', 'safari', 'ios', 'android', 'edge',
                'qq', 'random', 'randomized'}
META_NAME = re.compile(
    r'^\s*(?:[📊📈📉⏳⌛💰🔔：:|\s-]*)'
    r'(?:剩余流量|流量剩余|套餐到期|到期时间|有效期|订阅到期|'
    r'remain[-_ ]?flow|remaining\s+(?:traffic|data)|traffic\s+remaining|'
    r'(?:subscription\s+)?expir(?:y|es|ation))\s*(?:[:：|\s]|$)', re.I)


class Rejected(ValueError):
    """Only fixed, non-sensitive reason codes may be passed to this exception."""


def require(condition, reason='malformed-node'):
    if not condition:
        raise Rejected(reason)


def text(value, empty=False):
    require(isinstance(value, str) and (empty or bool(value)) and
            not any(ord(c) < 32 or ord(c) == 127 for c in value))
    return value


def boolean(value):
    require(isinstance(value, bool))
    return value


def keys(value, allowed):
    require(isinstance(value, dict))
    require(all(isinstance(k, str) for k in value))
    require(not set(value) - set(allowed), 'unsupported-option')


def port(value):
    require(not isinstance(value, bool) and isinstance(value, (int, str)))
    require(isinstance(value, int) or bool(re.fullmatch(r'[0-9]{1,5}', value)))
    value = int(value)
    require(1 <= value <= 65535)
    return value


def address(value):
    value = text(value)
    if value.startswith('[') and value.endswith(']'):
        value = value[1:-1]
    require('%' not in value)
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        pass
    try:
        value = value.rstrip('.').encode('idna').decode('ascii').lower()
    except UnicodeError:
        raise Rejected('malformed-node') from None
    require(len(value) <= 253 and all(
        re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label)
        for label in value.split('.')))
    return value


def identifier(value):
    value = text(value)
    require(bool(re.fullmatch(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}', value)))
    return str(uuid.UUID(value))


def b64decode(value):
    require(isinstance(value, str) and bool(value), 'malformed-base64')
    value = re.sub(r'\s+', '', value)
    require(bool(re.fullmatch(r'[A-Za-z0-9_+/=-]+', value)), 'malformed-base64')
    try:
        return base64.b64decode(value + '=' * (-len(value) % 4),
                                altchars=b'-_', validate=True).decode('utf-8')
    except (ValueError, UnicodeError):
        raise Rejected('malformed-base64') from None


def approved_pins(value):
    if isinstance(value, str):
        value = [value]
    require(isinstance(value, list) and bool(value), 'invalid-certificate-pin')
    require(all(isinstance(v, str) and re.fullmatch(r'[a-fA-F0-9]{64}', v)
                for v in value), 'invalid-certificate-pin')
    pins = {v.lower() for v in value}
    # Xray 26's field is a single hex string, not the legacy array form.
    require(len(pins) == 1, 'unsupported-certificate-pin-set')
    return pins.pop()


def stream_settings(p, protocol, server):
    network = p.get('network', 'tcp')
    require(network in ('tcp', 'ws', 'grpc'), 'unsupported-transport')
    stream = {'network': network}
    require('ws-opts' not in p or network == 'ws', 'unsupported-option')
    require('grpc-opts' not in p or network == 'grpc', 'unsupported-option')
    if network == 'ws':
        opts = p.get('ws-opts', {})
        keys(opts, {'path', 'headers'})
        path = text(opts.get('path', '/'))
        require(path.startswith('/'))
        headers = opts.get('headers', {})
        require(isinstance(headers, dict))
        normalized = {}
        for key, value in headers.items():
            require(isinstance(key, str) and bool(re.fullmatch(r'[A-Za-z0-9-]+', key)))
            require(key.lower() not in {'connection', 'upgrade', 'sec-websocket-key',
                                       'sec-websocket-version'}, 'unsupported-option')
            key = '-'.join(part.capitalize() for part in key.split('-'))
            require(key not in normalized, 'unsupported-option')
            normalized[key] = text(value)
        stream['wsSettings'] = {'path': path}
        if normalized:
            stream['wsSettings']['headers'] = normalized
    elif network == 'grpc':
        opts = p.get('grpc-opts', {})
        keys(opts, {'grpc-service-name'})
        stream['grpcSettings'] = {'serviceName': text(opts.get('grpc-service-name', ''), empty=True)}

    tls = boolean(p.get('tls', protocol == 'trojan'))
    reality = 'reality-opts' in p
    require(protocol != 'trojan' or tls, 'unsupported-security')
    require(not reality or protocol == 'vless', 'unsupported-security')
    if 'servername' in p and 'sni' in p:
        require(address(p['servername']) == address(p['sni']), 'conflicting-option')
    if reality:
        # Only RAW/TCP REALITY is supported here; do not guess transport semantics.
        require(network == 'tcp', 'unsupported-transport')
        require(not any(k in p for k in ('pinnedPeerCertSha256', 'alpn')) and
                ('skip-cert-verify' not in p or boolean(p['skip-cert-verify']) is False),
                'unsupported-option')
        opts = p['reality-opts']
        keys(opts, {'public-key', 'short-id'})
        public_key = text(opts.get('public-key'))
        require(bool(re.fullmatch(r'[A-Za-z0-9_-]{43}', public_key)), 'invalid-reality-key')
        try:
            require(len(base64.b64decode(public_key + '=', altchars=b'-_', validate=True)) == 32,
                    'invalid-reality-key')
        except ValueError:
            raise Rejected('invalid-reality-key') from None
        short_id = text(opts.get('short-id', ''), empty=True).lower()
        require(bool(re.fullmatch(r'(?:[a-f0-9]{2}){0,8}', short_id)), 'invalid-reality-short-id')
        settings = {'serverName': address(p.get('servername', p.get('sni', server))),
                    'publicKey': public_key, 'shortId': short_id,
                    'fingerprint': p.get('client-fingerprint', 'chrome')}
        require(settings['fingerprint'] in FINGERPRINTS, 'unsupported-fingerprint')
        stream.update(security='reality', realitySettings=settings)
    elif tls:
        settings = {'serverName': address(p.get('servername', p.get('sni', server)))}
        if 'pinnedPeerCertSha256' in p:
            settings['pinnedPeerCertSha256'] = approved_pins(p['pinnedPeerCertSha256'])
        if boolean(p.get('skip-cert-verify', False)):
            require('pinnedPeerCertSha256' in settings, 'unapproved-insecure-tls')
        if 'client-fingerprint' in p:
            fp = text(p['client-fingerprint'])
            require(fp in FINGERPRINTS, 'unsupported-fingerprint')
            settings['fingerprint'] = fp
        if 'alpn' in p:
            alpn = p['alpn']
            require(isinstance(alpn, list) and bool(alpn))
            require(all(isinstance(v, str) and v in ('h2', 'http/1.1') for v in alpn),
                    'unsupported-alpn')
            settings['alpn'] = alpn
        stream.update(security='tls', tlsSettings=settings)
    else:
        require(not any(k in p for k in ('servername', 'sni', 'client-fingerprint',
                                        'alpn', 'pinnedPeerCertSha256')),
                'unsupported-option')
        require(not boolean(p.get('skip-cert-verify', False)), 'unapproved-insecure-tls')
    return stream


def clash_to_outbound(p):
    require(isinstance(p, dict))
    if 'name' in p:
        require(not META_NAME.search(text(p['name'], empty=True)), 'metadata-node')
    protocol = p.get('type')
    require(isinstance(protocol, str))
    require(protocol in ('vless', 'trojan', 'ss', 'vmess'), 'unsupported-protocol')
    common = {'name', 'type', 'server', 'port', 'udp'}
    transport = {'network', 'tls', 'sni', 'servername', 'skip-cert-verify',
                 'client-fingerprint', 'alpn', 'pinnedPeerCertSha256', 'ws-opts', 'grpc-opts'}
    specific = {'vless': {'uuid', 'flow', 'reality-opts', 'cipher', 'alterId', 'encryption'},
                'trojan': {'password'}, 'ss': {'cipher', 'password'},
                'vmess': {'uuid', 'alterId', 'cipher'}}[protocol]
    keys(p, common | specific | (transport if protocol != 'ss' else set()))
    if protocol == 'vless':
        # Some Clash exporters attach neutral VMess defaults to VLESS rows.
        # Accept only the exact no-op values; never discard real encryption,
        # nonzero alter IDs, transport or certificate verification requirements.
        require(p.get('cipher', 'auto') == 'auto', 'unsupported-vless-cipher')
        aid = p.get('alterId', 0)
        require(type(aid) is int and aid == 0, 'unsupported-vless-alterid')
        require(p.get('encryption', 'none') == 'none', 'unsupported-vless-encryption')
    if 'udp' in p:
        # true is equivalent to Xray's supported UDP relay. A false-only node
        # cannot be represented without adding per-node routing policy.
        require(boolean(p['udp']), 'unsupported-option')
    server, number = address(p.get('server')), port(p.get('port'))
    if protocol == 'ss':
        cipher = text(p.get('cipher'))
        require(cipher in SS_CIPHERS, 'unsupported-ss-cipher')
        return {'protocol': 'shadowsocks', 'settings': {'servers': [
            {'address': server, 'port': number, 'method': cipher, 'password': text(p.get('password'))}]}}
    stream = stream_settings(p, protocol, server)
    if protocol == 'trojan':
        settings = {'servers': [{'address': server, 'port': number,
                                 'password': text(p.get('password'))}]}
    else:
        user = {'id': identifier(p.get('uuid'))}
        if protocol == 'vless':
            user['encryption'] = 'none'
            flow = text(p.get('flow', ''), empty=True)
            if flow:
                require(flow == 'xtls-rprx-vision' and stream['network'] == 'tcp' and
                        stream.get('security') in ('tls', 'reality'), 'unsupported-flow')
                user['flow'] = flow
        else:
            aid = p.get('alterId', 0)
            require(not isinstance(aid, bool) and aid in (0, '0'), 'unsupported-vmess-alterid')
            cipher = text(p.get('cipher', 'auto'))
            require(cipher in VMESS_CIPHERS, 'unsupported-vmess-cipher')
            user.update(alterId=0, security=cipher)
        settings = {'vnext': [{'address': server, 'port': number, 'users': [user]}]}
    return {'protocol': protocol, 'settings': settings, 'streamSettings': stream}


def query_options(query):
    result = {}
    for key, value in parse_qsl(query, keep_blank_values=True, strict_parsing=True,
                                encoding='utf-8', errors='strict'):
        require(key not in result, 'duplicate-option')
        result[key] = value
    return result


def query_bool(value):
    require(value in ('true', 'false', '1', '0'))
    return value in ('true', '1')


def ss_link(line):
    # Remove fragment BEFORE interpreting the port or decoding legacy base64.
    body, _, fragment = line[5:].partition('#')
    body, _, query = body.partition('?')
    require(not query, 'unsupported-option')  # Includes SIP002 plugins.
    if '@' in body:
        credentials, endpoint = body.rsplit('@', 1)
        credentials = unquote(credentials, errors='strict')
        if ':' not in credentials:
            credentials = b64decode(credentials)
    else:
        decoded = b64decode(unquote(body, errors='strict'))
        require('@' in decoded)
        credentials, endpoint = decoded.rsplit('@', 1)
    require(':' in credentials)
    method, password = credentials.split(':', 1)
    parsed = urlsplit('ss://' + endpoint)
    require(parsed.username is None and not parsed.query and not parsed.fragment and
            parsed.path in ('', '/'))
    return {'type': 'ss', 'name': unquote(fragment, errors='strict'), 'cipher': method,
            'password': password, 'server': parsed.hostname, 'port': parsed.port}


def vmess_link(line):
    encoded, _, fragment = line[8:].partition('#')
    value = json.loads(b64decode(encoded))
    keys(value, {'v', 'ps', 'add', 'port', 'id', 'aid', 'scy', 'net', 'type',
                 'host', 'path', 'tls', 'sni', 'alpn', 'fp'})
    require(value.get('v', '2') in ('2', 2), 'unsupported-vmess-version')
    require(value.get('type', 'none') in ('none', ''), 'unsupported-option')
    network = value.get('net', 'tcp')
    tls = value.get('tls', '')
    require(tls in ('', 'tls'), 'unsupported-security')
    p = {'type': 'vmess', 'name': value.get('ps', unquote(fragment, errors='strict')),
         'server': value.get('add'), 'port': value.get('port'), 'uuid': value.get('id'),
         'alterId': value.get('aid', 0), 'cipher': value.get('scy', 'auto'),
         'network': network, 'tls': tls == 'tls'}
    if network == 'ws':
        p['ws-opts'] = {'path': value.get('path') or '/'}
        if value.get('host'):
            p['ws-opts']['headers'] = {'Host': value['host']}
    elif network == 'grpc':
        require(not value.get('host'), 'unsupported-option')
        p['grpc-opts'] = {'grpc-service-name': value.get('path', '')}
    else:
        require(not value.get('host') and not value.get('path'), 'unsupported-option')
    for source, target in (('sni', 'servername'), ('fp', 'client-fingerprint')):
        if value.get(source):
            p[target] = value[source]
    if value.get('alpn'):
        p['alpn'] = text(value['alpn']).split(',')
    return p


def parse_link(line):
    require(isinstance(line, str) and not re.search(r'%(?![0-9a-fA-F]{2})', line),
            'malformed-link')
    if line.startswith('ss://'):
        return ss_link(line)
    if line.startswith('vmess://'):
        return vmess_link(line)
    parsed = urlsplit(line)
    require(parsed.scheme in ('vless', 'trojan'), 'unsupported-protocol')
    require(parsed.path in ('', '/') and '@' in parsed.netloc, 'malformed-link')
    q = query_options(parsed.query)
    allowed = {'type', 'security', 'sni', 'fp', 'alpn', 'host', 'path', 'serviceName',
               'mode', 'headerType', 'allowInsecure', 'insecure', 'skip-cert-verify',
               'pinnedPeerCertSha256'}
    if parsed.scheme == 'vless':
        allowed |= {'encryption', 'flow', 'pbk', 'sid'}
    keys(q, allowed)
    network = q.get('type', 'tcp')
    security = q.get('security', 'tls' if parsed.scheme == 'trojan' else 'none')
    require(security in ('none', 'tls', 'reality'), 'unsupported-security')
    require(parsed.scheme != 'trojan' or security == 'tls', 'unsupported-security')
    user = unquote(parsed.netloc.rsplit('@', 1)[0], errors='strict')
    p = {'type': parsed.scheme, 'name': unquote(parsed.fragment, errors='strict'),
         'server': parsed.hostname, 'port': parsed.port, 'network': network,
         'tls': security != 'none',
         ('uuid' if parsed.scheme == 'vless' else 'password'): user}
    if parsed.scheme == 'vless':
        require(q.get('encryption', 'none') == 'none', 'unsupported-encryption')
        if 'flow' in q:
            p['flow'] = q['flow']
    require('headerType' not in q or (network == 'tcp' and q['headerType'] == 'none'),
            'unsupported-option')
    if network == 'ws':
        p['ws-opts'] = {'path': q.get('path', '/')}
        if 'host' in q:
            p['ws-opts']['headers'] = {'Host': q['host']}
    else:
        require(not any(k in q for k in ('host', 'path')), 'unsupported-option')
    if network == 'grpc':
        require(q.get('mode', 'gun') == 'gun', 'unsupported-option')
        p['grpc-opts'] = {'grpc-service-name': q.get('serviceName', '')}
    else:
        require(not any(k in q for k in ('mode', 'serviceName')), 'unsupported-option')
    if security == 'reality':
        p['reality-opts'] = {'public-key': q.get('pbk'), 'short-id': q.get('sid', '')}
    else:
        require(not any(k in q for k in ('pbk', 'sid')), 'unsupported-option')
    for source, target in (('sni', 'servername'), ('fp', 'client-fingerprint')):
        if source in q:
            p[target] = q[source]
    if 'alpn' in q:
        p['alpn'] = q['alpn'].split(',')
    insecure = [query_bool(q[k]) for k in ('allowInsecure', 'insecure', 'skip-cert-verify') if k in q]
    require(len(insecure) <= 1, 'conflicting-option')
    if insecure:
        p['skip-cert-verify'] = insecure[0]
    if 'pinnedPeerCertSha256' in q:
        p['pinnedPeerCertSha256'] = q['pinnedPeerCertSha256'].split(',')
    return p


def canonical(outbound):
    return json.dumps({k: v for k, v in outbound.items() if k != 'tag'},
                      sort_keys=True, separators=(',', ':'), ensure_ascii=False)


def parse_subscription(raw):
    """Return a staged report without logging source text, names or credentials."""
    require(isinstance(raw, str) and len(raw.encode('utf-8')) <= MAX_BYTES, 'input-too-large')
    raw = raw.lstrip('\ufeff').strip()
    require(bool(raw), 'empty-input')
    try:
        import yaml
    except ImportError:
        raise Rejected('missing-pyyaml') from None
    class UniqueLoader(yaml.SafeLoader):
        def construct_mapping(self, node, deep=False):
            # Duplicate keys can hide a security or transport option. Do not let
            # safe_load's usual last-value-wins behavior make that decision.
            self.flatten_mapping(node)
            result = {}
            for key_node, value_node in node.value:
                key = self.construct_object(key_node, deep=deep)
                require(isinstance(key, str), 'invalid-yaml-key')
                require(key not in result, 'duplicate-yaml-key')
                result[key] = self.construct_object(value_node, deep=deep)
            return result

    try:
        document = yaml.load(raw, Loader=UniqueLoader)
    except (yaml.YAMLError, RecursionError):
        document = None
    if isinstance(document, dict):
        require(isinstance(document.get('proxies'), list), 'invalid-clash-document')
        entries, kind = document['proxies'], 'clash'
    else:
        require(not isinstance(document, list), 'invalid-clash-document')
        # YAML scalars are common for single links and base64 subscriptions.
        # YAML folds unquoted multiline scalars into one line. Preserve original
        # line boundaries for ordinary link lists before using a decoded scalar.
        source = raw if re.search(r'^[a-zA-Z][a-zA-Z0-9+.-]*://', raw, re.M) else (
            document if isinstance(document, str) else raw)
        kind = 'links'
        if not re.search(r'^[a-zA-Z][a-zA-Z0-9+.-]*://', source, re.M):
            source = b64decode(source)
            kind = 'base64-links'
        entries = [line.strip() for line in source.splitlines()
                   if line.strip() and not line.lstrip().startswith('#')]
    skipped, nodes = Counter(), {}
    for entry in entries:
        try:
            p = entry if kind == 'clash' else parse_link(entry)
            outbound = clash_to_outbound(p)
            data = canonical(outbound)
            tag = 'proxy-' + hashlib.sha256(data.encode('utf-8')).hexdigest()[:16]
            if tag in nodes:
                require(canonical(nodes[tag]) == data, 'tag-collision')
                skipped['duplicate-node'] += 1
                continue
            outbound['tag'] = tag
            nodes[tag] = outbound
        except Rejected as exc:
            skipped[str(exc)] += 1
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
            skipped['malformed-node'] += 1
    return {'schema': 1, 'format': kind, 'input_count': len(entries),
            'imported_count': len(nodes), 'nodes': [nodes[k] for k in sorted(nodes)],
            'skipped': [{'reason': reason, 'count': count}
                        for reason, count in sorted(skipped.items())]}


def read_file(path, protected=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode), 'invalid-input-file')
        if protected:
            require(info.st_uid == os.getuid() and not info.st_mode & 0o077,
                    'unprotected-source-file')
        require(info.st_size <= MAX_BYTES, 'input-too-large')
        data = stream.read(MAX_BYTES + 1)
        require(len(data) <= MAX_BYTES, 'input-too-large')
        return data.decode('utf-8')


def fetch_source(path, egress=None):
    url = read_file(path, protected=True).strip()
    require(not any(ord(c) < 33 or ord(c) == 127 for c in url), 'invalid-source-url')
    parsed = urlsplit(url)
    require(parsed.scheme == 'https' and parsed.hostname and not parsed.fragment and
            parsed.username is None and parsed.password is None, 'invalid-source-url')
    # Keep URL tokens out of process arguments and errors. The route comes from
    # the configuration or PD_SOURCE_EGRESS; curlrc and every proxy variable are
    # ignored so nothing silently redirects the request.
    try:
        proxy = egress_module.curl_args(egress_module.resolve(egress))
    except ValueError:
        raise Rejected('invalid-source-egress') from None
    config = 'url = "' + url.replace('\\', '\\\\').replace('"', '\\"') + '"\n'
    try:
        proc = subprocess.run([
            'curl', '--disable', '--config', '-'] + proxy + [
            '--proto', '=https', '--proto-redir', '=https', '--location', '--fail',
            '--silent', '--show-error', '--connect-timeout', '10', '--max-time', '45',
            '--max-filesize', str(MAX_BYTES), '--user-agent', 'clash.meta',
            '--write-out', '\n%{http_code}'],
            input=config, capture_output=True, text=True, encoding='utf-8',
            errors='strict', timeout=55)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        raise Rejected('source-fetch-failed') from None
    require(proc.returncode == 0, 'source-fetch-failed')
    body, separator, status = proc.stdout.rpartition('\n')
    require(separator and re.fullmatch(r'2[0-9]{2}', status), 'source-http-status')
    require(len(body.encode('utf-8')) <= MAX_BYTES, 'input-too-large')
    return body


def write_report(path, report):
    path = Path(path)
    # New files only: never overwrite a config, an existing report or a symlink.
    # Reject known live configuration trees even if a target does not yet exist.
    resolved = path.resolve()
    forbidden = ('/etc', '/usr/local/etc', '/data/adb', '/var/lib/xray')
    require(path.suffix == '.json' and path.name != 'config.json' and
            not any(resolved == Path(root) or Path(root) in resolved.parents
                    for root in forbidden), 'unsafe-output-path')
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as stream:
        json.dump(report, stream, ensure_ascii=False, indent=2)
        stream.write('\n')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--file', help='local Clash YAML or share-link file')
    source.add_argument('--source-file', help='private owner-only text file containing one HTTPS URL')
    parser.add_argument('--output', required=True, help='NEW staged .json report (mode 0600)')
    args = parser.parse_args(argv)
    try:
        raw = read_file(args.file) if args.file else fetch_source(args.source_file)
        report = parse_subscription(raw)
        write_report(args.output, report)
    except Rejected as exc:
        print('Import failed: ' + str(exc), file=sys.stderr)
        return 2
    except (OSError, ValueError, TypeError, RecursionError):
        print('Import failed: input/output error', file=sys.stderr)
        return 2
    print(json.dumps({'imported_count': report['imported_count'], 'skipped': report['skipped']}))
    return 0 if report['nodes'] else 1


if __name__ == '__main__':
    sys.exit(main())
