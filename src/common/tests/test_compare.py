#!/usr/bin/env python3
"""Offline synthetic comparison, receipt, journal and publish-contract tests."""
import copy
import hashlib
import json
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

COMMON = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(COMMON.parent / 'distributor' / 'lib'))
sys.path.insert(1, str(COMMON.parent / 'distributor' / 'lib' / 'v2'))
import config as config_module
import controller
import receipt
import subscription_fetch as fetch
import subscription_nodes as sync
from v11 import distribute

# Use the very module object distribute imports so exception classes and
# monkeypatches line up regardless of whether lib/v11 is also on sys.path.
publish = distribute.v11publish

SNAP = 'v1-123456789abc'
ATTEMPT = '11111111-1111-4111-8111-111111111111'
DIGEST = 'sha256:' + 'a' * 64
LOCAL = 'sha256:' + 'b' * 64
GEN = '0123456789abcdef'
APPLY = {'candidate': 75, 'current': 25, 'decision': 'apply'}
KEEP = {'candidate': 25, 'current': 25, 'decision': 'keep'}
LOWER = {'candidate': 20, 'current': 25, 'decision': 'keep'}


def jq(script, value, **args):
    command = ['jq', '-e']
    for key, val in args.items():
        if key == 'phase':
            command += ['--arg', key, val]
        else:
            command += ['--argjson', key, json.dumps([val])]
    command += ['-f', str(COMMON / 'core' / script)]
    result = subprocess.run(command, input=json.dumps(value), text=True, capture_output=True)
    if result.returncode:
        raise ValueError(result.stderr.strip())
    return json.loads(result.stdout)


def node(tag, address):
    return {'tag': tag, 'source_id': 'synthetic', 'outbound': {
        'tag': tag, 'protocol': 'socks', 'settings': {'servers': [{'address': address, 'port': 1234}]}}}


def snapshot_document(count):
    """A schema-valid snapshot with COUNT distinct nodes and content hash."""
    nodes = []
    for index in range(count):
        outbound = {'tag': 'n%03d' % index, 'protocol': 'socks',
                    'settings': {'servers': [
                        {'address': '10.0.%d.%d' % (index // 256, index % 256),
                         'port': 1234}]}}
        canonical = json.dumps(outbound, sort_keys=True, separators=(',', ':'))
        nodes.append({'tag': 'n%03d' % index, 'source_id': 's',
                      'digest': hashlib.sha256(canonical.encode('utf-8')).hexdigest(),
                      'retained': True, 'outbound': outbound})
    content = {'schema_version': 1, 'nodes': [
        {key: item[key] for key in ('tag', 'source_id', 'digest', 'retained')}
        for item in nodes]}
    digest = hashlib.sha256(json.dumps(
        content, sort_keys=True, separators=(',', ':')).encode('utf-8')).hexdigest()[:12]
    return {'schema_version': 1, 'version': 1, 'content_hash': digest,
            'snapshot_id': 'v1-' + digest, 'generated_at': '2026-12-01T00:00:00Z',
            'nodes': nodes}


def rows(plan, **changes):
    result = []
    for entry in plan['snapshot']['nodes']:
        row = {'tag': entry['tag'], 'measured': True, 'eligible': True,
               'reliability': 1, 'rtt': 0.5, 'speed': 1048576,
               'country': 'US', 'sites': {'site': True}}
        row.update(changes.get(entry['tag'], {}))
        result.append(row)
    return result


def device_receipt(**over):
    value = {
        'schema': 1, 'attempt': ATTEMPT, 'device_id': 'dev1', 'snapshot_id': SNAP,
        'result': 'skipped', 'error': None, 'gen': GEN,
        'bundle_digest': DIGEST, 'local_inputs_digest': LOCAL,
        'stage': 'score-not-higher', 'at': '2026-12-01T00:00:00Z',
        'comparison': copy.deepcopy(KEEP),
    }
    for key, item in over.items():
        if item is _DROP:
            value.pop(key, None)
        else:
            value[key] = item
    return value


def pending(**over):
    value = {'schema': 1, 'device_id': 'dev1', 'attempt': ATTEMPT,
             'snapshot_id': SNAP, 'bundle_digest': DIGEST}
    value.update(over)
    return value


def ctrl_receipt(publish_status='published', apply_status='skipped', error=None,
                 applied_snapshot_id=None, comparison=None, **over):
    value = receipt.build('dev1', SNAP, publish_status, apply_status, error=error,
                          published_at='2026-12-01T00:00:00Z',
                          applied_snapshot_id=applied_snapshot_id)
    if comparison is not None:
        value['comparison'] = copy.deepcopy(comparison)
    value.update(over)
    return value


_DROP = object()


class StaticTransport:
    """A transport whose ssh() returns one fixed receipt payload."""

    def __init__(self, payload):
        self.payload = payload

    def ssh(self, _command):
        data = (json.dumps(self.payload) + '\n').encode('utf-8')
        return SimpleNamespace(returncode=0, stdout=data, stderr=b'', timed_out=False)


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        self.snapshot = {'nodes': [node('new', 'new.invalid')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 1}, 'pools': []}
        self.device = {'health_port': 19080, 'pool_relays': {}}
        self.active = {'outbounds': [], 'routing': {'rules': [], 'balancers': []}}

    def prepare(self, active='current'):
        return jq('compare.jq', None, phase='prepare', snapshot=self.snapshot,
                  active=self.active if active == 'current' else active, rules=self.rules, device=self.device)

    def decide(self, plan, measurements):
        return jq('compare.jq', None, phase='decide', plan=plan, measurements=measurements)

    def build(self, decision):
        return jq('build.jq', self.active, snapshot=self.snapshot,
                  measurements=decision['measurements'], rules=self.rules,
                  devices={'devices': [self.device]})

    def active_with(self, outbound, tag='auto', selector=('pm-auto-0',)):
        return {'outbounds': [outbound],
                'routing': {'rules': [], 'balancers': [
                    {'tag': tag, 'selector': list(selector)}]}}

    def test_first_install_and_build(self):
        plan = self.prepare(active=None)
        decision = self.decide(plan, rows(plan))
        self.assertEqual(decision['comparison']['decision'], 'apply')
        self.assertEqual(decision['comparison']['current'], 0)
        config = self.build(decision)
        self.assertEqual(config['routing']['balancers'][0]['selector'], ['pm-auto-0'])

    def test_zero_without_baseline_is_not_success(self):
        plan = self.prepare(active=None)
        failed = rows(plan)
        failed[0].update(eligible=False, reliability=0, speed=None, rtt=None)
        with self.assertRaisesRegex(ValueError, 'no usable initial snapshot'):
            self.decide(plan, failed)

    def test_first_install_can_never_keep(self):
        plan = self.prepare(active=None)
        weak = rows(plan, **{plan['snapshot']['nodes'][0]['tag']: {
            'reliability': 0, 'rtt': 100, 'speed': 1}})
        result = self.decide(plan, weak)
        self.assertEqual(result['comparison']['current'], 0)
        self.assertEqual(result['comparison']['decision'], 'apply')
        self.assertGreater(result['comparison']['candidate'], 0)
        # A tie at zero is not a usable first install either.
        failed = rows(plan)
        failed[0].update(eligible=False, reliability=0, rtt=None, speed=None)
        with self.assertRaisesRegex(ValueError, 'no usable initial snapshot'):
            self.decide(plan, failed)
        # An active config whose pool has no old members fails closed.
        self.active = self.active_with(node('pm-auto-0', 'old.invalid')['outbound'])
        self.active['routing']['balancers'] = []
        with self.assertRaisesRegex(ValueError, 'missing active pool'):
            self.prepare()

    def test_comparison_shape_boundary_and_keep(self):
        old = node('pm-auto-0', 'old.invalid')['outbound']
        self.active = self.active_with(old)
        plan = self.prepare()
        old_id = plan['pools'][0]['old'][0]
        new_id = plan['pools'][0]['new'][0]['path']
        result = self.decide(plan, rows(plan, **{
            new_id: {'reliability': 1.0}, old_id: {'reliability': 0.999999}}))
        comparison = result['comparison']
        self.assertEqual(set(comparison), {'candidate', 'current', 'decision'})
        self.assertGreater(comparison['candidate'], comparison['current'])
        self.assertEqual(comparison['decision'], 'apply')
        for name, values in (('tie', {'reliability': 1.0}),
                             ('lower', {'reliability': 0.5})):
            result = self.decide(plan, rows(plan, **{
                new_id: {'reliability': 0.5 if name == 'lower' else 1.0},
                old_id: {'reliability': 1.0}}))
            comparison = result['comparison']
            self.assertLessEqual(comparison['candidate'], comparison['current'])
            self.assertEqual(comparison['decision'], 'keep', name)

    def test_score_weights_are_stable_and_bounded(self):
        plan = self.prepare(active=None)
        tag = plan['snapshot']['nodes'][0]['tag']
        zero = rows(plan, **{tag: {'reliability': 0, 'rtt': 0.5, 'speed': 1048576}})
        one = rows(plan, **{tag: {'reliability': 1, 'rtt': 0.5, 'speed': 1048576}})
        low = self.decide(plan, zero)['comparison']['candidate']
        high = self.decide(plan, one)['comparison']['candidate']
        self.assertAlmostEqual(low, 20.0)
        self.assertAlmostEqual(high, 80.0)
        self.assertAlmostEqual(high - low, 60.0)
        self.assertGreaterEqual(low, 0)
        self.assertLessEqual(high, 100)

    def test_incomplete_and_legacy_rows_rejected(self):
        plan = self.prepare(active=None)
        missing = rows(plan)
        missing[0]['measured'] = False
        with self.assertRaisesRegex(ValueError, 'incomplete comparison'):
            self.decide(plan, missing)
        legacy = rows(plan)
        legacy[0].pop('measured')
        with self.assertRaisesRegex(ValueError, 'incomplete comparison'):
            self.decide(plan, legacy)
        for change in ({'eligible': True, 'rtt': 0},
                       {'eligible': True, 'speed': 0},
                       {'reliability': 1.5},
                       {'reliability': -0.1}):
            broken = rows(plan, **{plan['snapshot']['nodes'][0]['tag']: change})
            with self.assertRaisesRegex(ValueError, 'incomplete comparison'):
                self.decide(plan, broken)

    def test_dns_change_prevents_sharing(self):
        plan = self.prepare(active=None)
        self.active = self.build(self.decide(plan, rows(plan)))
        self.device['dns'] = {'servers': ['dns.invalid']}
        plan = self.prepare()
        paths = plan['snapshot']['nodes']
        self.assertEqual([p['probe_dns'] for p in paths], [self.device['dns'], {}])

    def test_fallback_uses_actual_auto_path(self):
        self.rules['pools'] = [{'name': 'site', 'take': 1, 'filter': 'site',
                                'match': {'allow_source_ids': ['another']},
                                'domains': ['example.invalid'], 'empty_policy': 'fallback'}]
        plan = self.prepare(active=None)
        self.active = self.build(self.decide(plan, rows(plan)))
        plan = self.prepare()
        self.assertEqual(plan['pools'][1]['old'], plan['pools'][0]['old'])
        self.assertEqual(self.decide(plan, rows(plan))['comparison']['decision'], 'keep')

    def test_same_path_retested_once_and_tie_keeps(self):
        old = copy.deepcopy(self.snapshot['nodes'][0]['outbound'])
        old['tag'] = 'pm-auto-0'
        self.active = self.active_with(old)
        plan = self.prepare()
        self.assertEqual(len(plan['snapshot']['nodes']), 1)
        self.assertEqual(plan['pools'][0]['old'][0], plan['pools'][0]['new'][0]['path'])
        result = self.decide(plan, rows(plan))
        self.assertEqual(result['comparison']['decision'], 'keep')
        self.assertEqual(result['comparison']['current'], result['comparison']['candidate'])

    def test_removed_old_node_is_retested_and_can_win_or_lose(self):
        old = node('pm-auto-0', 'old.invalid')['outbound']
        self.active = self.active_with(old)
        plan = self.prepare()
        self.assertEqual(len(plan['snapshot']['nodes']), 2)
        old_id = plan['pools'][0]['old'][0]
        new_id = plan['pools'][0]['new'][0]['path']
        self.assertNotEqual(old_id, new_id)
        # The removed old member is retested and can still keep the device.
        kept = self.decide(plan, rows(plan, **{new_id: {'reliability': 0.1}}))
        self.assertEqual(kept['comparison']['decision'], 'keep')
        self.assertGreater(kept['comparison']['current'], kept['comparison']['candidate'])
        # When the candidate is strictly better, only the candidate row is
        # emitted for materialisation.
        applied = self.decide(plan, rows(plan, **{old_id: {'reliability': 0.1}}))
        self.assertEqual(applied['comparison']['decision'], 'apply')
        self.assertEqual([row['tag'] for row in applied['measurements']], ['new'])
        self.assertEqual(applied['measurements'][0]['selected']['auto'][0]['tag'], 'new')

    def test_site_relay_paths_retested_and_built(self):
        self.rules['pools'] = [{'name': 'site', 'take': 1, 'filter': 'site',
                                'match': {'countries': ['US']}, 'domains': ['example.invalid'],
                                'empty_policy': 'block'}]
        self.device['pool_relays'] = {'site': {'enabled': True, 'relay': {
            'host': 'relay.invalid', 'port': 443, 'protocol': 'shadowsocks',
            'method': 'synthetic', 'password': 'synthetic', 'network': 'tcp'}}}
        plan = self.prepare(active=None)
        self.assertEqual(len(plan['snapshot']['nodes']), 2)
        result = self.decide(plan, rows(plan))
        config = self.build(result)
        outs = {o['tag']: o for o in config['outbounds']}
        self.assertEqual(outs['pm-site-0']['streamSettings']['sockopt']['dialerProxy'], 'pm--hop-site-0')
        self.assertTrue(any(r.get('ruleTag') == 'pm:relay-udp:site' for r in config['routing']['rules']))
        # The built generation becomes the baseline: old paths are re-derived
        # (including the relay hop/landing) and dedupe onto the same probes.
        self.active = config
        again = self.prepare()
        self.assertEqual(len(again['snapshot']['nodes']), 2)
        self.assertEqual(again['pools'][0]['old'][0], again['pools'][0]['new'][0]['path'])
        self.assertEqual(again['pools'][1]['old'][0], again['pools'][1]['new'][0]['path'])
        self.assertEqual(self.decide(again, rows(again))['comparison']['decision'], 'keep')

    def test_pool_scores_are_equally_weighted(self):
        self.rules['pools'] = [{'name': 'site', 'take': 1, 'filter': 'site',
                                'match': {}, 'domains': ['example.invalid'], 'empty_policy': 'block'}]
        plan = self.prepare(active=None)
        sample = rows(plan)
        sample[0]['sites']['site'] = False
        result = self.decide(plan, sample)
        self.assertAlmostEqual(result['comparison']['candidate'], (60 + 12.5 + 7.5) / 2)

    def test_build_uses_per_pool_selected_rows(self):
        self.snapshot = {'nodes': [node('a', 'a.invalid'), node('b', 'b.invalid')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 2},
                      'pools': [{'name': 'site', 'take': 1, 'filter': 'site',
                                 'match': {}, 'domains': ['example.invalid'],
                                 'empty_policy': 'block'}]}
        plan = self.prepare(active=None)
        # plan nodes are probe ids; map through the plan's pool entries.
        new_paths = {entry['tag']: entry['path'] for entry in plan['pools'][0]['new']}
        sample = rows(plan)
        by_tag = {row['tag']: row for row in sample}
        by_tag[new_paths['a']].update(reliability=1)
        by_tag[new_paths['b']].update(reliability=0.5, sites={'site': True})
        by_tag[new_paths['a']]['sites']['site'] = False
        result = self.decide(plan, sample)
        self.assertEqual(result['comparison']['decision'], 'apply')
        config = self.build(result)
        outs = {o['tag']: o for o in config['outbounds']}
        self.assertEqual(outs['pm-site-0']['settings']['servers'][0]['address'], 'b.invalid')
        balancers = {b['tag']: b for b in config['routing']['balancers']}
        self.assertEqual(balancers['auto']['selector'], ['pm-auto-0', 'pm-auto-1'])
        self.assertEqual(balancers['site']['selector'], ['pm-site-0'])

    def test_same_tag_different_relay_uses_pool_own_measurement(self):
        def relay(host):
            return {'host': host, 'port': 443, 'protocol': 'shadowsocks',
                    'method': 'synthetic', 'password': 'synthetic',
                    'network': 'tcp'}

        self.snapshot = {'nodes': [node('a', 'a.invalid')]}
        self.rules = {
            'default_pool': {'name': 'auto', 'take': 1},
            'pools': [{'name': 'site', 'take': 1, 'filter': 'site',
                       'match': {'countries': ['DE'], 'allow_source_ids': None,
                                 'exclude_tags': []},
                       'domains': ['domain:example.invalid'],
                       'empty_policy': 'block'}]}
        self.device['pool_relays'] = {
            'auto': {'enabled': True, 'relay': relay('relay-auto.invalid')},
            'site': {'enabled': True, 'relay': relay('relay-site.invalid')}}
        plan = self.prepare(active=None)
        auto_path = plan['pools'][0]['new'][0]['path']
        site_path = plan['pools'][1]['new'][0]['path']
        self.assertNotEqual(auto_path, site_path)
        sample = rows(plan)
        for row in sample:
            if row['tag'] == auto_path:
                # The auto leg says the site is unreachable and reports US.
                row.update(country='US', sites={'site': False}, reliability=1.0)
            elif row['tag'] == site_path:
                # The site relay leg reaches the site from DE for the same tag.
                row.update(country='DE', sites={'site': True}, reliability=0.2)
        decision = self.decide(plan, sample)
        selected = decision['measurements'][0]['selected']
        self.assertEqual([row['tag'] for row in selected['auto']], ['a'])
        self.assertEqual([row['tag'] for row in selected['site']], ['a'])
        self.assertFalse(selected['auto'][0]['sites']['site'])
        self.assertTrue(selected['site'][0]['sites']['site'])
        self.assertEqual(selected['site'][0]['country'], 'DE')
        config = self.build(decision)
        balancers = {item['tag']: item for item in config['routing']['balancers']}
        self.assertEqual(balancers['site']['selector'], ['pm-site-0'])
        outs = {item['tag']: item for item in config['outbounds']}
        self.assertEqual(
            outs['pm-site-0']['settings']['servers'][0]['address'],
            'relay-site.invalid')
        self.assertEqual(
            outs['pm--hop-site-0']['settings']['servers'][0]['address'],
            'a.invalid')

        # Opposite direction, executed against every shipped build.jq copy:
        # the auto row for tag a passes the site filter, while the site pool's
        # own row for the same tag fails it. The pool must not borrow the auto
        # row and become populated.
        auto_row = {'tag': 'a', 'measured': True, 'eligible': True,
                    'score': 90, 'country': 'DE', 'sites': {'site': True}}
        cases = [
            {'tag': 'a', 'measured': True, 'eligible': True,
             'score': 60, 'country': 'US', 'sites': {'site': True}},
            {'tag': 'a', 'measured': True, 'eligible': True,
             'score': 60, 'country': 'DE', 'sites': {'site': False}},
        ]
        copies = [COMMON / 'core' / 'build.jq',
                  COMMON.parent / 'linux' / 'core' / 'build.jq',
                  COMMON.parent / 'android' / 'core' / 'build.jq',
                  COMMON.parent / 'windows' / 'lib' / 'jq' / 'build.jq']
        for own_row in cases:
            measurement = dict(auto_row)
            measurement['selected'] = {
                'auto': [dict(auto_row)], 'site': [dict(own_row)]}
            with tempfile.TemporaryDirectory() as folder:
                work = Path(folder)
                docs = {
                    'snapshot': self.snapshot,
                    'measurements': [measurement],
                    'rules': self.rules,
                    'devices': {'devices': [self.device]},
                }
                for program in copies:
                    command = ['jq', '-e']
                    for name, value in docs.items():
                        path = work / (name + '.json')
                        path.write_text(json.dumps(value, separators=(',', ':')))
                        command += ['--slurpfile', name, str(path)]
                    command += ['-f', str(program)]
                    result = subprocess.run(command, input=json.dumps(self.active),
                                            text=True, capture_output=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    built = json.loads(result.stdout)
                    balancers = {item['tag']: item
                                 for item in built['routing']['balancers']}
                    self.assertNotIn('site', balancers, str(own_row))
                    rules = {rule.get('ruleTag'): rule
                             for rule in built['routing']['rules']}
                    self.assertEqual(
                        rules['pm:site:site']['outboundTag'],
                        'pm-site-blocked')

    def test_incomplete_rejected_and_weak_network_not_vetoed(self):
        plan = self.prepare(active=None)
        with self.assertRaisesRegex(ValueError, 'incomplete comparison'):
            self.decide(plan, [])
        sample = rows(plan, **{plan['snapshot']['nodes'][0]['tag']: {
            'reliability': 0.01, 'rtt': 100, 'speed': 1}})
        result = self.decide(plan, sample)
        self.assertEqual(result['comparison']['decision'], 'apply')
        self.assertGreater(result['comparison']['candidate'], 0)

    def test_selected_is_attached_to_first_row_only(self):
        self.snapshot = {'nodes': [node('a', 'a.invalid'), node('b', 'b.invalid')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 2}, 'pools': []}
        plan = self.prepare(active=None)
        result = self.decide(plan, rows(plan))
        self.assertEqual(len(result['measurements']), 2)
        self.assertIn('selected', result['measurements'][0])
        self.assertNotIn('selected', result['measurements'][1])
        self.assertEqual(
            sorted(row['tag'] for row in result['measurements'][0]['selected']['auto']),
            ['a', 'b'])
        # The first row is the comparison's best-scoring candidate, so the
        # build auto pool keeps exactly that order.
        config = self.build(result)
        self.assertEqual(
            [o['tag'] for o in config['outbounds']],
            ['pm-auto-0', 'pm-auto-1'])

    def test_non_proxy_protocols_never_enter_any_pool(self):
        def proto(tag, value):
            entry = node(tag, tag + '.invalid')
            entry['outbound']['protocol'] = value
            return entry

        self.snapshot = {'nodes': [
            proto('bad-free', 'freedom'), proto('bad-hole', 'blackhole'),
            proto('bad-dns', 'dns'), proto('bad-loop', 'loopback'),
            node('good', 'good.invalid')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 4},
                      'pools': [{'name': 'site', 'filter': 'site', 'take': 4,
                                 'match': {}, 'domains': ['domain:example.invalid'],
                                 'empty_policy': 'block'}]}
        plan = self.prepare(active=None)
        by_orig = {entry['tag']: entry['path'] for entry in plan['pools'][0]['new']}
        faster = {by_orig['bad-free']: {'reliability': 1.0},
                  by_orig['bad-hole']: {'reliability': 1.0},
                  by_orig['bad-dns']: {'reliability': 1.0},
                  by_orig['bad-loop']: {'reliability': 1.0},
                  by_orig['good']: {'reliability': 0.2}}
        result = self.decide(plan, rows(plan, **faster))
        self.assertEqual([row['tag'] for row in result['measurements']], ['good'])
        selected = result['measurements'][0]['selected']
        self.assertEqual([row['tag'] for row in selected['auto']], ['good'])
        self.assertEqual([row['tag'] for row in selected['site']], ['good'])

        # A plan whose only candidates are non-proxy has no usable initial
        # snapshot at all.
        self.snapshot = {'nodes': [proto('bad', 'freedom')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 1}, 'pools': []}
        only = self.prepare(active=None)
        with self.assertRaisesRegex(ValueError, 'no usable initial snapshot'):
            self.decide(only, rows(only))

        # build.jq enforces the same rule on eligible rows and on the selected
        # map, so a tampered selection cannot bypass the protocol check.
        self.snapshot = {'nodes': [proto('bad', 'freedom'),
                                   node('good', 'good.invalid')]}
        self.rules = {'default_pool': {'name': 'auto', 'take': 1},
                      'pools': [{'name': 'site', 'filter': 'site', 'take': 1,
                                 'match': {}, 'domains': ['domain:example.invalid'],
                                 'empty_policy': 'block'}]}
        good_row = {'tag': 'good', 'measured': True, 'eligible': True,
                    'score': 40, 'country': 'US', 'sites': {'site': True}}
        tampered = copy.deepcopy(good_row)
        tampered['selected'] = {'site': [{
            'tag': 'bad', 'measured': True, 'eligible': True,
            'score': 99, 'country': 'US', 'sites': {'site': True}}]}
        with self.assertRaisesRegex(ValueError, 'invalid selected pool rows'):
            self.build({'measurements': [tampered]})
        ineligible = {'tag': 'good', 'measured': True, 'eligible': True,
                      'score': 40, 'country': 'US', 'sites': {'site': True},
                      'selected': {'site': [{
                          'tag': 'good', 'measured': True, 'eligible': False,
                          'score': 99, 'country': 'US', 'sites': {'site': True}}]}}
        with self.assertRaisesRegex(ValueError, 'invalid selected pool rows'):
            self.build({'measurements': [ineligible]})
        with self.assertRaisesRegex(ValueError, 'no eligible measured proxy nodes'):
            self.build({'measurements': [{
                'tag': 'bad', 'measured': True, 'eligible': True,
                'score': 99, 'country': 'US', 'sites': {}}]})

    def test_score_jq_is_the_same_60_25_15_quality(self):
        sample = [
            {'tag': 'slow', 'measured': True, 'eligible': True,
             'reliability': 1.0, 'rtt': 2.0, 'speed': 262144},
            {'tag': 'dead', 'measured': True, 'eligible': False,
             'reliability': 0, 'rtt': None, 'speed': None},
            {'tag': 'fast', 'measured': True, 'eligible': True,
             'reliability': 1.0, 'rtt': 0.25, 'speed': 2097152},
        ]

        def quality(row):
            return (60 * row['reliability']
                    + 25 / (1 + row['rtt'] / 0.5)
                    + 15 / (1 + 1048576 / row['speed']))

        ranked = jq('score.jq', sample)
        self.assertEqual([row['tag'] for row in ranked], ['fast', 'slow', 'dead'])
        for row in ranked:
            if row['eligible']:
                self.assertAlmostEqual(row['score'], quality(row))
            else:
                self.assertNotIn('score', row)
        # The comparison candidate is the mean of the same bounded score.
        plan = self.prepare(active=None)
        tag = plan['snapshot']['nodes'][0]['tag']
        result = self.decide(plan, rows(plan, **{tag: {
            'reliability': 1.0, 'rtt': 2.0, 'speed': 262144}}))
        self.assertAlmostEqual(result['comparison']['candidate'], quality({
            'reliability': 1.0, 'rtt': 2.0, 'speed': 262144}))

    def test_fallback_and_relay_paths_match_built_config(self):
        relay = {'host': 'relay.invalid', 'port': 443, 'protocol': 'shadowsocks',
                 'method': 'synthetic', 'password': 'synthetic', 'network': 'tcp'}
        self.rules = {
            'default_pool': {'name': 'auto', 'take': 1},
            'pools': [{'name': 'site', 'take': 1, 'filter': 'site',
                       'match': {'allow_source_ids': ['another']},
                       'domains': ['domain:example.invalid'],
                       'empty_policy': 'fallback'}]}
        self.device['pool_relays'] = {'auto': {'enabled': True, 'relay': relay}}
        plan = self.prepare(active=None)
        auto_paths = {entry['path'] for entry in plan['pools'][0]['new']}
        site_paths = {entry['path'] for entry in plan['pools'][1]['new']}
        self.assertFalse(auto_paths & site_paths)
        nodes = {entry['tag']: entry for entry in plan['snapshot']['nodes']}
        self.assertTrue(all('landing' in nodes[tag] for tag in auto_paths))
        self.assertTrue(all('landing' not in nodes[tag] for tag in site_paths))
        result = self.decide(plan, rows(plan))
        self.assertEqual(result['comparison']['decision'], 'apply')
        config = self.build(result)
        self.active = config
        again = self.prepare()
        self.assertEqual(again['pools'][1]['old'], again['pools'][0]['old'])
        self.assertEqual(again['pools'][0]['old'],
                         [entry['path'] for entry in again['pools'][0]['new']])
        old_nodes = {entry['tag']: entry for entry in again['snapshot']['nodes']}
        old_auto = old_nodes[again['pools'][0]['old'][0]]
        self.assertIn('landing', old_auto)
        self.assertEqual(old_auto['landing']['streamSettings']['sockopt']['dialerProxy'],
                         'probe-hop')
        # The fallback pool has no site rule in the built config: its traffic
        # really traverses the auto relay chain that was measured.
        rules = config['routing']['rules']
        self.assertNotIn('pm:site:site', [rule.get('ruleTag') for rule in rules])
        balancers = {item['tag']: item for item in config['routing']['balancers']}
        self.assertEqual(balancers['auto']['selector'], ['pm-auto-0'])
        outs = {item['tag']: item for item in config['outbounds']}
        self.assertEqual(outs['pm-auto-0']['streamSettings']['sockopt']['dialerProxy'],
                         'pm--hop-auto-0')
        self.assertIn('pm--hop-auto-0', outs)

    def test_relay_validation_matches_build_and_fails_closed(self):
        self.rules = {
            'default_pool': {'name': 'auto', 'take': 1},
            'pools': [{'name': 'site', 'take': 1, 'filter': 'site',
                       'match': {}, 'domains': ['domain:example.invalid'],
                       'empty_policy': 'block'}]}
        self.device['pool_relays'] = {'auto': {'enabled': True}}
        with self.assertRaisesRegex(ValueError, 'relay parameters missing for pool auto'):
            self.prepare(active=None)
        self.device['pool_relays'] = {'auto': {'enabled': False}}
        self.assertNotIn('landing', [key for entry in self.prepare(active=None)
                                     ['snapshot']['nodes'] for key in entry])

    def test_256_node_plan_decide_build_scale(self):
        self.snapshot = {'nodes': [node('n%03d' % i, '10.%d.%d.%d' % (
            i // 65536, (i // 256) % 256, i % 256)) for i in range(256)]}
        self.rules = {
            'default_pool': {'name': 'auto', 'take': 4},
            'pools': [{'name': 'site%d' % k, 'take': 4, 'filter': 'site',
                       'match': {'countries': ['US'], 'allow_source_ids': None,
                                 'exclude_tags': []},
                       'domains': ['domain:example.invalid'],
                       'empty_policy': 'block'} for k in range(4)]}
        with tempfile.TemporaryDirectory() as folder:
            counter = [0]

            def run(script, docs, phase=None, main=None):
                counter[0] += 1
                work = Path(folder) / str(counter[0])
                work.mkdir()
                command = ['jq', '-e']
                if phase is not None:
                    command += ['--arg', 'phase', phase]
                for name, value in docs.items():
                    path = work / (name + '.json')
                    path.write_text(json.dumps(value, separators=(',', ':')))
                    command += ['--slurpfile', name, str(path)]
                command += ['-f', str(COMMON / 'core' / script)]
                outcome = subprocess.run(command, input=json.dumps(main), text=True,
                                         capture_output=True)
                if outcome.returncode:
                    raise ValueError(outcome.stderr.strip())
                return json.loads(outcome.stdout)

            started = time.monotonic()
            plan = run('compare.jq', {'snapshot': self.snapshot, 'active': None,
                                      'rules': self.rules, 'device': self.device},
                       phase='prepare')
            prepared = time.monotonic()
            self.assertEqual(len(plan['snapshot']['nodes']), 256)
            measurements = rows(plan)
            for row in measurements:
                row['sites'] = {pool['name']: True for pool in self.rules['pools']}
            result = run('compare.jq', {'plan': plan,
                                        'measurements': measurements}, phase='decide')
            decided = time.monotonic()
            self.assertEqual(result['comparison']['decision'], 'apply')
            config = run('build.jq', {'snapshot': self.snapshot,
                                      'measurements': result['measurements'],
                                      'rules': self.rules,
                                      'devices': {'devices': [self.device]}},
                         main=self.active)
            finished = time.monotonic()
        self.assertEqual(len(config['routing']['balancers']), 5)
        for balancer in config['routing']['balancers']:
            self.assertEqual(len(balancer['selector']), 4)
        self.assertLess(prepared - started, 10.0)
        self.assertLess(decided - prepared, 10.0)
        self.assertLess(finished - decided, 10.0)

    def test_256_snapshot_schema_accepts_and_257_rejected(self):
        validator = COMMON / 'core' / 'validate.sh'
        with tempfile.TemporaryDirectory() as folder:
            for count, accepted in ((256, True), (257, False)):
                path = Path(folder) / ('snapshot-%d.json' % count)
                path.write_text(json.dumps(snapshot_document(count)), encoding='utf-8')
                outcome = subprocess.run(
                    ['sh', str(validator), 'snapshot', str(path)],
                    capture_output=True, text=True)
                if accepted:
                    self.assertEqual(outcome.returncode, 0, outcome.stderr)
                else:
                    self.assertNotEqual(outcome.returncode, 0)
                    self.assertIn('max-items', outcome.stderr)


class ConfigBoundaryTests(unittest.TestCase):
    def test_defaults_and_old_explicit_config_preserved(self):
        example = config_module.load_example()
        schema = config_module.load_schema()
        self.assertEqual(example['snapshot']['max_selected'], 256)
        self.assertEqual(example['snapshot']['batch_size'], 30)
        self.assertEqual(example['snapshot']['parallel'], 4)
        self.assertEqual(example['controller']['wait_apply'], 4200)
        # A previously installed explicit configuration stays valid: old
        # selection/batch/concurrency values and absent optional poll keys.
        old = copy.deepcopy(example)
        old['snapshot'].update(batch_size=30, parallel=4, max_selected=128)
        for key in ('receipt_poll_min', 'receipt_poll_max', 'receipt_poll_jitter'):
            old['controller'].pop(key, None)
        old['transport']['ssh'].pop('command_timeout', None)
        config_module.validate_against(old, schema)
        boundary = copy.deepcopy(old)
        boundary['snapshot']['max_selected'] = 256
        config_module.validate_against(boundary, schema)
        for value in (0, 257):
            invalid = copy.deepcopy(old)
            invalid['snapshot']['max_selected'] = value
            with self.assertRaises(config_module.ConfigError):
                config_module.validate_against(invalid, schema)


class CapacityTests(unittest.TestCase):
    def node(self, index, host=None):
        address = host if host is not None else 'h%d.example' % index
        value = {'protocol': 'shadowsocks', 'settings': {'servers': [{
            'address': address, 'port': 1000 + index,
            'method': 'aes-128-gcm', 'password': 'secret'}]}}
        value['tag'] = 'proxy-' + sync.node_hash(value)[:16]
        return value

    def report(self, *nodes):
        return {'schema': 1, 'nodes': list(nodes), 'imported_count': len(nodes),
                'input_count': len(nodes), 'skipped': []}

    def test_subscription_caps_are_scaled_with_margin(self):
        self.assertEqual(sync.MAX_SOURCE_NODES, 256)
        self.assertEqual(sync.MAX_TOTAL_NODES, 384)
        self.assertEqual(sync.MAX_DNS_HOSTS, 128)
        self.assertEqual(fetch.MAX_ENTRIES, 256)
        accepted = self.report(*(self.node(i) for i in range(256)))
        self.assertIsNotNone(sync._report(accepted)[0])
        over, reason = sync._report(self.report(*(self.node(i) for i in range(257))))
        self.assertIsNone(over)
        self.assertEqual(reason, 'source-limit')

    def test_reconcile_total_and_dns_boundaries_and_tag_shape(self):
        config = {'outbounds': [{'tag': 'proxy', 'protocol': 'loopback'}],
                  'routing': {'rules': []}}
        first = self.report(*(self.node(i) for i in range(256)))
        new, manifest, summary = sync.reconcile(config, None, {'s1': first})
        self.assertEqual(summary['s1']['status'], 'updated')
        self.assertEqual(len(new['outbounds']), 257)
        extra = self.report(*(self.node(i) for i in range(256, 385)))
        _, kept, summary = sync.reconcile(new, manifest, {'s2': extra})
        self.assertEqual(summary['s2']['reason'], 'total-limit')
        self.assertEqual(kept, manifest)
        # Exactly 128 hostnames fit; the 129th is refused by the DNS budget.
        manual = []
        for index in range(128):
            item = self.node(index, 'host%d.example' % index)
            item['tag'] = 'proxy-manual%d' % index
            manual.append(item)
        old = self.node(900, '1.1.1.1')
        cfg = {'outbounds': manual + [old], 'routing': {'rules': []}}
        previous = {'schema': 1, 'sources': {'s1': {
            'nodes': {old['tag']: sync.node_hash(old)}, 'count': 1}}}
        incoming = self.report(self.node(901, 'newname.example'))
        out, same, summary = sync.reconcile(
            cfg, previous, {'s1': incoming}, protected_tags={old['tag']},
            retain_referenced=True)
        self.assertEqual((out, same), (cfg, previous))
        self.assertEqual(summary['s1']['reason'], 'dns-host-capacity')
        literal = self.node(902, '8.8.8.8')
        out, _, summary = sync.reconcile(
            cfg, previous, {'s1': self.report(literal)},
            protected_tags={old['tag']}, retain_referenced=True)
        self.assertEqual(summary['s1']['status'], 'updated')
        empty = self.node(1)
        empty['tag'] = ''
        self.assertEqual(sync._report(self.report(empty))[1], 'invalid-report')


class ReceiptContractTests(unittest.TestCase):
    def test_valid_comparison_closed_vocabulary(self):
        self.assertTrue(publish.valid_comparison(KEEP, 'skipped'))
        self.assertTrue(publish.valid_comparison(LOWER, 'skipped'))
        self.assertTrue(publish.valid_comparison(APPLY, 'applied'))
        self.assertTrue(publish.valid_comparison(APPLY, 'applied-degraded'))
        self.assertTrue(publish.valid_comparison(APPLY, 'failed'))
        self.assertTrue(publish.valid_comparison(KEEP, 'failed'))
        self.assertTrue(publish.valid_comparison(
            {'candidate': 0, 'current': 100, 'decision': 'keep'}, 'skipped'))
        self.assertTrue(publish.valid_comparison(
            {'candidate': 100, 'current': 0, 'decision': 'apply'}, 'applied'))
        invalid = [
            ({'candidate': 26, 'current': 25, 'decision': 'keep'}, 'skipped'),
            ({'candidate': 25, 'current': 25, 'decision': 'apply'}, 'applied'),
            (KEEP, 'applied'),
            (APPLY, 'skipped'),
            (KEEP, 'unknown'),
            (KEEP, 'disabled'),
            ({'candidate': 25, 'current': 25}, 'skipped'),
            ({'candidate': 25, 'current': 25, 'decision': 'keep', 'extra': 1}, 'skipped'),
            ({'candidate': True, 'current': 0, 'decision': 'apply'}, 'applied'),
            ({'candidate': -1, 'current': 0, 'decision': 'keep'}, 'skipped'),
            ({'candidate': 101, 'current': 0, 'decision': 'apply'}, 'applied'),
            ({'candidate': '25', 'current': 25, 'decision': 'keep'}, 'skipped'),
            ({'candidate': float('nan'), 'current': 25, 'decision': 'keep'}, 'skipped'),
            ({'candidate': 25, 'current': float('inf'), 'decision': 'keep'}, 'skipped'),
            (None, 'skipped'),
        ]
        for value, result in invalid:
            self.assertFalse(publish.valid_comparison(value, result), (value, result))

    def test_receipt_settles_canonical_outcomes(self):
        cases = [
            ('keep-tie', device_receipt(), True),
            ('keep-lower', device_receipt(comparison=copy.deepcopy(LOWER)), True),
            ('apply', device_receipt(result='applied', stage='verified',
                                     comparison=copy.deepcopy(APPLY)), True),
            ('apply-degraded', device_receipt(result='applied-degraded', stage='verified',
                                              comparison=copy.deepcopy(APPLY)), True),
            ('legacy-dedupe-skip', device_receipt(comparison=_DROP, stage='dedupe'), True),
            ('legacy-dedupe-no-stage-gen', device_receipt(
                comparison=_DROP, stage=_DROP, gen=_DROP), True),
            ('legacy-applied', device_receipt(
                result='applied', comparison=_DROP, stage='verified'), True),
            ('disabled', device_receipt(
                result='disabled', comparison=_DROP, stage=_DROP, gen=_DROP), True),
            ('failed-measure', device_receipt(
                result='failed', error='measure-failed', comparison=_DROP, stage='measure'), True),
            ('failed-with-apply-scores', device_receipt(
                result='failed', error='pre-commit', comparison=copy.deepcopy(APPLY)), True),
            ('failed-with-keep-scores', device_receipt(
                result='failed', error='pre-commit', comparison=copy.deepcopy(LOWER)), True),
        ]
        for label, value, expected in cases:
            self.assertEqual(publish.receipt_settles(pending(), value), expected, label)

    def test_receipt_settles_rejects_keep_mismatches_and_scoreless_skip(self):
        cases = [
            ('keep-no-gen', device_receipt(gen=None)),
            ('keep-empty-gen', device_receipt(gen='')),
            ('keep-bad-gen', device_receipt(gen='not-a-gen')),
            ('keep-no-stage', device_receipt(stage=_DROP)),
            ('keep-measure-stage', device_receipt(stage='measure')),
            ('keep-dedupe-stage', device_receipt(stage='dedupe')),
            ('keep-error-set', device_receipt(error='score-not-higher')),
            ('keep-error-other', device_receipt(error='unknown')),
            ('keep-wrong-result', device_receipt(result='applied')),
            ('apply-keep-result', device_receipt(
                result='skipped', comparison=copy.deepcopy(APPLY))),
            ('keep-wrong-decision', device_receipt(
                comparison={'candidate': 26, 'current': 25, 'decision': 'keep'})),
            ('apply-wrong-decision', device_receipt(
                result='applied', comparison={'candidate': 25, 'current': 26, 'decision': 'apply'})),
            ('scoreless-new-skip', device_receipt(comparison=_DROP, stage='score-not-higher')),
            ('skipped-error-dedupe', device_receipt(
                comparison=_DROP, stage='dedupe', error='score-not-higher')),
            ('comparison-null-key', device_receipt(comparison=None)),
            ('comparison-extra-key', device_receipt(
                comparison={'candidate': 25, 'current': 25, 'decision': 'keep', 'x': 1})),
            ('stage-shape', device_receipt(result='applied', comparison=copy.deepcopy(APPLY),
                                           stage='Bad_Stage')),
            ('failed-stranger-error', device_receipt(
                result='failed', error='score-not-higher', comparison=_DROP, stage='measure')),
            ('failed-no-error', device_receipt(
                result='failed', error=None, comparison=_DROP, stage='measure')),
            ('disabled-with-comparison', device_receipt(
                result='disabled', comparison=copy.deepcopy(KEEP))),
            ('wrong-attempt', device_receipt(attempt='22222222-2222-4222-8222-222222222222')),
            ('wrong-device', device_receipt(device_id='dev2')),
            ('wrong-snapshot', device_receipt(snapshot_id='v2-123456789abc')),
            ('wrong-digest', device_receipt(bundle_digest='sha256:' + 'c' * 64)),
            ('bad-schema', device_receipt(schema=2)),
            ('bad-at', device_receipt(at='not-a-time')),
            ('bad-local', device_receipt(local_inputs_digest='nope')),
        ]
        for label, value in cases:
            self.assertFalse(publish.receipt_settles(pending(), value), label)

    def test_receipt_settles_invalid_bundle_declared_digest(self):
        declared = device_receipt(
            result='failed', error='invalid-bundle', comparison=_DROP,
            gen=None, local_inputs_digest=None, stage='verify',
            bundle_digest=None, declared_bundle_digest=DIGEST)
        self.assertTrue(publish.receipt_settles(pending(), declared))
        # A device that recomputed a different digest (for example a different
        # engine version) still binds the attempt through the manifest digest.
        recomputed = dict(declared, bundle_digest='sha256:' + 'c' * 64)
        self.assertTrue(publish.receipt_settles(pending(), recomputed))
        # A matching recomputed digest does not make a mismatched declared
        # digest settle: declared evidence must agree with PENDING itself.
        self.assertFalse(publish.receipt_settles(
            pending(), dict(declared, bundle_digest=DIGEST,
                            declared_bundle_digest='sha256:' + 'd' * 64)))
        self.assertTrue(publish.receipt_settles(
            pending(), dict(declared, bundle_digest=DIGEST)))
        # Legacy receipts with no declared evidence never settle on a null or
        # mismatched digest.
        legacy_null = dict(declared)
        legacy_null.pop('declared_bundle_digest')
        self.assertFalse(publish.receipt_settles(pending(), legacy_null))
        self.assertFalse(publish.receipt_settles(
            pending(), dict(legacy_null, bundle_digest='sha256:' + 'c' * 64)))
        cases = [
            ('declared-empty', dict(declared, declared_bundle_digest='')),
            ('declared-wrong', dict(declared, declared_bundle_digest='sha256:' + 'd' * 64)),
            ('declared-malformed', dict(declared, declared_bundle_digest='sha256:nope')),
            ('bundle-malformed', dict(declared, bundle_digest='not-a-digest')),
            ('wrong-attempt', dict(declared, attempt='22222222-2222-4222-8222-222222222222')),
            ('wrong-device', dict(declared, device_id='dev2')),
            ('wrong-snapshot', dict(declared, snapshot_id='v2-123456789abc')),
            ('result-not-failed', dict(declared, result='applied', error=None)),
            ('error-other', dict(declared, error='measure-failed')),
            ('gen-present', dict(declared, gen=GEN)),
            ('local-present', dict(declared, local_inputs_digest=LOCAL)),
            ('stage-measure', dict(declared, stage='measure')),
            ('stage-missing', dict(declared, stage=None)),
            ('comparison-present', dict(declared, comparison=copy.deepcopy(KEEP))),
            ('declared-on-success', device_receipt(declared_bundle_digest=DIGEST)),
        ]
        for label, value in cases:
            self.assertFalse(publish.receipt_settles(pending(), value), label)
        self.assertFalse(publish.receipt_settles(
            pending(bundle_digest='sha256:' + 'e' * 64), declared))

    def test_controller_receipt_validity_keep_never_applied(self):
        applied = ctrl_receipt(apply_status='applied', applied_snapshot_id=SNAP,
                               comparison=APPLY)
        self.assertTrue(receipt.is_valid(applied, SNAP, 'dev1'))
        kept = ctrl_receipt(comparison=KEEP)
        self.assertTrue(receipt.is_valid(kept, SNAP, 'dev1'))
        # The candidate snapshot is never accepted as the applied snapshot on keep.
        candidate_applied = ctrl_receipt(applied_snapshot_id=SNAP, comparison=KEEP)
        self.assertFalse(receipt.is_valid(candidate_applied, SNAP, 'dev1'))
        legacy_skip = ctrl_receipt(applied_snapshot_id=SNAP)
        self.assertTrue(receipt.is_valid(legacy_skip, SNAP, 'dev1'))
        for value in (
            ctrl_receipt(error='measure-failed', applied_snapshot_id=SNAP),
            ctrl_receipt(publish_status='unknown', apply_status='unknown'),
            ctrl_receipt(publish_status='failed', apply_status='unknown'),
            ctrl_receipt(apply_status='failed'),
            ctrl_receipt(comparison={'candidate': 26, 'current': 25, 'decision': 'keep'}),
            ctrl_receipt(comparison=APPLY, applied_snapshot_id=SNAP),
            ctrl_receipt(comparison=KEEP, config_sha256='not-a-digest'),
            ctrl_receipt(comparison=KEEP, config_sha256=5),
            ctrl_receipt(comparison=KEEP, device_id='dev2'),
            ctrl_receipt(comparison=KEEP, attempt_snapshot_id='v2-123456789abc'),
            ctrl_receipt(comparison=KEEP, snapshot_id='v2-123456789abc'),
            ctrl_receipt(comparison=KEEP, applied_snapshot_id='v2-123456789abc'),
            ctrl_receipt(comparison=None, applied_snapshot_id=SNAP, error=5),
        ):
            self.assertFalse(receipt.is_valid(value, SNAP, 'dev1'), value)

    def test_trusted_comparison_bounds(self):
        self.assertEqual(receipt.trusted_comparison(
            {'comparison': KEEP, 'apply_status': 'skipped'}), KEEP)
        self.assertEqual(receipt.trusted_comparison(
            {'comparison': APPLY, 'apply_status': 'failed'}), APPLY)
        self.assertIsNone(receipt.trusted_comparison(
            {'compatibility': True, 'apply_status': 'skipped'}))
        self.assertIsNone(receipt.trusted_comparison(
            {'comparison': KEEP, 'apply_status': 'unknown'}))
        self.assertIsNone(receipt.trusted_comparison(
            {'comparison': None, 'apply_status': 'skipped'}))
        self.assertIsNone(receipt.trusted_comparison(
            {'comparison': {'candidate': 30, 'current': 25, 'decision': 'keep'},
             'apply_status': 'skipped'}))

    def test_settle_inflight_keeps_barrier_until_valid_keep(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder) / 'out'
            out.mkdir()
            state = Path(folder) / 'state'
            entry = pending(status='published-awaiting-receipt',
                            recorded_at='2026-12-01T00:00:00Z')
            publish.write_inflight(out, 'dev1', entry)
            barrier = out / '_inflight' / 'dev1.json'
            self.assertTrue(barrier.is_file())

            # Scoreless new-style, missing current gen (first install), bad stage,
            # mismatched digest: none of them may clear the barrier.
            invalid = [
                device_receipt(comparison=_DROP, stage='score-not-higher'),
                device_receipt(gen=None),
                device_receipt(stage='measure'),
                device_receipt(bundle_digest='sha256:' + 'c' * 64),
                device_receipt(result='applied', comparison=copy.deepcopy(KEEP)),
                device_receipt(result='failed', error='invalid-bundle',
                               comparison=_DROP, gen=None,
                               local_inputs_digest=None, stage='verify',
                               bundle_digest=None),
            ]
            for payload in invalid:
                transport = StaticTransport(payload)
                value = publish.settle_inflight(
                    transport, str(out), str(state), 'dev1', entry, wait=0)
                self.assertIsNone(value)
                self.assertTrue(barrier.is_file(), payload)
                self.assertFalse((out / 'dev1.json').exists(), payload)

            # A canonical keep settles durably: record first, barrier second.
            transport = StaticTransport(device_receipt())
            value = publish.settle_inflight(
                transport, str(out), str(state), 'dev1', entry, wait=0)
            self.assertIsNotNone(value)
            self.assertFalse(barrier.exists())
            record = json.loads((out / 'dev1.json').read_text())
            self.assertEqual(record['publish_status'], 'published')
            self.assertEqual(record['apply_status'], 'skipped')
            self.assertEqual(record['result'], 'skipped')
            self.assertEqual(record['comparison'], KEEP)
            self.assertIsNone(record['error'])
            self.assertEqual(record['snapshot_id'], SNAP)
            self.assertEqual(record['bundle_digest'], DIGEST)

    def test_settle_inflight_invalid_bundle_declared_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder) / 'out'
            out.mkdir()
            state = Path(folder) / 'state'
            entry = pending(status='published-awaiting-receipt')
            publish.write_inflight(out, 'dev1', entry)
            barrier = out / '_inflight' / 'dev1.json'
            receipt = device_receipt(
                result='failed', error='invalid-bundle', comparison=_DROP,
                gen=None, local_inputs_digest=None, stage='verify',
                bundle_digest='sha256:' + 'c' * 64,
                declared_bundle_digest=DIGEST)
            transport = StaticTransport(receipt)
            value = publish.settle_inflight(
                transport, str(out), str(state), 'dev1', entry, wait=0)
            self.assertIsNotNone(value)
            self.assertFalse(barrier.exists())
            record = json.loads((out / 'dev1.json').read_text())
            self.assertEqual(record['publish_status'], 'published')
            self.assertEqual(record['apply_status'], 'failed')
            self.assertEqual(record['result'], 'failed')
            self.assertEqual(record['error'], 'invalid-bundle')
            self.assertEqual(record['snapshot_id'], SNAP)
            self.assertEqual(record['bundle_digest'], DIGEST)

    def test_settle_with_receipt_record_omits_absent_comparison(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            entry = pending()
            publish.write_inflight(out, 'dev1', entry)
            legacy = device_receipt(comparison=_DROP, stage='dedupe')
            record = publish.settle_with_receipt(out, 'dev1', entry, legacy)
            self.assertNotIn('comparison', record)
            self.assertEqual(record['apply_status'], 'skipped')
            self.assertFalse((out / '_inflight' / 'dev1.json').exists())
            self.assertEqual(json.loads((out / 'dev1.json').read_text()), record)


class TranslationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.out = self.temp.name
        self.ctx = SimpleNamespace(out_dir=self.out)

    def tearDown(self):
        self.temp.cleanup()

    def record(self, **over):
        value = {'publish_status': 'published', 'apply_status': 'skipped',
                 'attempt': ATTEMPT, 'snapshot_id': SNAP, 'bundle_digest': DIGEST,
                 'comparison': copy.deepcopy(KEEP), 'error': None}
        for key, item in over.items():
            if item is _DROP:
                value.pop(key, None)
            else:
                value[key] = item
        return value

    def translate(self, record, confirms=True):
        with patch.object(distribute, '_receipt_confirms', return_value=confirms):
            return distribute._translate(self.ctx, 'dev1', SNAP, record)

    def test_keep_is_skipped_and_never_applied(self):
        value = self.translate(self.record())
        self.assertEqual(value['status'], 'published')
        self.assertEqual(value['publish_status'], 'published')
        self.assertEqual(value['apply_status'], 'skipped')
        self.assertIsNone(value['applied_snapshot_id'])
        self.assertIsNone(value['error'])
        self.assertEqual(value['comparison'], KEEP)
        self.assertTrue(receipt.is_valid(value, SNAP, 'dev1'))

    def test_applied_success_and_legacy_mapping(self):
        applied = self.translate(self.record(
            apply_status='applied', comparison=APPLY))
        self.assertEqual(applied['applied_snapshot_id'], SNAP)
        self.assertEqual(applied['comparison'], APPLY)
        self.assertTrue(receipt.is_valid(applied, SNAP, 'dev1'))
        legacy = self.translate(self.record(
            apply_status='applied', comparison=_DROP))
        self.assertEqual(legacy['applied_snapshot_id'], SNAP)
        self.assertNotIn('comparison', legacy)
        self.assertTrue(receipt.is_valid(legacy, SNAP, 'dev1'))
        dedupe = self.translate(self.record(comparison=_DROP))
        self.assertEqual(dedupe['applied_snapshot_id'], SNAP)
        self.assertNotIn('comparison', dedupe)
        self.assertTrue(receipt.is_valid(dedupe, SNAP, 'dev1'))

    def test_failure_and_mismatch_never_become_success(self):
        failed = self.translate(self.record(
            apply_status='failed', error='measure-failed', comparison=_DROP))
        self.assertEqual(failed['apply_status'], 'failed')
        self.assertIsNone(failed['applied_snapshot_id'])
        self.assertEqual(failed['error'], 'measure-failed')
        self.assertFalse(receipt.is_valid(failed, SNAP, 'dev1'))
        failed_scores = self.translate(self.record(
            apply_status='failed', error='pre-commit', comparison=APPLY))
        self.assertEqual(failed_scores['comparison'], APPLY)
        self.assertIsNone(failed_scores['applied_snapshot_id'])
        self.assertFalse(receipt.is_valid(failed_scores, SNAP, 'dev1'))
        bad_scores = self.translate(self.record(
            apply_status='failed', error='pre-commit',
            comparison={'candidate': 25, 'current': 26, 'decision': 'apply'}))
        self.assertNotIn('comparison', bad_scores)
        mismatch = self.translate(self.record(
            apply_status='applied', comparison=copy.deepcopy(KEEP)))
        self.assertEqual(mismatch['apply_status'], 'unknown')
        self.assertEqual(mismatch['error'], 'receipt-unverified')
        self.assertIsNone(mismatch['applied_snapshot_id'])
        self.assertFalse(receipt.is_valid(mismatch, SNAP, 'dev1'))
        unconfirmed = self.translate(self.record(), confirms=False)
        self.assertEqual(unconfirmed['apply_status'], 'unknown')
        self.assertEqual(unconfirmed['error'], 'receipt-unverified')
        self.assertIsNone(unconfirmed['applied_snapshot_id'])
        self.assertFalse(receipt.is_valid(unconfirmed, SNAP, 'dev1'))
        error_set = self.translate(self.record(error='score-not-higher'))
        self.assertEqual(error_set['apply_status'], 'unknown')
        self.assertEqual(error_set['error'], 'receipt-unverified')

    def test_unknown_and_publish_failures(self):
        unknown = self.translate(self.record(
            publish_status='committed-unknown', apply_status='unknown', comparison=_DROP))
        self.assertEqual(unknown['publish_status'], 'unknown')
        self.assertEqual(unknown['apply_status'], 'unknown')
        self.assertEqual(unknown['error'], 'committed-unknown')
        self.assertIsNone(unknown['applied_snapshot_id'])
        failed = self.translate(self.record(
            publish_status='failed', apply_status='unknown', error='device-busy',
            comparison=_DROP))
        self.assertEqual(failed['publish_status'], 'failed')
        self.assertEqual(failed['apply_status'], 'unknown')
        self.assertEqual(failed['error'], 'device-busy')
        fallback = self.translate(self.record(
            publish_status='failed', apply_status='unknown', error=None,
            comparison=_DROP))
        self.assertEqual(fallback['error'], 'publish-failed')
        for value in (unknown, failed, fallback):
            self.assertFalse(receipt.is_valid(value, SNAP, 'dev1'))

    def test_reread_confirmation_matches_result_and_comparison(self):
        ctx = SimpleNamespace(
            transports={'dev1': StaticTransport(device_receipt())},
            device_states={'dev1': '/unused'}, adapters={'dev1': None})
        value = self.record()
        self.assertTrue(distribute._receipt_confirms(ctx, 'dev1', SNAP, value))
        # Different stage/result/comparison/digest is not a confirmation.
        variants = [
            device_receipt(stage='measure'),
            device_receipt(result='applied', comparison=copy.deepcopy(APPLY)),
            device_receipt(comparison=copy.deepcopy(LOWER)),
            device_receipt(bundle_digest='sha256:' + 'c' * 64),
            device_receipt(attempt='22222222-2222-4222-8222-222222222222'),
        ]
        for payload in variants:
            ctx.transports['dev1'] = StaticTransport(payload)
            self.assertFalse(distribute._receipt_confirms(ctx, 'dev1', SNAP, value), payload)
        # Legacy applied receipt without comparison still confirms a record
        # without comparison.
        ctx.transports['dev1'] = StaticTransport(device_receipt(
            result='applied', comparison=_DROP, stage='verified'))
        legacy = self.record(apply_status='applied', comparison=_DROP)
        self.assertTrue(distribute._receipt_confirms(ctx, 'dev1', SNAP, legacy))
        # A record carrying comparison cannot be confirmed by a scoreless receipt.
        ctx.transports['dev1'] = StaticTransport(device_receipt(
            result='skipped', comparison=_DROP, stage='score-not-higher'))
        self.assertFalse(distribute._receipt_confirms(ctx, 'dev1', SNAP, value))
        # An invalid comparison in the record is rejected before any probe.
        bogus = self.record(comparison={'candidate': 26, 'current': 25, 'decision': 'keep'})
        self.assertFalse(distribute._receipt_confirms(ctx, 'dev1', SNAP, bogus))

    def test_publish_device_fault_mappings(self):
        ctx = SimpleNamespace(
            out_dir=self.out, snapshot_id=SNAP, publish_state='/unused',
            engine_version='eng1', bundle='/unused', devices_path='/unused',
            wait_apply=0, settle_wait=0, relay_profiles={},
            poll_min=None, poll_max=None, poll_jitter=None, attempts={},
            adapters={'dev1': SimpleNamespace(publisher_script='publish')},
            transports={'dev1': object()}, device_states={'dev1': '/state'})
        device = {'id': 'dev1', 'platform': 'linux',
                  'paths': {'package': '/pkg', 'state': '/state'}}
        cases = [
            (publish.PublishInFlight('x'), 'failed', 'redelivery-blocked'),
            (publish.PublishDeviceBusy('dev1'), 'failed', 'device-busy'),
            (publish.PublishCommittedUnknown('x'), 'unknown', 'committed-unknown'),
            (publish.PublishFailure('publish-failed'), 'failed', 'publish-failed'),
        ]
        for failure, status, token in cases:
            with patch.object(distribute.v11publish, 'publish_one', side_effect=failure):
                value = distribute.publish_device(ctx, device)
            self.assertEqual(value['publish_status'], status)
            self.assertEqual(value['error'], token)
            self.assertIsNone(value['applied_snapshot_id'])
            self.assertFalse(receipt.is_valid(value, SNAP, 'dev1'))
        keep_record = self.record(publish_status='published', apply_status='skipped',
                                  comparison=copy.deepcopy(KEEP), error=None)
        keep_record['snapshot_id'] = SNAP
        with patch.object(distribute.v11publish, 'publish_one', return_value=keep_record), \
             patch.object(distribute, '_receipt_confirms', return_value=True):
            value = distribute.publish_device(ctx, device)
        self.assertEqual(value['apply_status'], 'skipped')
        self.assertIsNone(value['applied_snapshot_id'])
        self.assertEqual(value['comparison'], KEEP)
        self.assertTrue(receipt.is_valid(value, SNAP, 'dev1'))


class JournalTests(unittest.TestCase):
    def test_journal_row_keeps_bounded_comparison_only(self):
        kept = ctrl_receipt(comparison=KEEP)
        valid, row = controller.journal_device(kept, SNAP, 'dev1')
        self.assertTrue(valid)
        self.assertEqual(row['device_id'], 'dev1')
        self.assertEqual(row['publish_status'], 'published')
        self.assertEqual(row['apply_status'], 'skipped')
        self.assertEqual(row['attempt_snapshot_id'], SNAP)
        self.assertEqual(row['comparison'], KEEP)
        self.assertIsNone(row['cleanup'])
        self.assertNotIn('applied_snapshot_id', row)

        applied = ctrl_receipt(apply_status='applied', applied_snapshot_id=SNAP,
                               comparison=APPLY)
        valid, row = controller.journal_device(applied, SNAP, 'dev1')
        self.assertTrue(valid)
        self.assertEqual(row['comparison'], APPLY)

        legacy = ctrl_receipt(applied_snapshot_id=SNAP)
        valid, row = controller.journal_device(legacy, SNAP, 'dev1')
        self.assertTrue(valid)
        self.assertNotIn('comparison', row)

        failed = ctrl_receipt(apply_status='failed', error='measure-failed',
                              comparison=APPLY)
        valid, row = controller.journal_device(failed, SNAP, 'dev1')
        self.assertFalse(valid)
        self.assertEqual(row['comparison'], APPLY)
        self.assertEqual(row['apply_status'], 'failed')

        for value in (
            ctrl_receipt(comparison={'candidate': 26, 'current': 25,
                                     'decision': 'keep'}),
            ctrl_receipt(publish_status='unknown', apply_status='unknown',
                         comparison=KEEP),
            ctrl_receipt(apply_status='failed', error='measure-failed',
                         comparison={'candidate': 26, 'current': 25,
                                     'decision': 'keep'}),
        ):
            valid, row = controller.journal_device(value, SNAP, 'dev1')
            self.assertFalse(valid)
            self.assertNotIn('comparison', row, value)


if __name__ == '__main__':
    unittest.main()
