"""Pure subscription reconciliation; no I/O and no live configuration changes.

Reports are import_nodes.parse_subscription results, or None for fetch failure.
The caller must transactionally commit both returned objects together. Manifest
integrity failures raise ValueError with a fixed, non-sensitive reason code.
Per-source failures are reported in summary and preserve the prior source.
"""
import copy
import hashlib
import ipaddress
import json
import re

from import_nodes import FINGERPRINTS

# Full subscription admission (no truncation). The snapshot selects at most 256
# nodes; the total (which includes retained/owner nodes) leaves 50% filtering
# margin above that, and DNS keeps room for the hostnames those nodes need.
# Keep the source/entry limits aligned with the strict subscription parser.
MAX_SOURCE_NODES = 256
MAX_TOTAL_NODES = 384
MAX_RETAINED_NODES = 16
MAX_DNS_HOSTS = 128
SAFE_SKIPS = {'metadata-node', 'duplicate-node', 'unsupported-protocol', 'owner-quarantined-node'}
SOURCE_ID = re.compile(r'[a-z][a-z0-9_]{0,30}\Z')
HASH = re.compile(r'[0-9a-f]{64}\Z')


def _require(condition, code):
    if not condition:
        raise ValueError(code)


def _normalized(node):
    """Remove only the precise DNS decoration added by node-dns.jq."""
    value = copy.deepcopy(node)
    value.pop('tag', None)
    stream = value.get('streamSettings')
    if isinstance(stream, dict):
        sock = stream.get('sockopt')
        if isinstance(sock, dict) and sock.get('domainStrategy') == 'ForceIP':
            del sock['domainStrategy']
            if not sock:
                del stream['sockopt']
            if not stream:
                del value['streamSettings']
    return value


def node_hash(node):
    """Full SHA-256 binding of canonical node, excluding tag and managed DNS."""
    data = json.dumps(_normalized(node), sort_keys=True, separators=(',', ':'),
                      ensure_ascii=False, allow_nan=False)
    return hashlib.sha256(data.encode('utf-8')).hexdigest()


def apply_quarantine(report, hashes):
    """Exclude only owner-approved exact node fingerprints, retaining accounting."""
    if not isinstance(hashes, list) or len(hashes) > MAX_SOURCE_NODES or not all(
            isinstance(value, str) and HASH.fullmatch(value) for value in hashes):
        raise ValueError('invalid-owner-quarantine')
    output = copy.deepcopy(report)
    blocked = set(hashes)
    output['nodes'] = [n for n in report['nodes'] if node_hash(n) not in blocked]
    removed = len(report['nodes']) - len(output['nodes'])
    output['imported_count'] = len(output['nodes'])
    if removed:
        output['skipped'].append({'reason': 'owner-quarantined-node', 'count': removed})
    return output


def _strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, list):
        for item in value:
            yield from _strings(item)
    elif isinstance(value, dict):
        for item in value.values():
            yield from _strings(item)


def _report(report):
    if not isinstance(report, dict) or report.get('schema') != 1:
        return None, 'fetch-or-report-failed'
    nodes, skipped = report.get('nodes'), report.get('skipped')
    if not isinstance(nodes, list) or not isinstance(skipped, list):
        return None, 'invalid-report'
    if (type(report.get('imported_count')) is not int or
            report['imported_count'] != len(nodes) or
            type(report.get('input_count')) is not int or report['input_count'] < 0):
        return None, 'invalid-report'
    skip_count = 0
    for item in skipped:
        if (not isinstance(item, dict) or set(item) != {'reason', 'count'} or
                not isinstance(item['reason'], str) or type(item['count']) is not int or
                item['count'] <= 0):
            return None, 'invalid-report'
        if item['reason'] not in SAFE_SKIPS:
            return None, 'unsafe-skipped-node'
        skip_count += item['count']
    if report['input_count'] != len(nodes) + skip_count:
        return None, 'invalid-report'
    if not nodes:
        return None, 'empty-source'
    if len(nodes) > MAX_SOURCE_NODES:
        return None, 'source-limit'
    hashes = {}
    try:
        for node in nodes:
            if (not isinstance(node, dict) or
                    not isinstance(node.get('tag'), str) or not node['tag']):
                return None, 'invalid-report'
            if node.get('protocol') not in ('shadowsocks','trojan','vless','vmess'):
                return None,'unsupported-node-protocol'
            endpoints=node.get('settings',{}).get('servers',[])+node.get('settings',{}).get('vnext',[])
            if not endpoints:return None,'invalid-node-endpoint'
            for endpoint in endpoints:
                host=endpoint.get('address')
                if not isinstance(host,str):return None,'invalid-node-endpoint'
                if host.lower().rstrip('.')=='localhost' or host.lower().rstrip('.').endswith(('.localhost','.local','.internal')):
                    return None,'private-node-endpoint'
                try:
                    ip=ipaddress.ip_address(host.strip('[]'))
                    public=ip.is_global and not ip.is_multicast and not ip.is_reserved
                except ValueError:public=True  # Hostnames require the later independent DNS quorum.
                if not public:return None,'private-node-endpoint'
            digest = node_hash(node)
            if digest in hashes:
                return None, 'invalid-report'
            hashes[digest] = node
    except (ValueError, TypeError, AttributeError, RecursionError, UnicodeError):
        return None, 'invalid-report'
    return hashes, None


def _reality_base(node):
    """Canonical comparison key and client fingerprint, excluding that field only."""
    value = _normalized(node)
    stream = value.get('streamSettings')
    if value.get('protocol') != 'vless' or not isinstance(stream, dict) or stream.get('security') != 'reality':
        return None
    settings = stream.get('realitySettings')
    if not isinstance(settings, dict) or 'fingerprint' not in settings:
        return None
    fingerprint = settings.pop('fingerprint')
    key = json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False, allow_nan=False)
    return key, fingerprint


def _preserve_pinned_fingerprints(report, old, by_tag, protected_tags):
    # Count every variant, including unsupported fingerprints, before deciding
    # uniqueness. An ambiguous old or new base must never be normalized.
    old_bases, new_bases = {}, {}
    for tag in set(old) & protected_tags:
        base = _reality_base(by_tag[tag])
        if base is not None:
            old_bases.setdefault(base[0], []).append(base[1])
    for index, node in enumerate(report['nodes']):
        base = _reality_base(node)
        if base is not None:
            new_bases.setdefault(base[0], []).append((index, base[1]))
    result = copy.deepcopy(report)
    retained = 0
    for key, fingerprints in old_bases.items():
        candidates = new_bases.get(key, [])
        if len(fingerprints) != 1 or len(candidates) != 1:
            continue
        old_fp = fingerprints[0]
        index, new_fp = candidates[0]
        if (not isinstance(old_fp, str) or old_fp not in FINGERPRINTS or
                not isinstance(new_fp, str) or new_fp not in FINGERPRINTS or old_fp == new_fp):
            continue
        result['nodes'][index]['streamSettings']['realitySettings']['fingerprint'] = old_fp
        retained += 1
    return result, retained


def _reference_closure(config, outbounds, additions, removed, protected_tags):
    references = set(_strings({k: v for k, v in config.items() if k != 'outbounds'})) | protected_tags
    for node in outbounds + additions:
        if node['tag'] not in removed:
            references.update(_strings({k: v for k, v in node.items() if k != 'tag'}))
    candidates = {node['tag']: node for node in outbounds if node['tag'] in removed}
    retained = set()
    pending = list(removed & references)
    while pending:
        tag = pending.pop()
        if tag in retained:
            continue
        retained.add(tag)
        pending.extend((set(_strings({k: v for k, v in candidates[tag].items() if k != 'tag'}))
                        & removed) - retained)
    return retained


def _source_capacity(outbounds):
    """Mirror node-dns.jq's prefix, endpoints, literal and exact-name counting."""
    nodes = [n for n in outbounds if re.match(r'^(proxy-|slow-|bad-)', n['tag'])]
    names = set()
    for node in nodes:
        settings = node.get('settings', {})
        if not isinstance(settings, dict):
            continue  # DNS validation remains authoritative for malformed config.
        for field in ('vnext', 'servers'):
            endpoints = settings.get(field, [])
            if not isinstance(endpoints, list):
                continue
            for endpoint in endpoints:
                if not isinstance(endpoint, dict):
                    continue
                host = endpoint.get('address')
                if not isinstance(host, str):
                    continue
                ipv4 = re.fullmatch(r'(?:0|[1-9][0-9]{0,2})(?:\.(?:0|[1-9][0-9]{0,2})){3}', host)
                ipv4 = bool(ipv4 and all(int(x) <= 255 for x in host.split('.')))
                ipv6 = bool(re.fullmatch(r'\[?[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]+\]?', host))
                if not ipv4 and not ipv6:
                    names.add(host)
    return len(nodes), len(names)


def reconcile(config, previous_manifest, reports_by_source, allow_large_change=None, protected_tags=None,
              *, preserve_allowed_fingerprints=False, retain_referenced=False):
    """Return (new config, manifest, summary), preserving inputs and source failures.

    allow_large_change is a collection of source IDs, not a global switch.
    Missing reports and None retain prior ownership. A first run may adopt only
    an unowned legacy parser tag whose entire normalized node matches the report.
    """
    _require(isinstance(config, dict) and isinstance(config.get('outbounds'), list), 'invalid-config')
    _require(isinstance(reports_by_source, dict), 'invalid-reports')
    _require(type(preserve_allowed_fingerprints) is bool, 'invalid-opt-in')
    _require(type(retain_referenced) is bool, 'invalid-opt-in')
    _require(allow_large_change is None or isinstance(allow_large_change, (set, frozenset, list, tuple)), 'invalid-opt-in')
    _require(protected_tags is None or (isinstance(protected_tags, (set, frozenset, list, tuple))
             and all(isinstance(tag, str) for tag in protected_tags)), 'invalid-protected-tags')
    protected_tags = set(protected_tags or ())
    opt_in = set(allow_large_change or ())
    _require(all(isinstance(s, str) and SOURCE_ID.fullmatch(s) for s in opt_in), 'invalid-source-id')
    manifest = copy.deepcopy(previous_manifest or {'schema': 1, 'sources': {}})
    _require(isinstance(manifest, dict) and manifest.get('schema') == 1 and
             isinstance(manifest.get('sources'), dict), 'invalid-manifest')
    sources = manifest['sources']
    _require(all(isinstance(s, str) and SOURCE_ID.fullmatch(s) for s in set(sources) | set(reports_by_source)), 'invalid-source-id')
    newcfg = copy.deepcopy(config)
    outbounds = newcfg['outbounds']
    by_tag = {}
    for node in outbounds:
        _require(isinstance(node, dict) and isinstance(node.get('tag'), str) and node['tag'] not in by_tag, 'invalid-config')
        by_tag[node['tag']] = node
    owned = {}
    for source, entry in sources.items():
        _require(isinstance(entry, dict) and isinstance(entry.get('nodes'), dict) and
                 type(entry.get('count')) is int and entry['count'] == len(entry['nodes']), 'invalid-manifest')
        extended = 'upstream_nodes' in entry or 'retained_nodes' in entry
        if extended:
            upstream, retained_nodes = entry.get('upstream_nodes'), entry.get('retained_nodes')
            _require(isinstance(upstream, dict) and isinstance(retained_nodes, dict) and
                     not (set(upstream) & set(retained_nodes)) and
                     {**upstream, **retained_nodes} == entry['nodes'] and
                     len(upstream) <= MAX_SOURCE_NODES and len(retained_nodes) <= MAX_RETAINED_NODES,
                     'invalid-manifest')
        else:
            _require(entry['count'] <= MAX_SOURCE_NODES, 'invalid-manifest')
        for tag, digest in entry['nodes'].items():
            _require(isinstance(tag, str) and tag not in owned and tag != 'proxy' and
                     isinstance(digest, str) and HASH.fullmatch(digest) and tag in by_tag, 'invalid-manifest')
            try:
                valid = node_hash(by_tag[tag]) == digest
            except (ValueError, TypeError, RecursionError, UnicodeError):
                valid = False
            _require(valid, 'manifest-node-mismatch')
            owned[tag] = source
    _require(sum(len(entry.get('retained_nodes', {})) for entry in sources.values()) <= MAX_RETAINED_NODES,
             'invalid-manifest')
    _require(len(owned) <= MAX_TOTAL_NODES, 'total-limit')
    summary = {}
    for source in sorted(set(sources) | set(reports_by_source)):
        old = sources.get(source, {}).get('nodes', {})
        old_upstream = sources.get(source, {}).get('upstream_nodes', old)
        old_retained = sources.get(source, {}).get('retained_nodes', {})
        hashes, reason = _report(reports_by_source.get(source))
        if retain_referenced and source not in reports_by_source:
            reason = 'not-requested'
        if reason is None and len(hashes) * 2 < len(old_upstream) and source not in opt_in:
            reason = 'large-shrink'
        retained = 0
        if reason is None and preserve_allowed_fingerprints and old and protected_tags:
            transformed, retained = _preserve_pinned_fingerprints(
                reports_by_source[source], old, by_tag, protected_tags)
            # Recheck transformed hashes too, without ever accepting an unsafe raw report.
            hashes, reason = _report(transformed)
        # Preserve old tag for an identical node, including managed DNS settings.
        old_by_hash = {digest: tag for tag, digest in old.items()}
        if reason is None and len(old_by_hash) != len(old):
            reason = 'invalid-manifest'
        chosen, additions = {}, []
        resolved_collisions = 0
        reserved = set(by_tag)
        if reason is None:
            for digest in sorted(hashes):
                tag = old_by_hash.get(digest)
                if tag is None and not old:
                    # Legacy numbered tags are also eligible, but the complete
                    # normalized node must match this actual source response.
                    # A prefix alone never establishes subscription ownership.
                    matches=[existing for existing,node in by_tag.items()
                             if existing not in owned and re.match(r'^(proxy-|slow-|bad-)',existing)
                             and node_hash(node)==digest]
                    if len(matches)==1:
                        tag=matches[0]
                if tag is None:
                    tag = 'proxy-sub-' + source + '-' + digest[:16]
                    if tag in reserved:
                        if not retain_referenced:
                            reason = 'tag-collision'
                            break
                        # Preserve every existing object. Longer full-hash based
                        # names resolve ordinary owner/prefix collisions without
                        # adopting or overwriting an object we do not own.
                        prefix = 'proxy-sub-' + source + '-'
                        alternatives = [prefix + digest[:32], prefix + digest]
                        alternatives += [prefix + digest + '-' + str(i)
                                         for i in range(1, MAX_TOTAL_NODES + 2)]
                        tag = next((value for value in alternatives if value not in reserved), None)
                        if tag is None:
                            reason = 'tag-collision'
                            break
                        resolved_collisions += 1
                    node = copy.deepcopy(hashes[digest])
                    node['tag'] = tag
                    additions.append(node)
                    reserved.add(tag)
                chosen[tag] = digest
            removed = set(old) - set(chosen)
            needed = _reference_closure(newcfg, outbounds, additions, removed, protected_tags)
            if needed and not retain_referenced:
                reason = 'referenced-node'
            elif not retain_referenced and len(owned) - len(old) + len(chosen) > MAX_TOTAL_NODES:
                reason = 'total-limit'
            if reason is None and retain_referenced:
                retained_nodes = {tag: old[tag] for tag in needed}
                remaining_retained = sum(len(e.get('retained_nodes', {})) for s, e in sources.items() if s != source)
                if remaining_retained + len(retained_nodes) > MAX_RETAINED_NODES:
                    reason = 'retained-capacity'
                else:
                    candidate = [n for n in outbounds if n['tag'] not in removed - needed] + additions
                    total, hosts = _source_capacity(candidate)
                    if total > MAX_TOTAL_NODES:
                        reason = 'total-capacity'
                    elif hosts > MAX_DNS_HOSTS:
                        reason = 'dns-host-capacity'
                if reason is None:
                    removed -= needed
        if reason is not None:
            summary[source] = {'status': 'kept', 'reason': reason, 'count': len(old)}
            if retain_referenced:
                summary[source].update(upstream_count=len(old_upstream), retained_count=len(old_retained))
            continue
        outbounds[:] = [node for node in outbounds if node['tag'] not in removed]
        outbounds.extend(additions)
        for tag in removed:
            del by_tag[tag]
            del owned[tag]
        for node in additions:
            by_tag[node['tag']] = node
        for tag in chosen:
            owned[tag] = source
        upstream = chosen
        retained_nodes = retained_nodes if retain_referenced else {}
        combined = {**upstream, **retained_nodes}
        entry = {'nodes': combined, 'count': len(combined)}
        if retain_referenced or 'upstream_nodes' in sources.get(source, {}):
            entry.update(upstream_nodes=upstream, retained_nodes=retained_nodes)
        sources[source] = entry
        summary[source] = {'status': 'updated', 'count': len(combined),
                           'added': len(additions), 'removed': len(removed)}
        if retain_referenced:
            summary[source].update(upstream_count=len(upstream), retained_count=len(retained_nodes),
                                   released_retained_count=len(set(old_retained) & removed))
        if retained:
            summary[source]['retained_client_fingerprints'] = retained
        if resolved_collisions:
            summary[source]['resolved_tag_collisions'] = resolved_collisions
    return newcfg, manifest, summary
