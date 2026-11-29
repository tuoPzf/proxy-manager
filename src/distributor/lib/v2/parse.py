"""Pure subscription payload parsing for the fetch stage.

The payload arrives from :mod:`subscription_fetch`; the report is the shape
:mod:`subscription_nodes` validates. The bounded-shadowsocks source type keeps
its selection rule (preferred hashes first, then a rotating window of the
remaining candidates) so an operator can cap a large source without letting the
choice drift between runs.

Nothing here reads a file, opens a socket or touches a device: the distributor
only parses what it fetched.
"""
import time

import import_nodes
import subscription_fetch
import subscription_nodes


def parse_source_payload(raw, settings):
    """Parse one fetched payload with the bounds the source asks for."""
    if settings.get('filter') != 'ss_bounded':
        return subscription_fetch.parse(raw,
                                        allow_stricter_tls=settings.get('enforce_verified_tls', False))
    parsed = import_nodes.parse_subscription(raw)
    candidates = [o for o in parsed['nodes'] if o['protocol'] == 'shadowsocks']
    bound = settings.get('max_nodes', 8)
    if type(bound) is not int or not 1 <= bound <= 8:
        raise RuntimeError('invalid-ss-bound')
    preferred = set(settings.get('preferred_hashes', []))
    candidates.sort(key=lambda n: (subscription_nodes.node_hash(n) not in preferred, n['tag']))
    keep = [n for n in candidates if subscription_nodes.node_hash(n) in preferred][:bound]
    remaining = [n for n in candidates if subscription_nodes.node_hash(n) not in preferred]
    rotation = int(time.time() // 28800)
    origin = settings.get('rotation_origin', 0)
    if type(origin) is not int or origin < 0:
        raise RuntimeError('invalid-ss-rotation-origin')
    if remaining:
        offset = ((rotation - origin) * max(1, bound - len(keep))) % len(remaining)
        remaining = remaining[offset:] + remaining[:offset]
    nodes = keep + remaining[:bound - len(keep)]
    if not nodes:
        raise RuntimeError('no-ss-nodes')
    return {'schema': 1, 'format': 'bounded-ss', 'input_count': len(nodes),
            'imported_count': len(nodes), 'nodes': nodes, 'skipped': [],
            'upstream_ss_count': len(candidates), 'selection_limit': bound,
            'selection_epoch': rotation}
