#!/usr/bin/env python3
"""Build one immutable snapshot bundle from fetched sources.

This is the packaged form of the former make-snapshot.sh. The jq programs and
every threshold are part of this file or the configuration; no path, port or
vocabulary is repeated from ``contract.py``.

Failure protocol: any failure prints exactly one ``distributor: <code>`` line
on stderr and exits 1. The codes are ``contract.SNAPSHOT_ERRORS``.
"""
import argparse
import ctypes
import datetime
import fcntl
import hashlib
import os
import platform as platform_module
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import contract  # noqa: E402
import config as config_module  # noqa: E402
import gates  # noqa: E402

# Input is an ordered array of {source_id,nodes}; each node carries _tag_hash.
MERGE_JQ = r'''
[.[] | .source_id as $source | .nodes[] |
  if (.tag|type)!="string" or (.tag|length)==0 then error("invalid node") else . end |
  . as $n | . + {source_id:$source, retained:(.retained // false), outbound:(.outbound // ($n | del(.tag)))}] as $nodes |
($nodes|group_by(.tag)|map(select(length>1)|.[0].tag)) as $duplicates |
[$nodes[] | if (.tag as $tag | $duplicates|index($tag)) != null then
  .tag = (.source_id + "-" + ._tag_hash) else . end |
  .outbound.tag = .tag | del(._tag_hash)] |
if (map(.tag)|unique|length) != length then error("tag collision after rename") else . end
'''

# Input: ranked measurements. $limit and $nodes come from the caller.
RANK_JQ = r'''
[.[] | select(.eligible == true) | .tag] as $tags |
if ($tags|unique|length) != ($tags|length) then error("duplicate measurement") else
[$tags[:$limit][] as $tag | [$nodes[0][] | select(.tag == $tag)] |
 if length != 1 then error("measurement does not map to one node") else .[0] end] end
'''

MEASUREMENT_SHAPE = ('type=="array" and (map(.tag)==($n[0]|map(.tag))) and '
                     'all(.[]; (.eligible|type)=="boolean")')
MEASUREMENT_ALL_INELIGIBLE = 'all(.[]; .eligible==false)'
RUN_SUMMARY = ('type=="object" and .version==$ver and (.total_nodes|type)=="number" '
               'and (.batches|type)=="number" and (.selected_nodes|type)=="number"')


class Failure(Exception):
    """A build failure carrying one fixed vocabulary code."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def vendor_xray(config):
    """The packaged Xray binary for this host's architecture.

    Stage D injects ``vendor/``; before that the file is absent and the build
    fails with one fixed code instead of silently using a system binary.
    """
    machine = platform_module.machine().lower()
    if machine in ('x86_64', 'amd64'):
        arch = 'amd64'
    elif machine in ('aarch64', 'arm64'):
        arch = 'arm64'
    else:
        raise Failure('missing-vendor-xray')
    path = Path(config.install_root()) / 'vendor' / ('xray-' + arch)
    if path.is_symlink() or not path.is_file() or not os.access(str(path), os.X_OK):
        raise Failure('missing-vendor-xray')
    return str(path)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


class Build:
    """One snapshot build. Owns the stage directories and live children."""

    def __init__(self, config, devices, rules, sources, work, out, version_file,
                 batch_size, parallel):
        self.config = config
        self.devices = Path(devices)
        self.rules = Path(rules)
        self.sources = Path(sources)
        self.work = Path(work)
        self.out = Path(out)
        self.version_file = Path(version_file)
        self.batch_size = batch_size
        self.parallel = parallel
        self._stage = None
        self._publish = None
        self._children = []
        self.jq = str(config.get('engine.jq'))
        self.shell = str(config.get('engine.shell'))
        self.jq_lib = str(config.engine_path('engine.jq_lib'))
        self.validate = str(config.engine_path('engine.validate'))
        self.sample = str(config.engine_path('engine.sample'))
        self.score = str(config.engine_path('engine.score'))
        self.max_selected = int(config.get('snapshot.max_selected'))
        self.env = dict(os.environ)
        self.env['JQ'] = self.jq
        self.env['LC_ALL'] = 'C'
        self.xray = vendor_xray(config)
        self.env['XRAY'] = self.xray

    # -- process helpers -------------------------------------------------
    def _run(self, cmd, stdout=None, in_path=None):
        if in_path is not None:
            cmd = cmd + [str(in_path)]
        return subprocess.run(cmd, stdin=subprocess.DEVNULL,
                              stdout=stdout if stdout is not None else subprocess.DEVNULL,
                              stderr=subprocess.PIPE, env=self.env)

    def _capture(self, cmd, in_path=None):
        if in_path is not None:
            cmd = cmd + [str(in_path)]
        return subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, env=self.env)

    def _jq_check(self, args, in_path=None):
        return self._run([self.jq, '-e'] + args, in_path=in_path).returncode == 0

    def _jq_to(self, args, out_path, in_path=None):
        with open(out_path, 'wb') as stream:
            self._run([self.jq] + args, stdout=stream, in_path=in_path)

    def _jq_text(self, args, in_path=None):
        result = self._capture([self.jq] + args, in_path=in_path)
        if result.returncode:
            raise Failure('internal-error')
        return result.stdout

    def validate_doc(self, kind, path):
        return gates.validate_document(self.config, kind, path)

    # -- stage lifecycle -------------------------------------------------
    def cleanup(self):
        for proc in self._children:
            try:
                os.killpg(proc.pid, 15)
            except OSError:
                pass
        for proc in self._children:
            try:
                proc.wait(timeout=10)
            except (subprocess.TimeoutExpired, OSError):
                try:
                    os.killpg(proc.pid, 9)
                except OSError:
                    pass
        self._children = []
        for path in (self._stage, self._publish):
            if path:
                shutil.rmtree(str(path), ignore_errors=True)
        self._stage = self._publish = None

    # -- build steps -----------------------------------------------------
    def snapshot_document(self, nodes_path, dest, version):
        content = self._stage / ('content-' + Path(dest).stem)
        self._jq_to(['-n', '--slurpfile', 'nodes', str(nodes_path),
                     '{schema_version:%d,nodes:$nodes[0]}' % contract.SNAPSHOT_CONTENT_SCHEMA],
                    content)
        canonical = self._stage / 'canonical'
        with open(canonical, 'wb') as stream:
            self._run([self.jq, '-L', self.jq_lib, '-jr',
                       'include "canonical-json"; snapshot_content | canonical_json'],
                      stdout=stream, in_path=content)
        digest = sha256_file(canonical)[:contract.SNAPSHOT_ID_HASH_LEN]
        now = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        with open(dest, 'wb') as stream:
            self._run([self.jq, '--arg', 'hash', digest, '--arg', 'now', now,
                       '--argjson', 'ver', str(version),
                       '. + {version:$ver,content_hash:$hash,'
                       'snapshot_id:("v"+($ver|tostring)+"-"+$hash),generated_at:$now}'],
                      stdout=stream, in_path=content)
        if not self.validate_doc('snapshot', dest):
            raise Failure('invalid-generated-snapshot')

    def run(self):
        self._stage = Path(tempfile.mkdtemp(prefix='.distributor.', dir=str(self.work)))
        for name in ('inbox', 'sample', 'probe'):
            (self._stage / name).mkdir(mode=0o700)
        inbox = self._stage / 'inbox'
        shutil.copyfile(self.devices, inbox / 'devices.json')
        shutil.copyfile(self.rules, inbox / 'rules.json')
        if not self._jq_check(['[.. | objects | has("ref")] | any | not'], inbox / 'devices.json'):
            raise Failure('devices-ref-forbidden')
        if not self.validate_doc('devices', inbox / 'devices.json'):
            raise Failure('invalid-devices')
        if not self.validate_doc('rules', inbox / 'rules.json'):
            raise Failure('invalid-rules')

        sources_ndjson = self._stage / 'sources.ndjson'
        sources_ndjson.write_bytes(b'')
        found = False
        for path in sorted(self.sources.glob('*.json')):
            if path.name.endswith('.error.json') or not path.is_file():
                continue
            found = True
            source_id = path.stem
            if not source_id or not re.fullmatch(r'[A-Za-z0-9_-]+', source_id):
                raise Failure('invalid-source-id')
            if not self._jq_check(['-s', 'length==1 and (.[0].nodes|type=="array")'], path):
                raise Failure('invalid-source')
            nodes_ndjson = self._stage / 'nodes.ndjson'
            nodes_ndjson.write_bytes(b'')
            raw_nodes = self._stage / 'input-nodes'
            with open(raw_nodes, 'wb') as stream:
                self._run([self.jq, '-c', '.nodes[]'], stdout=stream, in_path=path)
            with open(raw_nodes, 'rb') as stream:
                for raw in stream:
                    raw = raw.rstrip(b'\n')
                    if not raw:
                        continue
                    node = self._stage / 'node'
                    node.write_bytes(raw + b'\n')
                    if self._capture([self.jq, '-er', '.tag | strings | select(length>0)'],
                                     in_path=node).returncode:
                        raise Failure('invalid-tag')
                    tag = self._capture([self.jq, '-jr', '.tag'], in_path=node)
                    if tag.returncode:
                        raise Failure('invalid-tag')
                    tag_hash = hashlib.sha256(tag.stdout).hexdigest()[:8]
                    with open(nodes_ndjson, 'ab') as out_stream:
                        self._run([self.jq, '-c', '--arg', 'h', tag_hash, '. + {_tag_hash:$h}'],
                                  stdout=out_stream, in_path=node)
            with open(sources_ndjson, 'ab') as out_stream:
                self._run([self.jq, '-cn', '--arg', 'id', source_id,
                           '--slurpfile', 'nodes', str(nodes_ndjson),
                           '{source_id:$id,nodes:$nodes}'], stdout=out_stream)
        if not found:
            raise Failure('no-sources')

        merge_program = self._stage / 'merge.jq'
        merge_program.write_text(MERGE_JQ, encoding='utf-8')
        os.chmod(merge_program, 0o600)
        merged = self._stage / 'merged'
        self._jq_to(['-s', '-f', str(merge_program)], merged, in_path=sources_ndjson)
        count = int(self._jq_text(['length'], in_path=merged).decode().strip() or '0')
        if count <= 0:
            raise Failure('no-nodes')

        digested = self._stage / 'digested.ndjson'
        digested.write_bytes(b'')
        merged_ndjson = self._stage / 'merged.ndjson'
        with open(merged_ndjson, 'wb') as stream:
            self._run([self.jq, '-c', '.[]'], stdout=stream, in_path=merged)
        with open(merged_ndjson, 'rb') as stream:
            for raw in stream:
                raw = raw.rstrip(b'\n')
                if not raw:
                    continue
                node = self._stage / 'node'
                node.write_bytes(raw + b'\n')
                canonical = self._stage / 'canonical-node'
                with open(canonical, 'wb') as out_stream:
                    self._run([self.jq, '-L', self.jq_lib, '-jr',
                               'include "canonical-json"; .outbound | canonical_json'],
                              stdout=out_stream, in_path=node)
                digest = sha256_file(canonical)
                with open(digested, 'ab') as out_stream:
                    self._run([self.jq, '-c', '--arg', 'digest', digest, '. + {digest:$digest}'],
                              stdout=out_stream, in_path=node)
        all_nodes = self._stage / 'all-nodes'
        self._jq_to(['-s', '.'], all_nodes, in_path=digested)

        measurements = self._stage / 'measurements.ndjson'
        measurements.write_bytes(b'')
        offset = 0
        batch = 0
        wave = []
        wave_start = 0
        while offset < count:
            directory = self._stage / ('batch-%d' % batch)
            directory.mkdir(mode=0o700)
            for name in ('inbox', 'out', 'work', 'state'):
                (directory / name).mkdir(mode=0o700)
            shutil.copyfile(inbox / 'devices.json', directory / 'inbox' / 'devices.json')
            shutil.copyfile(inbox / 'rules.json', directory / 'inbox' / 'rules.json')
            nodes = directory / 'nodes'
            with open(nodes, 'wb') as stream:
                self._run([self.jq, '--argjson', 'start', str(offset),
                           '--argjson', 'size', str(self.batch_size),
                           '.[ $start : ($start+$size)]'], stdout=stream, in_path=all_nodes)
            self.snapshot_document(nodes, directory / 'inbox' / 'snapshot.json', 0)
            with open(directory / 'sample.err', 'wb') as err_stream:
                proc = subprocess.Popen(
                    [self.shell, self.sample, '--inbox', str(directory / 'inbox'),
                     '--out', str(directory / 'out'),
                     '--work', str(directory / 'work'), '--state', str(directory / 'state'),
                     '--run-id', 'batch-%d' % batch],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=err_stream,
                    env=self.env, start_new_session=True)
            self._children.append(proc)
            wave.append((directory, proc))
            offset += self.batch_size
            batch += 1
            if len(wave) == self.parallel or offset >= count:
                for entry_dir, entry_proc in wave:
                    try:
                        code = entry_proc.wait()
                    except OSError:
                        code = 1
                    (entry_dir / 'rc').write_text('%d\n' % code, encoding='utf-8')
                    try:
                        self._children.remove(entry_proc)
                    except ValueError:
                        pass
                wave = []
                for index in range(wave_start, batch):
                    self.check_batch(self._stage / ('batch-%d' % index), measurements)
                wave_start = batch

        measurements_doc = self._stage / 'measurements'
        self._jq_to(['-s', '.'], measurements_doc, in_path=measurements)
        if not self._jq_check(['any(.[]; .eligible == true)'], in_path=measurements_doc):
            raise Failure('no-eligible-nodes')
        ranked = self._stage / 'ranked'
        self._jq_to(['-f', self.score], ranked, in_path=measurements_doc)
        rank_program = self._stage / 'rank.jq'
        rank_program.write_text(RANK_JQ, encoding='utf-8')
        os.chmod(rank_program, 0o600)
        selected = self._stage / 'selected'
        with open(selected, 'wb') as stream:
            self._run([self.jq, '--slurpfile', 'nodes', str(all_nodes),
                       '--argjson', 'limit', str(self.max_selected),
                       '-f', str(rank_program)], stdout=stream, in_path=ranked)
        selected_count = int(self._jq_text(['length'], in_path=selected).decode().strip() or '0')

        version = self.read_version() + 1
        if version >= contract.VERSION_LIMIT:
            raise Failure('version-exhausted')
        self.write_version(version)
        self.snapshot_document(selected, inbox / 'snapshot.json', version)
        with open(inbox / 'run.json', 'wb') as stream:
            self._run([self.jq, '-n', '--argjson', 'total', str(count),
                       '--argjson', 'batches', str(batch),
                       '--argjson', 'selected', str(selected_count),
                       '--argjson', 'version', str(version),
                       '{version:$version,total_nodes:$total,batches:$batches,'
                       'selected_nodes:$selected}'], stdout=stream)

        self._publish = Path(tempfile.mkdtemp(prefix='.snapshot.', dir=str(self.out)))
        for name in ('snapshot', 'devices', 'rules', 'run'):
            target = self._publish / (name + '.json')
            shutil.copyfile(inbox / (name + '.json'), target)
            os.chmod(target, 0o600)
        for kind in ('snapshot', 'devices', 'rules'):
            if not self.validate_doc(kind, self._publish / (kind + '.json')):
                raise Failure('invalid-publication')
        if not self._jq_check(['--argjson', 'ver', str(version), RUN_SUMMARY],
                              in_path=self._publish / 'run.json'):
            raise Failure('invalid-publication')
        self.commit(version)

    def check_batch(self, directory, measurements):
        try:
            rc = int((directory / 'rc').read_text(encoding='utf-8').strip())
        except (OSError, ValueError):
            raise Failure('sampling-fault')
        if rc != 0:
            try:
                lines = (directory / 'sample.err').read_text(
                    encoding='utf-8', errors='replace').splitlines()
            except OSError:
                lines = []
            if not lines or lines[-1].strip() != 'sample: no-eligible-measurements':
                raise Failure('sampling-fault')
        measurements_json = directory / 'out' / 'measurements.json'
        if not self._jq_check(['--slurpfile', 'n', str(directory / 'nodes'), MEASUREMENT_SHAPE],
                              in_path=measurements_json):
            raise Failure('invalid-measurements')
        if rc != 0 and not self._jq_check([MEASUREMENT_ALL_INELIGIBLE], in_path=measurements_json):
            raise Failure('sampling-fault')
        with open(measurements, 'ab') as out_stream:
            result = subprocess.run([self.jq, '-c', '.[]', str(measurements_json)],
                                    stdin=subprocess.DEVNULL, stdout=out_stream,
                                    stderr=subprocess.DEVNULL, env=self.env)
        if result.returncode:
            raise Failure('invalid-measurements')

    def read_version(self):
        try:
            raw = self.version_file.read_text(encoding='utf-8').strip()
        except OSError:
            raise Failure('missing-version-file')
        if not raw.isdigit():
            raise Failure('invalid-version')
        if len(raw) > contract.VERSION_MAX_DIGITS:
            raise Failure('version-exhausted')
        return int(raw)

    def write_version(self, version):
        parent = self.version_file.parent
        fd, tmp = tempfile.mkstemp(prefix='.version-', dir=str(parent))
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as stream:
                stream.write('%d\n' % version)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(tmp, self.version_file)
            dfd = os.open(str(parent), os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise Failure('version-write')

    def commit(self, version):
        stage = str(self._publish)
        target = os.path.join(str(self.out), 'v%d' % version)
        for name in ('snapshot', 'devices', 'rules', 'run'):
            fd = os.open(os.path.join(stage, name + '.json'), os.O_RDONLY | os.O_NOFOLLOW)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        fd = os.open(stage, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        libc = ctypes.CDLL(None, use_errno=True)
        renameat2 = libc.renameat2
        renameat2.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                              ctypes.c_char_p, ctypes.c_uint)
        # Linux renameat2 NOREPLACE: an existing version directory is never
        # replaced, not even when it is empty.
        if renameat2(-100, os.fsencode(stage), -100, os.fsencode(target), 1):
            raise Failure('publish')
        self._publish = None
        fd = os.open(str(self.out), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def build(config, devices, rules, sources, work, out, version_file, batch_size, parallel):
    for label, path in (('sources', sources), ('work', work), ('out', out)):
        if not Path(path).is_dir():
            raise Failure('missing-directory')
    version_file = Path(version_file)
    if not version_file.is_file() or version_file.is_symlink():
        raise Failure('missing-version-file')
    try:
        gates.safe_output_dir(out)
    except gates.GateError:
        raise Failure('unsafe-output-directory')
    lock_fd = os.open(str(version_file) + '.lock', os.O_CREAT | os.O_WRONLY, 0o600)
    try:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
        except OSError:
            raise Failure('version-lock-failed')
        builder = Build(config, devices, rules, sources, work, out, version_file,
                        batch_size, parallel)
        try:
            builder.run()
        finally:
            builder.cleanup()
    finally:
        os.close(lock_fd)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Build one snapshot bundle.')
    parser.add_argument('--config', required=True)
    parser.add_argument('--devices', required=True)
    parser.add_argument('--rules', required=True)
    parser.add_argument('--sources', required=True)
    parser.add_argument('--work', required=True)
    parser.add_argument('--out', required=True)
    parser.add_argument('--version-file', required=True)
    parser.add_argument('--batch-size', type=int)
    parser.add_argument('--parallel', type=int)
    args = parser.parse_args(argv)
    try:
        cfg = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('distributor: internal-error', file=sys.stderr)
        print(str(exc), file=sys.stderr)
        return 1
    batch_size = args.batch_size if args.batch_size is not None else int(cfg.get('snapshot.batch_size'))
    parallel = args.parallel if args.parallel is not None else int(cfg.get('snapshot.parallel'))
    if not 1 <= batch_size <= 128 or not 1 <= parallel <= 128:
        print('distributor: arguments', file=sys.stderr)
        return 1
    try:
        build(cfg, args.devices, args.rules, args.sources, args.work, args.out,
              args.version_file, batch_size, parallel)
    except Failure as exc:
        print('distributor: %s' % exc.code, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        print('distributor: internal-error', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
