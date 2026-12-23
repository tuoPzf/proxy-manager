"""Per-endpoint receipts.

A receipt is the only durable statement the controller makes about one device
in one round. It carries only bounded scores, fixed tokens and a
64-hex configuration digest, so no remote text can leak into the journal.
"""
import json
import os
import re
import tempfile

import contract
from v11.publish import valid_comparison


def build(device_id, snapshot_id, publish_status, apply_status, error=None,
          cleanup=None, published_at=None, applied_snapshot_id=None,
          config_sha256=None, status=None):
    receipt = {
        'device_id': device_id,
        'status': status or publish_status,
        'publish_status': publish_status,
        'apply_status': apply_status,
        'published_at': published_at,
        'snapshot_id': snapshot_id,
        'attempt_snapshot_id': snapshot_id,
        'applied_snapshot_id': applied_snapshot_id,
        'config_sha256': config_sha256,
        'error': error,
    }
    if cleanup:
        receipt['cleanup'] = cleanup
    return receipt


def load(path):
    path = str(path)
    if os.path.islink(path) or not os.path.isfile(path):
        raise ValueError('missing-receipt')
    with open(path, 'rb') as stream:
        data = json.loads(stream.read().decode('utf-8'))
    if not isinstance(data, dict):
        raise ValueError('invalid-receipt')
    return data


def save(out_dir, device_id, receipt):
    """Write ``<device_id>.json`` atomically inside the receipt directory."""
    fd, tmp = tempfile.mkstemp(prefix='.receipt-', dir=str(out_dir))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(receipt, stream)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, os.path.join(str(out_dir), device_id + '.json'))
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def trusted_comparison(receipt):
    """The bounded comparison attached to RECEIPT, or None when unusable.

    Only the three-key closed vocabulary with finite scores in [0, 100] whose
    decision and apply status agree may leave this module; journal rows and
    receipts never carry free-form remote data.
    """
    if not isinstance(receipt, dict) or 'comparison' not in receipt:
        return None
    comparison = receipt.get('comparison')
    if not valid_comparison(comparison, receipt.get('apply_status')):
        return None
    return comparison


def is_valid(receipt, snapshot_id, device_id):
    """A receipt counts as success only when every field agrees with this round."""
    if not isinstance(receipt, dict):
        return False
    if receipt.get('device_id') != device_id:
        return False
    if receipt.get('attempt_snapshot_id') != snapshot_id:
        return False
    if receipt.get('snapshot_id') != snapshot_id:
        return False
    if receipt.get('publish_status') != 'published':
        return False
    if receipt.get('apply_status') not in contract.ACCEPTED_APPLY:
        return False
    if receipt.get('error') is not None:
        return False
    comparison = receipt.get('comparison')
    if 'comparison' in receipt and not valid_comparison(comparison, receipt.get('apply_status')):
        return False
    # A verified keep settles the attempt, but the candidate never became active.
    retained = comparison is not None and comparison.get('decision') == 'keep'
    if receipt.get('applied_snapshot_id') != (None if retained else snapshot_id):
        return False
    digest = receipt.get('config_sha256')
    if digest is not None and (not isinstance(digest, str) or
                               not re.fullmatch(contract.SHA256_RE, digest)):
        return False
    return True


def cleanup_open(receipt):
    return receipt.get('cleanup') == 'unconfirmed'
