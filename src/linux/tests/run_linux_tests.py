#!/usr/bin/env python3
"""Stage-B test driver for the Linux v1.1 package.

Every case runs in its own sandbox under /tmp/opencode/v11-c-linux/<name>. No
device, real service or system path is touched: systemctl, xray, curl and sync
are local fakes, the "service" is a small python process that binds the
generation's health port so the /proc listener-ownership checks are exercised
for real. Teardown only kills the pid this case started and the suite only
removes its own sandbox root.

Run:  python3 -B src/linux/tests/run_linux_tests.py [--only SUBSTRING]
"""
import argparse
import fcntl
import hashlib
import json
import os
import platform
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
LINUX = HERE.parent                       # deliver-v11/src/linux
COMMON = LINUX.parent / 'common'
DISTRIBUTOR = LINUX.parent / 'distributor'
LIBV11 = DISTRIBUTOR / 'lib' / 'v11'
BASE = Path(os.environ.get('V11_TEST_BASE', '/tmp/opencode/v11-c-linux'))
REAL_JQ = shutil.which('jq') or '/usr/bin/jq'
REAL_TIMEOUT = shutil.which('timeout') or '/usr/bin/timeout'
REAL_FLOCK = shutil.which('flock') or '/usr/bin/flock'
HOST_ARCH = {'x86_64': 'amd64', 'amd64': 'amd64',
             'aarch64': 'arm64', 'arm64': 'arm64'}.get(platform.machine())

sys.path.insert(0, str(LIBV11))
import publish  # noqa: E402

PASS = 0
FAIL = 0
FAILURES = []
SUITE = ''


def att(seed):
    d = hashlib.sha256(str(seed).encode()).hexdigest()
    return '%s-%s-4%s-%s%s-%s' % (d[0:8], d[8:12], d[13:16],
                                  '89ab'[int(d[16], 16) % 4], d[17:20], d[20:32])


def free_port():
    s = socket.socket()
    s.bind(('127.0.0.1', 0))
    port = s.getsockname()[1]
    s.close()
    return port


FAKE_XRAY = r'''#!/usr/bin/env python3
import sys, os, json, socket, time, signal
args = sys.argv[1:]
if args and args[0] == 'version':
    print('fake xray 0.0'); sys.exit(0)
if 'run' not in args:
    sys.exit(0)
cfg = None
for i, a in enumerate(args):
    if a in ('-config', '-c') and i + 1 < len(args):
        cfg = args[i + 1]
    elif a.startswith('-config=') or a.startswith('-c='):
        cfg = a.split('=', 1)[1]
if not cfg or not os.path.isfile(cfg):
    sys.exit(2)
try:
    doc = json.load(open(cfg))
except Exception:
    sys.exit(3)
cfglog = os.environ.get('FAKE_XRAY_CONFIG_LOG')
if cfglog:
    try:
        with open(cfglog, 'a') as fh:
            fh.write(json.dumps(doc, separators=(',', ':')) + '\n')
    except OSError:
        pass
if '-test' in args:
    sys.exit(0)
ports = []
for inb in (doc.get('inbounds') or []):
    if isinstance(inb, dict) and isinstance(inb.get('port'), int):
        ports.append(inb.get('port'))
socks = []
for port in ports:
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(('127.0.0.1', port))
    sock.listen(32)
    socks.append(sock)
ready = os.environ.get('FAKE_READY_FILE')
if ready:
    try:
        open(ready, 'w').close()
    except OSError:
        pass
def _stop(*_):
    sys.exit(0)
signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGINT, _stop)
while True:
    time.sleep(1)
'''

# The fake reads the *rendered* unit (and drop-in directory): ExecStart must run
# xray with ${PM_XRAY_CONFIG} and EnvironmentFile must point at the package's
# target env, whose value must name an existing config.
FAKE_SYSTEMCTL = r'''#!/bin/sh
dir=${FAKE_SD_DIR:?}
pidf=$dir/pid
ready=$dir/ready
log=$dir/log
printf '%s\n' "$*" >> "$log" 2>/dev/null || :
alive() { [ -f "$pidf" ] && kill -0 "$(cat "$pidf")" 2>/dev/null; }
unit_files() {
    [ -n "${FAKE_XRAY_UNIT_FILE:-}" ] && printf '%s\n' "$FAKE_XRAY_UNIT_FILE"
    if [ -n "${FAKE_DROPIN_DIR:-}" ]; then
        for f in "$FAKE_DROPIN_DIR"/*.conf; do [ -f "$f" ] && printf '%s\n' "$f"; done
    fi
}
unit_ok() {
    found_exec= found_env= found_bin=
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        if grep -q '^ExecStart=.*-config \${PM_XRAY_CONFIG}' "$f"; then
            found_exec=1
            line=$(sed -n 's/^ExecStart=//p' "$f" | sed -n '1p')
            set -- $line
            found_bin=$1
        fi
        ef=$(sed -n 's/^EnvironmentFile=-//p' "$f" | sed -n '1p')
        [ -n "$ef" ] && found_env=$ef
    done <<EOF
$(unit_files)
EOF
    [ "$found_exec" = 1 ] || { printf 'unit-bad-exec\n' >> "$log"; return 1; }
    [ "$found_bin" = "${FAKE_XRAY_BIN:-}" ] || { printf 'unit-bad-bin\n' >> "$log"; return 1; }
    [ -n "$found_env" ] || { printf 'unit-bad-env\n' >> "$log"; return 1; }
    [ "$found_env" = "${FAKE_TARGET_ENV:?}" ] || { printf 'unit-bad-envpath\n' >> "$log"; return 1; }
    CFG=$(sed -n 's/^PM_XRAY_CONFIG=//p' "$found_env" | sed -n '1p')
    [ -n "$CFG" ] && [ -f "$CFG" ] || { printf 'unit-bad-config\n' >> "$log"; return 1; }
    printf 'unit-ok\n' >> "$log"
}
start() {
    if alive; then return 0; fi
    unit_ok || return 1
    rm -f "$ready"
    FAKE_READY_FILE=$ready "$FAKE_XRAY_BIN" run -config "$CFG" >/dev/null 2>&1 &
    echo $! > "$pidf"
    i=0
    while [ $i -lt 50 ]; do
        [ -f "$ready" ] && return 0
        alive || return 1
        i=$((i + 1)); sleep 0.1
    done
    return 0
}
stop() {
    [ "${FAKE_STOP_FAIL:-0}" = 1 ] && return 1
    if [ -f "$pidf" ]; then
        p=$(cat "$pidf")
        kill "$p" 2>/dev/null || :
        i=0
        while kill -0 "$p" 2>/dev/null && [ $i -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
        kill -9 "$p" 2>/dev/null || :
    fi
    rm -f "$pidf" "$ready"
}
case $1 in
    --version) echo 'systemd 255 (fake)'; exit 0 ;;
    daemon-reload|reset-failed) exit 0 ;;
    is-enabled) echo disabled; exit 0 ;;
    is-active)
        if [ "${FAKE_ISACTIVE_FAIL:-0}" = 1 ]; then
            printf 'Failed to connect to bus: No such file or directory\n' >&2
            exit 1
        fi
        if [ "$2" = --quiet ]; then
            if alive || [ "${FAKE_ADOPT_ACTIVE:-0}" = 1 ]; then exit 0; fi
            exit 3
        fi
        if alive || [ "${FAKE_ADOPT_ACTIVE:-0}" = 1 ]; then echo active; exit 0; fi
        echo inactive; exit 3 ;;
    show)
        n=0
        [ -f "$dir/show.count" ] && n=$(cat "$dir/show.count")
        n=$((n + 1)); echo "$n" > "$dir/show.count"
        if [ "${FAKE_SHOW_SWITCH:-0}" = 1 ] && [ "$n" -ge 2 ]; then
            stop >/dev/null 2>&1
            echo 0; exit 0
        fi
        if alive; then cat "$pidf"; else echo 0; fi
        exit 0 ;;
    start|enable)
        shift; [ "$1" = --now ] && shift
        start; exit $? ;;
    stop|disable)
        shift; [ "$1" = --now ] && shift
        stop; exit $? ;;
    restart)
        [ "${FAKE_RESTART_FAIL:-0}" = 1 ] && exit 1
        stop; start; exit $? ;;
    *) exit 0 ;;
esac
'''

FAKE_CURL = r'''#!/bin/sh
url=
for a in "$@"; do url=$a; done
code=${FAKE_CURL_CODE:-204}
if [ -n "${FAKE_CURL_SITE_MATCH:-}" ] && [ -n "${FAKE_CURL_SITE_CODE:-}" ]; then
    case $url in
        *"$FAKE_CURL_SITE_MATCH"*) code=$FAKE_CURL_SITE_CODE ;;
    esac
fi
if [ -n "${FAKE_CURL_COUNT_FILE:-}" ]; then
    n=0
    [ -f "$FAKE_CURL_COUNT_FILE" ] && n=$(cat "$FAKE_CURL_COUNT_FILE" 2>/dev/null || echo 0)
    case $n in ''|*[!0-9]*) n=0 ;; esac
    printf '%s\n' "$((n + 1))" > "$FAKE_CURL_COUNT_FILE"
    if [ -n "${FAKE_CURL_FAIL_FIRST:-}" ] && [ "$n" -lt "$FAKE_CURL_FAIL_FIRST" ]; then
        code=500
    fi
fi
printf '%s' "$code"
exit 0
'''

FAKE_SS = '#!/bin/sh\nexit 0\n'

# The transaction now ranks the snapshot on the device (platform_measure ->
# core/sample.sh -> score.jq). Tests never probe the network: the packaged
# sampler is replaced by this double, which records its argv and publishes a
# fixture measurement array. V11_SAMPLE_FILE selects the fixture,
# V11_SAMPLE_FAIL=1 makes the measurement fail.
FAKE_SAMPLE = r'''#!/bin/sh
[ -n "${V11_SAMPLE_LOG:-}" ] && printf '%s\n' "$*" >> "$V11_SAMPLE_LOG"
if [ "${V11_SAMPLE_FAIL:-0}" = 1 ]; then
    printf '%s\n' 'sample: fake failure' >&2
    exit 1
fi
inbox= out= state= work= shardval=
while [ "$#" -ge 2 ]; do
    case $1 in
        --inbox) inbox=$2 ;;
        --out) out=$2 ;;
        --state) state=$2 ;;
        --work) work=$2 ;;
        --shard) shardval=$2 ;;
    esac
    shift 2
done
[ -n "$inbox" ] && [ -n "$out" ] || exit 2
[ -n "${V11_SAMPLE_FILE:-}" ] && [ -f "$V11_SAMPLE_FILE" ] || exit 1
[ -n "${V11_SAMPLE_ENV_LOG:-}" ] && printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$shardval" "$SAMPLE_PORT_WINDOW_START" "$SAMPLE_PORT_WINDOW_END" \
    "$PM_SAMPLE_BUDGET" "$state" "$work" >> "$V11_SAMPLE_ENV_LOG"
mkdir -p -- "$out" || exit 1
[ -n "$shardval" ] || shardval=0/1
idx=${shardval%%/*} k=${shardval#*/}
if [ -f "$inbox/plan.json" ]; then
    # Joint comparison plan: map each union path back to the published node
    # tag the fixture measures, and fall back to an ineligible row for a path
    # that only the old generation carried.
    "${JQ:-jq}" -nc --slurpfile fx "$V11_SAMPLE_FILE" \
        --argjson i "$idx" --argjson k "$k" --slurpfile plan "$inbox/plan.json" '
        ($fx[0] | map({key:.tag, value:.}) | from_entries) as $by
        | ([$plan[0].pools[].new[] | {key:.path, value:.tag}] | from_entries) as $newmap
        | [$plan[0].snapshot.nodes[] as $n
           | ($newmap[$n.tag]) as $orig | $by[$orig] as $row
           | {tag:$n.tag, measured:true,
              eligible:(if $row == null then false else ($row.eligible // false) end),
              reliability:(if $row == null then 0
                           else ($row.reliability //
                                 (if ($row.eligible // false) then 1 else 0 end)) end),
              rtt:(if $row == null then null else ($row.rtt // null) end),
              speed:(if $row == null then null else ($row.speed // null) end),
              country:(if $row == null then "" else ($row.country // "") end),
              sites:(if $row == null then {} else ($row.sites // {}) end)}]
        | [to_entries[] | select((.key % $k) == $i) | .value]
        ' > "$out/measurements.json" || exit 1
else
    # Direct hook test: the inbox snapshot already carries the measured tags.
    "${JQ:-jq}" -c --slurpfile fx "$V11_SAMPLE_FILE" \
        --argjson i "$idx" --argjson k "$k" '
        ($fx[0] | map({key:.tag, value:.}) | from_entries) as $by
        | [.nodes[] as $n | $by[$n.tag] as $row
           | {tag:$n.tag, measured:true,
              eligible:(if $row == null then false else ($row.eligible // false) end),
              reliability:(if $row == null then 0
                           else ($row.reliability //
                                 (if ($row.eligible // false) then 1 else 0 end)) end),
              rtt:(if $row == null then null else ($row.rtt // null) end),
              speed:(if $row == null then null else ($row.speed // null) end),
              country:(if $row == null then "" else ($row.country // "") end),
              sites:(if $row == null then {} else ($row.sites // {}) end)}]
        | [to_entries[] | select((.key % $k) == $i) | .value]
        ' "$inbox/snapshot.json" > "$out/measurements.json" || exit 1
fi
'''

FAKE_SYNC_FAIL = '''#!/bin/sh
echo "sync: Input/output error" >&2
exit 1
'''


class Case:
    def __init__(self, name):
        self.name = name
        self.root = BASE / name
        if self.root.exists():
            shutil.rmtree(self.root)
        self.bundle = self.root / 'bundle'
        self.prefix = self.root / 'prefix'
        self.state = self.root / 'prefix' / 'state'
        self.inbox = self.root / 'prefix' / 'inbox'
        self.log = self.root / 'log'
        self.units = self.root / 'units'
        self.logrotate = self.root / 'logrotate'
        self.bin = self.root / 'bin'
        self.tmp = self.root / 'tmp'
        self.sd = self.root / 'fakesd'
        for d in (self.units, self.logrotate, self.bin, self.tmp, self.sd):
            d.mkdir(parents=True)
        self.health_port = free_port()
        self.device = 'dev1'
        self.engine = '1.1.0-dev.B'
        self.measurements = self.root / 'sample-measurements.json'
        self._build_bundle()
        self._fake_tools()
        self.conf = self.root / 'package.conf'
        self._write_conf()

    # -- fixtures -------------------------------------------------------
    def _build_bundle(self):
        shutil.copytree(LINUX, self.bundle,
                        ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
        # No test may probe the network: the packaged sampler is a recording
        # double, installed through the same manifest as the real one.
        sample = self.bundle / 'core' / 'sample.sh'
        sample.write_text(FAKE_SAMPLE)
        sample.chmod(0o755)
        (self.bundle / 'VERSION').write_text(self.engine + '\n')
        regen_manifest(self.bundle)

    def _fake_tools(self):
        def w(name, body, mode=0o755):
            p = self.bin / name
            p.write_text(body)
            p.chmod(mode)
            return p
        self.xray = w('fake_xray', FAKE_XRAY)
        self.systemctl = w('fake_systemctl', FAKE_SYSTEMCTL)
        self.curl = w('fake_curl', FAKE_CURL)
        self.ss = w('fake_ss', FAKE_SS)

    def _fake_vendor(self):
        """A small stand-in for vendor/linux/<arch>.

        The bundled-install tests are about *where* the payload lands and how
        the installed configuration names it, not about the 90 MB upstream
        binaries, so the vendor tree is three scripts that behave like the real
        ones (xray/jq/curl) plus two asset fixtures.
        """
        if HOST_ARCH is None:
            return None
        vendor = self.bundle / 'vendor' / 'linux' / HOST_ARCH
        if vendor.is_dir():
            return vendor
        vendor.mkdir(parents=True)
        (vendor / 'jq').write_text('#!/bin/sh\nexec %s "$@"\n' % shlex.quote(REAL_JQ))
        (vendor / 'curl').write_text(FAKE_CURL)
        (vendor / 'xray').write_text(FAKE_XRAY)
        (vendor / 'geoip.dat').write_text('geoip-fixture\n')
        (vendor / 'geosite.dat').write_text('geosite-fixture\n')
        for name in ('jq', 'curl', 'xray'):
            (vendor / name).chmod(0o755)
        regen_manifest(self.bundle)
        return vendor

    def system_path_config(self, fixtures=True):
        """A configuration that names system paths for every binary.

        That is what the shipped example used to say, and it is the case that
        used to block a first install. The "system" files are fixtures under
        the case root: they have the same meaning (a destination outside
        PREFIX) without this suite ever writing to the real /usr/bin.
        ``fixtures=False`` leaves the destination directory empty, which is how
        an old-layout installation created those paths in the first place.
        """
        sysbin = self.root / 'usr-bin'
        sysbin.mkdir(exist_ok=True)
        if fixtures:
            # Different bytes from the vended jq but still a working jq, so the
            # old-layout install (--replace-binaries) can run its schema check.
            (sysbin / 'jq').write_text(
                '#!/bin/sh\n# host jq\nexec %s "$@"\n' % shlex.quote(REAL_JQ))
            (sysbin / 'curl').write_text('#!/bin/sh\necho system curl 0.0\n')
            for name in ('jq', 'curl'):
                (sysbin / name).chmod(0o755)
        conf = self.conf.read_text()
        conf = conf.replace('JQ_BIN=%s' % REAL_JQ, 'JQ_BIN=%s' % (sysbin / 'jq'))
        conf = conf.replace('CURL_BIN=%s' % self.curl, 'CURL_BIN=%s' % (sysbin / 'curl'))
        conf = conf.replace('XRAY_BIN=%s' % self.xray, 'XRAY_BIN=%s' % (sysbin / 'xray'))
        path = self.root / 'package.conf.system'
        path.write_text(conf)
        path.chmod(0o600)
        return path, sysbin

    def _write_conf(self):
        p = self.prefix / 'config'
        base = p / 'base.json'
        conf = '\n'.join([
            'PREFIX=%s' % self.prefix,
            'STATE_DIR=%s' % self.state,
            'INBOX_DIR=%s' % self.inbox,
            'LOG_DIR=%s' % self.log,
            'XRAY_CONFIG=%s' % (self.root / 'xray-config.json'),
            'BASE_CONFIG=%s' % base,
            'XRAY_ASSET_DIR=%s' % (self.root / 'assets'),
            'XRAY_ASSET_DROPIN=%s' % (self.units / 'xray.service.d' / '10-proxy-manager-assets.conf'),
            'XRAY_BIN=%s' % self.xray,
            'JQ_BIN=%s' % REAL_JQ,
            'CURL_BIN=%s' % self.curl,
            'SS_BIN=%s' % self.ss,
            'TIMEOUT_BIN=%s' % REAL_TIMEOUT,
            'FLOCK_BIN=%s' % REAL_FLOCK,
            'SYSTEMCTL_BIN=%s' % self.systemctl,
            'SYSTEMD_UNIT_DIR=%s' % self.units,
            'LOGROTATE_DIR=%s' % self.logrotate,
            'XRAY_UNIT=xray.service',
            'UNIT_PREFIX=proxy-package',
            'PLATFORM=linux',
            'GUARD_TICK=300',
            'SAMPLE_PORT_WINDOW_START=18000',
            'SAMPLE_PORT_WINDOW_END=30000',
        ]) + '\n'
        self.conf.write_text(conf)
        self.conf.chmod(0o600)

    def env(self, extra=None):
        e = clean_env()
        e.update({
            'TMPDIR': str(self.tmp),
            'FAKE_SD_DIR': str(self.sd),
            'FAKE_XRAY_UNIT_FILE': str(self.units / 'xray.service'),
            'FAKE_DROPIN_DIR': str(self.units / 'xray.service.d'),
            'FAKE_TARGET_ENV': str(self.state / 'xray-target.env'),
            'FAKE_XRAY_BIN': str(self.xray),
            'FAKE_READY_FILE': str(self.sd / 'ready'),
            'V11_SAMPLE_FILE': str(self.measurements),
        })
        e.pop('PM_FAIL_AT', None)
        if extra:
            e.update({k: str(v) for k, v in extra.items()})
        return e

    def install(self, extra=(), env_extra=None, conf=None, with_binaries=False,
                default_binaries=False, fault=None):
        opts = ['--config', str(conf or self.conf), '--device', self.device]
        if default_binaries:
            pass                      # no flag: the documented default
        elif with_binaries:
            opts.append('--with-binaries')
        else:
            opts.append('--without-binaries')
        opts += list(extra)

        def run(cmd):
            return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=self.env(env_extra), text=True, timeout=120)

        script = self.bundle / 'bin' / 'install.sh'
        if fault is None:
            return run(['sh', str(script)] + opts)
        text = faulted_script('bin/install.sh', script.read_text(),
                              INSTALL_FAULT_PATCHES[fault])
        return subprocess.run(
            ['sh', '-s', '--'] + opts, input=text, cwd=str(self.bundle / 'bin'),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env=self.env(env_extra), text=True, timeout=120)

    def apply(self, args=('--published',), env_extra=None):
        cmd = ['sh', str(self.prefix / 'bin' / 'apply.sh')] + list(args)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def guard(self, tick='300'):
        cmd = ['sh', str(self.prefix / 'platform' / 'linux' / 'guard.sh'),
               '--tick', tick, '--once']
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(), text=True, timeout=120)

    def uninstall(self, env_extra=None):
        cmd = ['sh', str(self.prefix / 'bin' / 'uninstall.sh')]
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def upgrade(self, source=None, env_extra=None, dry=False, fault=None):
        """Run the NEW bundle's upgrade entry against the installed prefix."""
        src = Path(source) if source else self.bundle
        cmd = ['sh', str(src / 'bin' / 'upgrade.sh'),
               '--source', str(src), '--prefix', str(self.prefix)]
        if dry:
            cmd.append('--dry-run')

        def run():
            return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=self.env(env_extra), text=True, timeout=120)

        if fault is None:
            return run()
        return with_script_fault(src, 'bin/upgrade.sh',
                                 UPGRADE_FAULT_PATCHES[fault], run)

    def status(self, args=()):
        cmd = ['sh', str(self.prefix / 'bin' / 'status.sh')] + list(args)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(), text=True, timeout=120)

    # -- publishing -----------------------------------------------------
    def make_source(self, version=2, health_port=None, pools=None, sites=None):
        src = self.root / 'src'
        src.mkdir(exist_ok=True)
        snap_hash = '%012x' % version
        snapshot = {
            'schema_version': 1, 'snapshot_id': 'v%d-%s' % (version, snap_hash),
            'version': version, 'content_hash': snap_hash,
            'generated_at': '2026-11-30T00:00:00Z',
            'nodes': [{'tag': 'n1', 'source_id': 's1', 'digest': '0' * 64,
                       'retained': True,
                       'outbound': {'tag': 'n1', 'protocol': 'vless',
                                    'settings': {'vnext': [{
                                        'address': '192.0.2.%d' % version, 'port': 443,
                                        'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                                   'encryption': 'none'}]}]},
                                    'streamSettings': {'network': 'tcp'}}}],
        }
        (src / 'snapshot.json').write_text(json.dumps(snapshot, separators=(',', ':')) + '\n')
        site_results = dict({'openai': True}, **(sites or {}))
        (src / 'run.json').write_text(json.dumps([
            {'tag': 'n1', 'eligible': True, 'score': 1.0, 'country': 'US',
             'sites': site_results}],
            separators=(',', ':')) + '\n')
        # The device-local fixture the sampler double publishes. It is a real
        # score.jq input (rtt/speed/reliability/eligible), deliberately distinct
        # from run.json (a different country), so the tests can tell which one
        # reached build.jq.
        self.measurements.write_text(json.dumps([
            {'tag': 'n1', 'eligible': True, 'rtt': 20.0, 'speed': 100.0,
             'reliability': 1.0, 'country': 'DE', 'sites': site_results}],
            separators=(',', ':')) + '\n')
        (src / 'rules.json').write_text(json.dumps({
            'schema_version': 1,
            'probe': {'latency_url': 'https://x/', 'download_url': 'https://x/',
                      'download_bytes': 1, 'download_rounds': 1,
                      'country_url': 'https://x/', 'protected_rounds': 1},
            'pools': list(pools or []), 'default_pool': {'name': 'auto', 'take': 4}},
            separators=(',', ':')) + '\n')
        self.snapshot_id = snapshot['snapshot_id']
        self.device_entry = {
            'id': self.device, 'platform': 'linux', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'localhost'},
            'commands': {'apply': 'apply'},
            'paths': {'config': str(self.root / 'xray-config.json'),
                      'state': str(self.state), 'package': str(self.prefix),
                      'jq': REAL_JQ},
            'health_port': health_port or self.health_port,
            'inbounds': [], 'owner_rules': [], 'dns': {},
        }
        return src

    def publish(self, src, attempt=None):
        attempt = attempt or att(self.name)
        (self.inbox).mkdir(parents=True, exist_ok=True)
        dest = self.inbox / ('bundle-%s-%s' % (self.snapshot_id, attempt))
        publish.build_device_bundle(str(src), self.device_entry, self.engine,
                                    attempt, str(dest))
        self.attempt = attempt
        return attempt

    # -- assertions -----------------------------------------------------
    def check(self, label, cond, detail=''):
        global PASS, FAIL
        full = '%s/%s' % (SUITE, label)
        if cond:
            PASS += 1
            print('PASS %s' % full)
        else:
            FAIL += 1
            FAILURES.append(full)
            print('FAIL %s  %s' % (full, detail))

    def teardown(self):
        pidf = self.sd / 'pid'
        if pidf.exists():
            try:
                os.kill(int(pidf.read_text().strip()), 9)
            except (ValueError, ProcessLookupError, PermissionError):
                pass
            pidf.unlink(missing_ok=True)


def regen_manifest(tree):
    lines = []
    for path in sorted(Path(tree).rglob('*')):
        if path.is_dir():
            continue
        rel = path.relative_to(tree).as_posix()
        if rel == 'MANIFEST.sha256':
            continue
        data = path.read_bytes()
        lines.append('%s %s %s' % (hashlib.sha256(data).hexdigest(),
                                   format(stat.S_IMODE(path.stat().st_mode), 'o'), rel))
    (Path(tree) / 'MANIFEST.sha256').write_text('\n'.join(lines) + '\n')


def sha_file(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

INSTALL_FAULT_PATCHES = {
    'after-payload': [('    # --- device id ----------------------------------------------------------\n', "    die 'injected failure after payload (test hook)'\n    # --- device id ----------------------------------------------------------\n")],
    'before-manifest': [('    sort -o "$NEXT_MANIFEST" "$NEXT_MANIFEST" || die \'cannot sort installation record\'\n', '    die \'injected failure before the installation record (test hook)\'\n    sort -o "$NEXT_MANIFEST" "$NEXT_MANIFEST" || die \'cannot sort installation record\'\n')],
    'after-start': [('    TXN_COMMITTED=yes\n', "    die 'injected failure after service start (test hook)'\n    TXN_COMMITTED=yes\n")],
    'before-publish': [('txn_publish_file() { # SRC DST MODE\n    _tpf_src=$1 _tpf_dst=$2 _tpf_mode=$3\n', 'txn_publish_file() { # SRC DST MODE\n    _tpf_src=$1 _tpf_dst=$2 _tpf_mode=$3\n    if absent "$_tpf_dst"; then\n        if cp -- "$_tpf_src" "$_tpf_dst" 2>/dev/null; then\n            txn_log "F $_tpf_dst"\n        fi\n    fi\n')],
    'before-replace': [('    _trf_src=$1 _trf_dst=$2 _trf_mode=$3\n    regular "$_trf_dst" || die "refusing to replace non-regular path: $_trf_dst"\n', '    _trf_src=$1 _trf_dst=$2 _trf_mode=$3\n    regular "$_trf_dst" || die "refusing to replace non-regular path: $_trf_dst"\n    if [ -e "$_trf_dst" ]; then\n        printf \'\\n# injected edit\\n\' >> "$_trf_dst" 2>/dev/null || :\n    fi\n')],
    'adopt-capture-change': [('            adopt_rec=$(adopt_capture_unit "$unit_path") || die \'cannot record adopted Xray unit\'\n', '            adopt_rec=$(adopt_capture_unit "$unit_path") || die \'cannot record adopted Xray unit\'\n            mkdir -p -m 0755 -- "$XRAY_ADOPT_DROPIN_DIR" 2>/dev/null || :\n            : > "$XRAY_ADOPT_DROPIN_DIR/99-injected.conf" 2>/dev/null || :\n')],
}

UPGRADE_FAULT_PATCHES = {
    'after-replace': [(
        "# Prove the replaced set before recording success.\n",
        "fail_upgrade 'injected failure after replacement (test hook)'\n"
        "# Prove the replaced set before recording success.\n",
    )],
    'rollback': [
        (
            "rollback() {\n    rb_ok=1\n",
            "rollback() {\n    return 1\n    rb_ok=1\n",
        ),
        (
            "# Prove the replaced set before recording success.\n",
            "fail_upgrade 'injected failure with an unconfirmed rollback (test hook)'\n"
            "# Prove the replaced set before recording success.\n",
        ),
    ],
    'before-replace': [(
        "    # Re-prove the target immediately before the swap: the pre-CAS read and this\n",
        "    if [ -e \"$dst\" ]; then\n"
        "        printf '\\n# injected edit\\n' >> \"$dst\" 2>/dev/null || :\n"
        "    fi\n"
        "    # Re-prove the target immediately before the swap: the pre-CAS read and this\n",
    )],
}


def faulted_script(rel, text, patches):
    for old, new in patches:
        if old not in text:
            raise AssertionError('fault anchor missing in %s: %r' % (rel, old))
        text = text.replace(old, new, 1)
    return text


def with_script_fault(tree, rel, patches, action):
    """Apply a test-only fault to a copied bundle script, then restore it.

    The production entry points carry no environment-controlled fault hooks;
    tests patch their private bundle copy and keep its manifest in sync.
    """
    path = Path(tree) / rel
    original = path.read_bytes()
    path.write_text(faulted_script(rel, path.read_text(), patches))
    regen_manifest(tree)
    try:
        return action()
    finally:
        path.write_bytes(original)
        regen_manifest(tree)




def read_conf(path):
    """KEY=VALUE view of a rendered configuration (comments dropped)."""
    values = {}
    for line in Path(path).read_text().splitlines():
        if not line or line.startswith('#') or '=' not in line:
            continue
        key, value = line.split('=', 1)
        values[key] = value
    return values


def manifest_rows(case):
    path = case.state / 'installed.manifest'
    rows = {}
    if not path.exists():
        return rows
    for line in path.read_text().splitlines():
        parts = line.split(' ')
        if len(parts) != 6:
            continue
        rows[parts[2]] = parts
    return rows


def tree_snapshot(root):
    """Every path under root with mode, size, symlink target and content hash."""
    snap = {}
    root = Path(root)
    if not root.exists():
        return snap
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + filenames):
            p = Path(dirpath) / name
            rel = str(p.relative_to(root))
            st = p.lstat()
            if stat.S_ISLNK(st.st_mode):
                snap[rel] = ('link', os.readlink(p))
            elif stat.S_ISDIR(st.st_mode):
                snap[rel] = ('dir', stat.S_IMODE(st.st_mode))
            else:
                snap[rel] = ('file', stat.S_IMODE(st.st_mode),
                             hashlib.sha256(p.read_bytes()).hexdigest())
    return snap


def host_snapshot(case):
    """The host objects an install may touch (the fake system dir is not host)."""
    snap = {}
    for root in (case.prefix, case.units, case.logrotate):
        for rel, val in tree_snapshot(root).items():
            snap[str(root.relative_to(case.root)) + '/' + rel] = val
    return snap


def lock_hold(case):
    """Hold the package's kernel flock from this test process."""
    fd = os.open(str(case.state / 'apply.lock'), os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return fd


def release(fd):
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)


def test_sample_union_plan(c):
    """The private comparison directory keeps the untouched published snapshot
    beside the union plan; the sampler validates the publication, reproduces
    the exact plan, and refuses a union that was altered."""
    node = measure_node('n1', '192.0.2.9')
    node['digest'] = hashlib.sha256(
        json.dumps(node['outbound'], sort_keys=True,
                   separators=(',', ':')).encode()).hexdigest()
    content = {'schema_version': 1,
               'nodes': [{'tag': node['tag'], 'source_id': node['source_id'],
                          'digest': node['digest'], 'retained': node['retained']}]}
    chash = hashlib.sha256(json.dumps(content, sort_keys=True,
                                     separators=(',', ':')).encode()).hexdigest()[:12]
    snapshot = {'schema_version': 1, 'snapshot_id': 'v1-' + chash, 'version': 1,
                'content_hash': chash, 'generated_at': '2026-11-30T00:00:00Z',
                'nodes': [node]}
    rules = {'schema_version': 1,
             'probe': {'latency_url': 'https://x/', 'download_url': 'https://x/',
                       'download_bytes': 1, 'download_rounds': 1,
                       'country_url': 'https://x/', 'protected_rounds': 1},
             'pools': [], 'default_pool': {'name': 'auto', 'take': 4}}
    device = {'id': 'd1', 'platform': 'linux', 'enabled': True,
              'transport': {'method': 'ssh', 'host': 'localhost', 'port': 22,
                            'user': 'u', 'key': '/tmp/k', 'privilege': 'none'},
              'commands': {'apply': 'apply'},
              'paths': {'config': '/tmp/c', 'state': '/tmp/s',
                        'package': '/tmp/p', 'jq': str(REAL_JQ)},
              'health_port': 1}
    devices = {'schema_version': 1, 'devices': [device]}
    case = c.root / 'union-plan'
    case.mkdir()
    (case / 'state').mkdir(mode=0o700)
    inbox = case / 'inbox'
    inbox.mkdir()
    (inbox / 'published.json').write_text(
        json.dumps(snapshot, separators=(',', ':')) + '\n')
    (inbox / 'rules.json').write_text(
        json.dumps(rules, separators=(',', ':')) + '\n')
    (inbox / 'devices.json').write_text(
        json.dumps(devices, separators=(',', ':')) + '\n')
    (inbox / 'device.json').write_text(
        json.dumps(device, separators=(',', ':')) + '\n')
    (inbox / 'run.json').write_text('[]\n')
    (inbox / 'active.json').write_text('null\n')
    plan = subprocess.run(
        [REAL_JQ, '-n', '--arg', 'phase', 'prepare',
         '--slurpfile', 'snapshot', str(inbox / 'published.json'),
         '--slurpfile', 'active', str(inbox / 'active.json'),
         '--slurpfile', 'rules', str(inbox / 'rules.json'),
         '--slurpfile', 'device', str(inbox / 'device.json'),
         '-f', str(COMMON / 'core' / 'compare.jq')],
        capture_output=True, text=True)
    c.check('union/plan-prepares', plan.returncode == 0, plan.stderr[-300:])
    plan_doc = json.loads(plan.stdout)
    (inbox / 'plan.json').write_text(
        json.dumps(plan_doc, separators=(',', ':')) + '\n')
    (inbox / 'snapshot.json').write_text(
        json.dumps(plan_doc['snapshot'], separators=(',', ':')) + '\n')
    env = dict(os.environ)
    env.update({'JQ': REAL_JQ, 'XRAY': '/bin/false', 'CURL': '/bin/false',
                'SS': '/bin/true'})
    out = case / 'out'
    r = subprocess.run(
        ['sh', str(COMMON / 'core' / 'sample.sh'), '--inbox', str(inbox),
         '--out', str(out), '--work', str(case / 'work1'), '--device', 'd1',
         '--health-port', '1', '--state', str(case / 'state')],
        env=env, capture_output=True, text=True, timeout=120)
    c.check('union/sample-accepts-plan', r.returncode == 0, r.stderr[-400:])
    rows = [m['tag'] for m in
            json.loads((out / 'measurements.json').read_text())] \
        if (out / 'measurements.json').is_file() else []
    c.check('union/sample-union-tags', rows == ['probe-0'], rows)
    c.check('union/sample-keeps-published',
            (inbox / 'published.json').read_text() ==
            json.dumps(snapshot, separators=(',', ':')) + '\n')
    # Altering the private union breaks the reproduced plan and is refused
    # before any probe starts.
    bad = case / 'bad'
    shutil.copytree(inbox, bad)
    doc = json.loads((bad / 'snapshot.json').read_text())
    doc['nodes'][0]['outbound']['settings']['vnext'][0]['address'] = '198.51.100.1'
    (bad / 'snapshot.json').write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    r = subprocess.run(
        ['sh', str(COMMON / 'core' / 'sample.sh'), '--inbox', str(bad),
         '--out', str(case / 'badout'), '--work', str(case / 'work2'),
         '--device', 'd1', '--health-port', '1', '--state', str(case / 'state')],
        env=env, capture_output=True, text=True, timeout=120)
    c.check('union/sample-rejects-tamper', r.returncode != 0, r.stdout[-200:])
    c.check('union/sample-tamper-token', 'invalid-plan' in r.stderr, r.stderr[-300:])


def test_install_apply_uninstall(c):
    r = c.install()
    c.check('install/exit', r.returncode == 0, r.stderr[-400:])
    c.check('install/engine', (c.prefix / 'core' / 'apply-v11.sh').is_file())
    c.check('install/contract', (c.prefix / 'contract' / 'lock.sh').is_file())
    iid = (c.state / 'install-id').read_text().strip()
    c.check('install/install-id', len(iid) == 32 and all(ch in '0123456789abcdef' for ch in iid))
    rows = manifest_rows(c)
    unit = c.units / 'xray.service'
    c.check('install/unit-created', unit.is_file())
    c.check('install/unit-recorded', str(unit) in rows and rows[str(unit)][4] == 'package')
    c.check('install/manifest-install-id',
            all(v[3] == iid for v in rows.values()), 'some rows carry a different install id')
    bad_ident = [p for p, v in rows.items()
                 if not v[5] or v[5] != '%d:%d' % (os.stat(p).st_dev, os.stat(p).st_ino)]
    c.check('install/manifest-ident', not bad_ident, str(bad_ident[:3]))
    base = c.prefix / 'config' / 'base.json'
    c.check('install/base-generated', base.is_file())
    c.check('install/base-json', json.loads(base.read_text()).get('routing') is not None)
    c.check('install/sync-mode', (c.state / 'sync-mode').read_text().strip() in ('file', 'global'))
    params = (c.state / 'params').read_bytes()
    c.check('install/params', params == b'platform=linux\x00', params)
    log = (c.sd / 'log').read_text() if (c.sd / 'log').exists() else ''
    c.check('install/unit-parsed', 'unit-ok' in log, log[-300:])
    c.check('install/unit-not-rejected',
            not any(l.startswith('unit-bad') for l in log.splitlines()), log[-300:])
    c.check('install/enable-now', 'enable --now xray.service' in log, log[-300:])

    # publish + apply
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('apply/exit', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.check('apply/result', 'apply-v11: applied' in r.stdout, r.stdout)
    applied = json.loads((c.state / 'applied.json').read_text())
    c.check('apply/applied-result', applied.get('result') in ('applied', 'applied-degraded'))
    gen = applied['gen']
    cfg = c.state / 'generations' / gen / 'config.json'
    meta = json.loads((c.state / 'generations' / gen / 'meta.json').read_text())
    c.check('apply/gen-config', cfg.is_file())
    c.check('apply/config-mode', stat.S_IMODE(cfg.stat().st_mode) == 0o400)
    c.check('apply/config-sha', hashlib.sha256(cfg.read_bytes()).hexdigest() == meta['config_sha256'])
    statfile = c.state / 'service.stat'
    c.check('apply/service-stat', statfile.is_file() and 'pid=' in statfile.read_text())
    pid = int(dict(l.split('=', 1) for l in statfile.read_text().splitlines()
                   if '=' in l)['pid'])
    cmdline = Path('/proc/%d/cmdline' % pid).read_bytes().split(b'\0')
    c.check('apply/cmdline-has-config', str(cfg).encode() in cmdline)
    fd_targets = []
    try:
        fd_targets = [os.readlink('/proc/%d/fd/%s' % (pid, fd))
                      for fd in os.listdir('/proc/%d/fd' % pid)]
    except OSError:
        pass
    c.check('apply/socket-owned', any(t.startswith('socket:[') for t in fd_targets))
    log = (c.sd / 'log').read_text() if (c.sd / 'log').exists() else ''
    c.check('apply/restarted', 'restart xray.service' in log, log[-200:])

    # guard read-only tick
    before = sorted(p.name for p in (c.state / 'generations').iterdir())
    g = c.guard()
    c.check('guard/exit', g.returncode == 0, g.stderr[-300:])
    after = sorted(p.name for p in (c.state / 'generations').iterdir())
    c.check('guard/no-new-generation', before == after)

    # uninstall removes every recorded package object, keeps state
    package_paths = {p for p, v in rows.items() if v[4] == 'package'}
    u = c.uninstall()
    c.check('uninstall/exit', u.returncode == 0, u.stderr[-400:])
    still = [p for p in package_paths if os.path.exists(p) or os.path.islink(p)]
    c.check('uninstall/all-package-objects-removed', not still, str(still[:5]))
    c.check('uninstall/state-kept', (c.state / 'applied.json').exists())
    c.check('uninstall/manifest-removed', not (c.state / 'installed.manifest').exists())
    log = (c.sd / 'log').read_text() if (c.sd / 'log').exists() else ''
    c.check('uninstall/xray-stopped', 'disable --now xray.service' in log, log[-300:])
    for unit in ('proxy-package.service', 'proxy-package-apply.service',
                 'proxy-package.timer', 'xray.service'):
        c.check('uninstall/stopped-%s' % unit, 'disable --now %s' % unit in log, log[-400:])
    c.check('uninstall/service-down', not (c.sd / 'pid').exists())
    c.check('uninstall/units-gone',
            not any((c.units / n).exists() for n in
                    ('xray.service', 'proxy-package.service',
                     'proxy-package-apply.service', 'proxy-package.timer')))
    c.check('uninstall/dropins-gone', not (c.units / 'xray.service.d').exists())


def test_dry_run(c):
    r = c.install()
    c.check('dry/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    out = c.root / 'candidate.json'
    r = c.apply(('--dry-run', '--out', str(out)))
    c.check('dry/exit', r.returncode == 0, (r.stdout + r.stderr)[-400:])
    c.check('dry/candidate', out.is_file() and json.loads(out.read_text()).get('routing') is not None)
    c.check('dry/no-applied', not (c.state / 'applied.json').exists())
    c.check('dry/no-generation', not any((c.state / 'generations').iterdir()))


def test_sample_shard_selection(c):
    """The shipped sampler's --shard visits a disjoint, ordered index slice.

    All three sampler copies are driven with a probe that cannot start (XRAY is
    /bin/false), so every node ends up unmeasured and the published array is
    exactly this shard's nodes. Four shards must be disjoint, each ascending in
    the original snapshot index, and their union (merged by snapshot order) must
    be the whole snapshot. K=1 keeps publishing the entire snapshot in order.
    """
    nodes = [measure_node('n%d' % i, '192.0.2.%d' % (i + 1)) for i in range(9)]
    for node in nodes:
        node['digest'] = hashlib.sha256(
            json.dumps(node['outbound'], sort_keys=True,
                       separators=(',', ':')).encode()).hexdigest()
    content = {'schema_version': 1,
               'nodes': [{'tag': n['tag'], 'source_id': n['source_id'],
                          'digest': n['digest'], 'retained': n['retained']}
                         for n in nodes]}
    chash = hashlib.sha256(json.dumps(content, sort_keys=True,
                                     separators=(',', ':')).encode()).hexdigest()[:12]
    snapshot = {'schema_version': 1, 'snapshot_id': 'v1-' + chash, 'version': 1,
                'content_hash': chash, 'generated_at': '2026-11-30T00:00:00Z',
                'nodes': nodes}
    rules = {'schema_version': 1,
             'probe': {'latency_url': 'https://x/', 'download_url': 'https://x/',
                       'download_bytes': 1, 'download_rounds': 1,
                       'country_url': 'https://x/', 'protected_rounds': 1},
             'pools': [], 'default_pool': {'name': 'auto', 'take': 4}}
    devices = {'schema_version': 1, 'devices': [{
        'id': 'd1', 'platform': 'linux', 'enabled': True,
        'transport': {'method': 'ssh', 'host': 'localhost', 'port': 22,
                      'user': 'u', 'key': '/tmp/k', 'privilege': 'none'},
        'commands': {'apply': 'apply'},
        'paths': {'config': '/tmp/c', 'state': '/tmp/s',
                  'package': '/tmp/p', 'jq': str(REAL_JQ)},
        'health_port': 1}]}
    samplers = [('common', COMMON / 'core' / 'sample.sh', False),
                ('linux', LINUX / 'core' / 'sample.sh', True),
                ('android', LINUX.parent / 'android' / 'core' / 'sample.sh', True)]
    env = dict(os.environ)
    env.update({'JQ': REAL_JQ, 'XRAY': '/bin/false', 'CURL': '/bin/false',
                'SS': '/bin/true', 'SAMPLE_PORT_WINDOW_START': '18000',
                'SAMPLE_PORT_WINDOW_END': '30000'})
    for label, sample, needs_device in samplers:
        root = c.root / ('shard-' + label)
        inbox = root / 'inbox'
        inbox.mkdir(parents=True)
        (inbox / 'snapshot.json').write_text(
            json.dumps(snapshot, separators=(',', ':')) + '\n')
        (inbox / 'rules.json').write_text(
            json.dumps(rules, separators=(',', ':')) + '\n')
        (inbox / 'devices.json').write_text(
            json.dumps(devices, separators=(',', ':')) + '\n')
        extra = (['--device', 'd1', '--health-port', '1']
                 if needs_device else [])
        shards = {}
        for i in range(4):
            out = root / ('out%d' % i)
            r = subprocess.run(
                ['sh', str(sample), '--inbox', str(inbox), '--out', str(out),
                 '--work', str(root / ('work%d' % i)), '--shard', '%d/4' % i]
                + extra, env=env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, text=True, timeout=120)
            c.check('shard/%s/exit%d' % (label, i), r.returncode == 0,
                    r.stderr[-300:])
            path = out / 'measurements.json'
            shards[i] = ([m['tag'] for m in json.loads(path.read_text())]
                         if path.is_file() else [])
        c.check('shard/%s/s0' % label, shards[0] == ['n0', 'n4', 'n8'], shards[0])
        c.check('shard/%s/s1' % label, shards[1] == ['n1', 'n5'], shards[1])
        c.check('shard/%s/s2' % label, shards[2] == ['n2', 'n6'], shards[2])
        c.check('shard/%s/s3' % label, shards[3] == ['n3', 'n7'], shards[3])
        seen = [t for i in range(4) for t in shards[i]]
        c.check('shard/%s/partition' % label,
                sorted(seen) == ['n%d' % i for i in range(9)]
                and len(set(seen)) == 9, seen)
        order = ['n%d' % i for i in range(9)]
        by_tag = {}
        for i in range(4):
            for m in json.loads((root / ('out%d' % i) /
                                 'measurements.json').read_text()):
                by_tag[m['tag']] = m
        merged = [by_tag[t] for t in order]
        c.check('shard/%s/merge' % label,
                [m['tag'] for m in merged] == order, [m['tag'] for m in merged])
        out = root / 'out-single'
        r = subprocess.run(
            ['sh', str(sample), '--inbox', str(inbox), '--out', str(out),
             '--work', str(root / 'work-single')] + extra,
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, timeout=120)
        single = json.loads((out / 'measurements.json').read_text())
        c.check('shard/%s/single-order' % label,
                [m['tag'] for m in single] == order, [m['tag'] for m in single])


# core/sample.sh's per-path network window is exercised for real: xray is a
# double that binds the port the rendered config names, curl is a double that
# sleeps and codes from a scenario file and records the --max-time it was
# given, and ss reports the real /proc listeners so port ownership is checked
# against a live process. No outbound socket is opened: only the answers are
# scripted, the probe lifecycle is the shipped one.
SAMPLE_XRAY = r'''#!/usr/bin/env python3
import json, os, signal, socket, sys, time
args = sys.argv[1:]
if args and args[0] == 'version':
    print('fake xray 0.0'); sys.exit(0)
if 'run' not in args:
    sys.exit(0)
cfg = None
for i, a in enumerate(args):
    if a in ('-config', '-c') and i + 1 < len(args):
        cfg = args[i + 1]
if not cfg or not os.path.isfile(cfg):
    sys.exit(2)
try:
    doc = json.load(open(cfg))
except Exception:
    sys.exit(3)
socks = []
for inb in (doc.get('inbounds') or []):
    if isinstance(inb.get('port'), int):
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(('127.0.0.1', inb['port']))
        s.listen(16)
        socks.append(s)
log = os.environ.get('SAMPLE_TEST_XRAY_LOG')
if log:
    try:
        with open(log, 'a') as fh:
            fh.write(json.dumps(doc, separators=(',', ':')) + '\n')
    except OSError:
        pass
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
while True:
    time.sleep(1)
'''

SAMPLE_CURL = r'''#!/usr/bin/env python3
import json, os, sys, time
args = sys.argv[1:]
url = limit = dest = None
for i, a in enumerate(args):
    if a == '--url' and i + 1 < len(args):
        url = args[i + 1]
    elif a == '--max-time' and i + 1 < len(args):
        limit = float(args[i + 1])
    elif a == '-o' and i + 1 < len(args):
        dest = args[i + 1]
if url is None:
    url = args[-1]
if limit is None:
    limit = 8.0
scen = json.load(open(os.environ['SAMPLE_TEST_SCENARIO']))
log = os.environ.get('SAMPLE_TEST_CURL_LOG')
done = 0
if log and os.path.exists(log):
    with open(log) as fh:
        done = len(fh.read().splitlines())
rule = dict(scen.get('default') or {})
for cand in scen.get('rules') or []:
    if cand.get('match') and cand['match'] in url:
        rule = dict(cand)
        break
first = scen.get('first')
if first and done < int(first.get('count', 0)):
    rule = dict(first.get('rule') or {})
if log:
    with open(log, 'a') as fh:
        fh.write('%.1f\t%s\n' % (limit, url))
delay = float(rule.get('delay', 0))
code = int(rule.get('code', 204))
rc = int(rule.get('rc', 0))
size = rule.get('size')
if size == 'from_url':
    size = int(url.rsplit('/', 1)[-1] or 0)
size = int(size or 0)
# A ceiling reached is a timeout: curl exits 28 and prints no metric line, so
# the sampler cannot read it as an answer.
if delay > limit:
    time.sleep(limit)
    sys.exit(28)
time.sleep(delay)
if rc != 0:
    sys.exit(rc)
body = rule.get('body')
if body is not None and dest and dest != '/dev/null':
    with open(dest, 'w') as fh:
        fh.write(body)
speed = (size / delay) if delay > 0 else float(size or 1024)
sys.stdout.write('%03d %.6f %.1f %d\n' % (code, delay or 0.001, speed, size))
sys.exit(0)
'''

SAMPLE_SS = r'''#!/usr/bin/env python3
import os
seen = {}
for path, v6 in (('/proc/net/tcp', False), ('/proc/net/tcp6', True)):
    try:
        rows = open(path).read().splitlines()[1:]
    except OSError:
        continue
    for row in rows:
        f = row.split()
        if len(f) < 10 or f[3] != '0A':
            continue
        addr, port = f[1].split(':')
        if v6:
            ip = '[::]'
        else:
            ip = '.'.join(str(int(addr[i:i + 2], 16)) for i in (6, 4, 2, 0))
        seen[(ip, int(port, 16))] = f[9]
inodes = set(seen.values())
owner = {}
for pid in os.listdir('/proc'):
    if not pid.isdigit():
        continue
    try:
        fds = os.listdir('/proc/%s/fd' % pid)
    except OSError:
        continue
    for fd in fds:
        try:
            link = os.readlink('/proc/%s/fd/%s' % (pid, fd))
        except OSError:
            continue
        if link.startswith('socket:['):
            ino = link[8:-1]
            if ino in inodes and ino not in owner:
                owner[ino] = (int(pid), int(fd))
for (ip, port), ino in sorted(seen.items()):
    pid, fd = owner.get(ino, (0, 0))
    print('LISTEN 0 4096 %s:%d 0.0.0.0:* users:(("s",pid=%d,fd=%d))'
          % (ip, port, pid, fd))
'''

# Probe tuning the sampler reads from the environment. A suite must never
# inherit these from the shell that started it: unless a case sets a value on
# purpose, the packaged defaults (60 s per path, 5/10/5/5 s per request) are
# what runs. The platform hooks additionally neutralise them at start-up.
PROBE_ENV = ('PM_NODE_BUDGET', 'PM_LATENCY_TIMEOUT', 'PM_DOWNLOAD_TIMEOUT',
             'PM_COUNTRY_TIMEOUT', 'PM_SITE_TIMEOUT', 'PROBE_CONNECT_TIMEOUT',
             'PM_PATH_OVERHEAD', 'PM_BATCH_MARGIN', 'PM_SAMPLE_BUDGET',
             'V11_SAMPLE_BUDGET', 'V11_SAMPLE_SHARDS', 'V11_MEASURE_SHARDS',
             'SAMPLE_PORT_WINDOW_START', 'SAMPLE_PORT_WINDOW_END')


def clean_env():
    """The process environment without any inherited probe tuning."""
    env = dict(os.environ)
    for name in PROBE_ENV:
        env.pop(name, None)
    return env


SAMPLE_FAST = {'code': 204, 'delay': 0.02}
SAMPLE_RULES = {
    'schema_version': 1,
    'probe': {'latency_url': 'https://lat.test/', 'download_url': 'https://down.test/',
              'download_bytes': 1048576, 'download_rounds': 2,
              'country_url': 'https://trace.test/', 'protected_rounds': 2},
    'pools': [{'name': 'site_a', 'site': {'url': 'https://sitea.test/x', 'codes': [204]},
               'take': 2, 'domains': ['domain:sitea.test'], 'empty_policy': 'block'},
              {'name': 'site_b', 'site': {'url': 'https://siteb.test/x', 'codes': [200]},
               'take': 2, 'domains': ['domain:siteb.test'], 'empty_policy': 'fallback'}],
    'default_pool': {'name': 'auto', 'take': 4}}
SAMPLE_ANSWERS = [
    {'match': 'down.test', 'code': 200, 'delay': 0.02, 'size': 'from_url'},
    {'match': 'trace.test', 'code': 200, 'delay': 0.02,
     'body': 'ip=192.0.2.9\nloc=DE\n'},
    {'match': 'sitea.test', 'code': 204, 'delay': 0.02},
    {'match': 'siteb.test', 'code': 200, 'delay': 0.02}]


def sample_clock(root, env):
    """Route the sampler's `date +%s` through a deterministic scripted clock.

    The batch-window cut depends on crossing the run deadline inside a probe;
    real wall-clock boundaries make that test flaky at second resolution. The
    clock yields 1000s for startup, 1007s through the batch/path/candidate
    window arithmetic, then 1008s so the run deadline binds at the first
    request and marks the in-flight path as batch-window-cut.
    """
    state = root / 'clock.count'
    if state.exists():
        state.unlink()
    clock = root / 'bin' / 'date'
    clock.write_text(
        "#!/bin/sh\n"
        "f=%s\n"
        "n=0\n"
        "if [ -f \"$f\" ]; then n=$(cat \"$f\"); fi\n"
        "n=$((n + 1))\n"
        "printf '%%s\\n' \"$n\" > \"$f\"\n"
        "if [ \"$n\" -eq 1 ]; then printf '1000\\n'\n"
        "elif [ \"$n\" -le 7 ]; then printf '1007\\n'\n"
        "else printf '1008\\n'\n"
        "fi\n" % shlex.quote(str(state)))
    clock.chmod(0o755)
    env['PATH'] = str(root / 'bin') + os.pathsep + env.get('PATH', '')
    return env


def sample_env(root, scenario, env_extra):
    """The three scripted outbound doubles and the environment they read."""
    (root / 'bin').mkdir(parents=True, exist_ok=True)
    tools = {}
    for name, body in (('xray', SAMPLE_XRAY), ('curl', SAMPLE_CURL),
                       ('ss', SAMPLE_SS)):
        p = root / 'bin' / name
        p.write_text(body)
        p.chmod(0o755)
        tools[name] = p
    (root / 'scenario.json').write_text(json.dumps(scenario))
    env = clean_env()
    env.update({'JQ': REAL_JQ, 'XRAY': str(tools['xray']),
                'CURL': str(tools['curl']), 'SS': str(tools['ss']),
                'SAMPLE_TEST_SCENARIO': str(root / 'scenario.json'),
                'SAMPLE_TEST_CURL_LOG': str(root / 'curl.log'),
                'SAMPLE_TEST_XRAY_LOG': str(root / 'xray.log')})
    env.update({k: str(v) for k, v in env_extra.items()})
    return env


def sample_lab(root, nodes, scenario, env_extra, rules=None):
    """A throwaway sampler inbox plus the three scripted outbound doubles."""
    (root / 'inbox').mkdir(parents=True, exist_ok=True)
    (root / 'state').mkdir(mode=0o700, exist_ok=True)
    (root / 'inbox' / 'snapshot.json').write_text(
        json.dumps(sample_snapshot(nodes), separators=(',', ':')) + '\n')
    (root / 'inbox' / 'rules.json').write_text(
        json.dumps(rules or SAMPLE_RULES, separators=(',', ':')) + '\n')
    return sample_env(root, scenario, env_extra)


def sample_snapshot(nodes):
    """The fixture nodes with the digest the validator recomputes."""
    fixed = []
    for item in nodes:
        node = dict(item)
        node['digest'] = hashlib.sha256(
            json.dumps(node['outbound'], sort_keys=True,
                       separators=(',', ':')).encode()).hexdigest()
        fixed.append(node)
    content = {'schema_version': 1,
               'nodes': [{'tag': n['tag'], 'source_id': n['source_id'],
                          'digest': n['digest'], 'retained': n['retained']}
                         for n in fixed]}
    chash = hashlib.sha256(json.dumps(content, sort_keys=True,
                                      separators=(',', ':')).encode()).hexdigest()[:12]
    return {'schema_version': 1, 'snapshot_id': 'v1-' + chash, 'version': 1,
            'content_hash': chash, 'generated_at': '2026-11-30T00:00:00Z',
            'nodes': fixed}


def run_sampler(root, env, sampler, args=()):
    t0 = time.time()
    r = subprocess.run(
        ['sh', str(sampler), '--inbox', str(root / 'inbox'),
         '--out', str(root / 'out'), '--work', str(root / 'work'),
         '--state', str(root / 'state')] + list(args),
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        timeout=600)
    return r, time.time() - t0



# The union snapshot the comparison hands the sampler is not the subscribed
# snapshot: every node appears once per relay profile a pool gives it (the
# default pool plus each relayed pool) and the old members of the active
# configuration are kept beside them. This fixture reproduces that inbox, plan
# included, so the batch arithmetic is checked against the real path count.
def budget_relay(letter):
    """Each relayed pool has its own relay, so the two are two path groups."""
    return {'enabled': True,
            'relay': {'host': 'relay-%s.example.test' % letter, 'port': 8388,
                      'method': '2022-blake3-aes-256-gcm',
                      'password': 'A' * 43 + '=',
                      'protocol': 'shadowsocks', 'network': 'tcp'}}
BUDGET_RULES = dict(SAMPLE_RULES, pools=[
    {'name': 'pool_a', 'site': {'url': 'https://sitea.test/x', 'codes': [204]},
     'take': 4, 'domains': ['domain:sitea.test'], 'empty_policy': 'block'},
    {'name': 'pool_b', 'site': {'url': 'https://siteb.test/x', 'codes': [204]},
     'take': 4, 'domains': ['domain:siteb.test'], 'empty_policy': 'block'}])


def budget_device():
    return {'id': 'd1', 'platform': 'linux', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'localhost', 'port': 22,
                          'user': 'u', 'key': '/tmp/k', 'privilege': 'none'},
            'commands': {'apply': 'apply'},
            'paths': {'config': '/tmp/c', 'state': '/tmp/s', 'package': '/tmp/p',
                      'jq': REAL_JQ},
            'health_port': 1,
            'pool_relays': {'pool_a': budget_relay('a'), 'pool_b': budget_relay('b')},
            'dns': {}}


def budget_outbound(tag, address, hop=None):
    out = {'tag': tag, 'protocol': 'vless',
           'settings': {'vnext': [{'address': address, 'port': 443,
                                   'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                              'encryption': 'none'}]}]},
           'streamSettings': {'network': 'tcp'}}
    if hop:
        out['streamSettings']['sockopt'] = {'dialerProxy': hop}
    return out


def union_inbox(root, nodes):
    """The private comparison inbox; returns the de-duplicated path count."""
    inbox = root / 'inbox'
    inbox.mkdir(parents=True, exist_ok=True)
    (root / 'state').mkdir(mode=0o700, exist_ok=True)
    published = sample_snapshot(
        [measure_node(('m%d' % i), '198.18.%d.%d' % (i // 200, i % 200 + 1))
         for i in range(nodes)])
    device = budget_device()
    outs = []
    for name in ('auto', 'pool_a', 'pool_b'):
        for i in range(2):
            hop = None if name == 'auto' else 'hop-%s-%d' % (name, i)
            outs.append(budget_outbound('pm-%s-%d' % (name, i),
                                        '203.0.113.%d' % (i + 1), hop))
            if hop:
                outs.append({'tag': hop, 'protocol': 'shadowsocks',
                             'settings': {'servers': [{
                                 'address': 'relay-%s-old.example.test' % name[-1],
                                 'port': 8388,
                                 'method': '2022-blake3-aes-256-gcm',
                                 'password': 'A' * 43 + '='}]},
                             'streamSettings': {'network': 'tcp'}})
    active = {'outbounds': outs,
              'routing': {'balancers': [{'tag': n,
                                         'selector': ['pm-%s-0' % n, 'pm-%s-1' % n]}
                                        for n in ('auto', 'pool_a', 'pool_b')],
                          'rules': []},
              'dns': {}}
    for name, doc in (('published.json', published), ('rules.json', BUDGET_RULES),
                      ('device.json', device), ('active.json', active),
                      ('devices.json', {'schema_version': 1, 'devices': [device]})):
        (inbox / name).write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    plan = subprocess.run(
        [REAL_JQ, '-nc', '--arg', 'phase', 'prepare',
         '--slurpfile', 'snapshot', str(inbox / 'published.json'),
         '--slurpfile', 'active', str(inbox / 'active.json'),
         '--slurpfile', 'rules', str(inbox / 'rules.json'),
         '--slurpfile', 'device', str(inbox / 'device.json'),
         '-f', str(COMMON / 'core' / 'compare.jq')],
        capture_output=True, text=True)
    if plan.returncode != 0:
        return None
    doc = json.loads(plan.stdout)
    (inbox / 'plan.json').write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    (inbox / 'snapshot.json').write_text(
        json.dumps(doc['snapshot'], separators=(',', ':')) + '\n')
    return len(doc['snapshot']['nodes'])


def sampler_calls(root):
    path = root / 'curl.log'
    if not path.exists():
        return []
    return [line.split('\t') for line in path.read_text().splitlines() if line]


def test_sample_node_budget(c):
    """One node path spends at most PM_NODE_BUDGET seconds of network time.

    The probe lifecycle is the shipped one -- xray binds the port the rendered
    config names, ss reads /proc, port ownership is checked against a live
    process -- and only the answers are scripted, so a timeout, a refused dial
    and a slow site are the real curl exit codes the sampler sees. What must
    hold: a timeout is a failure, a site whose attempts never ran does not pass,
    a path with an early success keeps that success, and a path whose probe
    never started stays unmeasured instead of scoring zero.
    """
    # The three packaged copies are the same file; the window therefore applies
    # identically on both devices.
    blobs = [hashlib.sha256(p.read_bytes()).hexdigest()
             for p in (COMMON / 'core' / 'sample.sh', LINUX / 'core' / 'sample.sh',
                       LINUX.parent / 'android' / 'core' / 'sample.sh')]
    c.check('budget/copies-identical', len(set(blobs)) == 1, blobs)
    sample = COMMON / 'core' / 'sample.sh'

    # 1. A node that cannot be dialled ends in its own window: one request, no
    #    download, no country probe and no site attempt, still a measured row.
    root = c.root / 'unreachable'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': {'rc': 7, 'delay': 0.05}},
                     {'PM_NODE_BUDGET': '20'})
    r, wall = run_sampler(root, env, sample)
    c.check('budget/dead-exit', r.returncode == 0, r.stderr[-300:])
    doc = json.loads((root / 'out' / 'measurements.json').read_text())
    row = doc[0]
    calls = sampler_calls(root)
    c.check('budget/dead-fast', len(calls) == 1, calls)
    c.check('budget/dead-measured', row['measured'] is True, row)
    c.check('budget/dead-ineligible', row['eligible'] is False, row)
    c.check('budget/dead-no-site-pass',
            all(v is False for v in row['sites'].values()) and
            all(v == 0 for v in row['site_attempts'].values()), row)
    c.check('budget/dead-wall', wall < 20, wall)

    # 2. Every answer is slower than the latency ceiling: the 6 s window is
    #    spent on the 5 s latency ceiling plus what is left, no request outlives
    #    the window and nothing passes.
    root = c.root / 'timeout'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': {'code': 200, 'delay': 9}},
                     {'PM_NODE_BUDGET': '6'})
    r, wall = run_sampler(root, env, sample)
    calls = sampler_calls(root)
    row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
    c.check('budget/timeout-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/timeout-ceiling',
            all(float(lim) <= 5.0 for lim, _ in calls) and
            all(float(lim) <= 6.0 for lim, _ in calls), calls)
    c.check('budget/timeout-wall', wall <= 6 + 3, wall)
    c.check('budget/timeout-fails',
            row['latency_successes'] == 0 and row['download_successes'] == 0 and
            row['eligible'] is False and row['rtt'] is None, row)
    c.check('budget/timeout-measured', row['measured'] is True, row)
    c.check('budget/timeout-no-site-pass',
            all(v is False for v in row['sites'].values()), row)
    c.check('budget/timeout-scheduled',
            sum(float(lim) for lim, _ in calls) <= 6.0 + 0.05, calls)

    # 2b. A spent window is zero seconds, never "no deadline": a 2 s path
    #     window under the 5 s latency ceiling issues one request cut to 2 s
    #     and then stops. A deadline that has passed must not read as unbounded
    #     and spend another full ceiling past the path's own window.
    root = c.root / 'spent'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': {'code': 200, 'delay': 9}},
                     {'PM_NODE_BUDGET': '2'})
    r, wall = run_sampler(root, env, sample)
    calls = sampler_calls(root)
    c.check('budget/spent-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/spent-calls',
            len(calls) == 1 and float(calls[0][0]) <= 2.0, calls)
    c.check('budget/spent-wall', wall <= 2 + 3, wall)
    c.check('budget/spent-row',
            json.loads((root / 'out' / 'measurements.json').read_text())[0]['measured'] is True,
            (root / 'out' / 'measurements.json').read_text()[-200:])

    # 3. Latency answers, downloads time out: the successes already recorded
    #    still count (reliability > 0) while the node stays ineligible.
    root = c.root / 'partial'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST,
                      'rules': [{'match': 'down.test', 'code': 200, 'delay': 9},
                                {'match': 'trace.test', 'code': 200, 'delay': 0.02},
                                {'match': 'sitea.test', 'code': 204, 'delay': 0.02},
                                {'match': 'siteb.test', 'code': 200, 'delay': 0.02}]},
                     {'PM_NODE_BUDGET': '9'})
    r, wall = run_sampler(root, env, sample)
    row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
    c.check('budget/partial-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/partial-success-scored',
            row['latency_successes'] == 3 and row['reliability'] > 0, row)
    c.check('budget/partial-ineligible',
            row['download_successes'] == 0 and row['eligible'] is False, row)
    c.check('budget/partial-wall', wall <= 9 + 3, wall)
    c.check('budget/partial-no-site-pass',
            all(v is False for v in row['sites'].values()) and
            all(v == 0 for v in row['site_attempts'].values()), row)

    # 4. A site whose attempts were cut short has not answered: fewer than the
    #    required successes is a failure, never a pass, and the country the
    #    path did report is kept.
    root = c.root / 'sitecut'
    one_pool = dict(SAMPLE_RULES,
                    pools=[SAMPLE_RULES['pools'][0]])
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST,
                      'rules': [SAMPLE_ANSWERS[0],
                                {'match': 'trace.test', 'code': 200, 'delay': 0.4,
                                 'body': 'ip=192.0.2.9\nloc=DE\n'},
                                {'match': 'sitea.test', 'code': 204, 'delay': 5}]},
                     {'PM_NODE_BUDGET': '3'}, rules=one_pool)
    r, wall = run_sampler(root, env, sample)
    row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
    c.check('budget/sitecut-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/sitecut-unknown-fails',
            row['sites']['site_a'] is False and row['http']['site_a'] == '000', row)
    c.check('budget/sitecut-attempts-bounded',
            row['site_attempts']['site_a'] <= 2 and
            row['site_successes']['site_a'] < 2, row)
    c.check('budget/sitecut-country', row['country'] == 'DE', row)

    # 5. A probe that cannot start at all is an unmeasured row, not a zero row:
    #    the comparison refuses it instead of reading it as a score of zero.
    root = c.root / 'unmeasured'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST}, {'PM_NODE_BUDGET': '20'})
    env['XRAY'] = '/bin/false'
    r, wall = run_sampler(root, env, sample)
    rowsdoc = json.loads((root / 'out' / 'measurements.json').read_text())
    c.check('budget/unmeasured-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/unmeasured-marked', rowsdoc[0]['measured'] is False, rowsdoc)
    plan = {'snapshot': sample_snapshot([measure_node('n0', '192.0.2.1')]),
            'pools': [{'rule': dict(SAMPLE_RULES['pools'][0], match={}),
                       'old': [], 'new': []}]}
    decided = subprocess.run(
        [REAL_JQ, '-nc', '--arg', 'phase', 'decide', '--slurpfile', 'plan',
         '/dev/stdin', '--slurpfile', 'measurements',
         str(root / 'out' / 'measurements.json'),
         '-f', str(COMMON / 'core' / 'compare.jq')],
        input=json.dumps(plan), capture_output=True, text=True)
    c.check('budget/unmeasured-refused', decided.returncode != 0 and
            'incomplete comparison' in decided.stderr, decided.stderr[-200:])

    # 6. The shard's slice of the port window is honoured, so parallel shards
    #    cannot bind each other's ports.
    root = c.root / 'window'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1'),
                            measure_node('n1', '192.0.2.2')],
                     {'default': SAMPLE_FAST, 'rules': SAMPLE_ANSWERS},
                     {'PM_NODE_BUDGET': '20', 'SAMPLE_PORT_WINDOW_START': '18300',
                      'SAMPLE_PORT_WINDOW_END': '18340'})
    r, wall = run_sampler(root, env, sample)
    ports = [json.loads(line)['inbounds'][0]['port']
             for line in (root / 'xray.log').read_text().splitlines() if line]
    c.check('budget/window-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/window-ports',
            ports and all(18300 <= p < 18340 for p in ports), ports)

    # 7. Three stalled nodes cost their own windows and not the batch: the wall
    #    clock stays near n*budget, which is what makes 256 candidates over
    #    four shards fit the caller's 3600 s budget.
    root = c.root / 'bounded'
    env = sample_lab(root, [measure_node('n%d' % i, '192.0.2.%d' % (i + 1))
                            for i in range(3)],
                     {'default': {'code': 200, 'delay': 9}},
                     {'PM_NODE_BUDGET': '4'})
    r, wall = run_sampler(root, env, sample)
    doc = json.loads((root / 'out' / 'measurements.json').read_text())
    c.check('budget/bounded-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/bounded-wall', wall <= 3 * (4 + 2), wall)
    c.check('budget/bounded-rows',
            len(doc) == 3 and all(m['measured'] is True for m in doc), doc)

    # 8. The 256-candidate ceiling the window is sized for: 256 nodes validate,
    #    257 do not.
    nodes = [measure_node('m%d' % i, '192.0.2.%d' % (i % 250 + 1))
             for i in range(256)]
    snap = c.root / 'snapshot-256.json'
    snap.write_text(json.dumps(sample_snapshot(nodes), separators=(',', ':')) + '\n')
    r = subprocess.run(
        ['sh', str(c.bundle / 'core' / 'validate.sh'), 'snapshot', str(snap)],
        capture_output=True, text=True)
    c.check('budget/schema-256', r.returncode == 0, r.stdout[-300:])
    nodes.append(measure_node('m256', '192.0.2.9'))
    snap.write_text(json.dumps(sample_snapshot(nodes), separators=(',', ':')) + '\n')
    r = subprocess.run(
        ['sh', str(c.bundle / 'core' / 'validate.sh'), 'snapshot', str(snap)],
        capture_output=True, text=True)
    c.check('budget/schema-257-refused', r.returncode != 0 and
            'max-items' in (r.stdout + r.stderr), (r.stdout + r.stderr)[-300:])

    # 9. Three path groups plus the old members. The union snapshot's
    #    de-duplicated path count, not the subscribed node count, is what the
    #    batch has to pay for: 16 nodes become 54 paths, ceil(54/4) = 14 on the
    #    heaviest shard, and a 200 s batch leaves (200-10)/14 - 2 = 11 s per
    #    path -- short of the 60 s cap, so the batch really does shrink it.
    root = c.root / 'union'
    paths = union_inbox(root, 16)
    c.check('budget/union-built', paths == 54, paths)
    env = sample_env(root, {'default': {'code': 200, 'delay': 9}},
                     {'PM_SAMPLE_BUDGET': '200', 'XRAY': '/bin/false'})
    r, wall = run_sampler(root, env, sample,
                          args=['--device', 'd1', '--health-port', '1', '--shard', '0/4'])
    c.check('budget/union-window',
            'path-window=11 paths=54 shard-paths=14 batch=200' in r.stderr,
            r.stderr[-400:])

    # 9b. The floor is one standard latency request: the same plan in a 100 s
    #     batch would pay (100-10)/14 - 2 = 4 s, below the 5 s ceiling, so the
    #     run is refused instead of probing under terms the design does not
    #     describe.
    root = c.root / 'union-floor'
    union_inbox(root, 16)
    env = sample_env(root, {'default': {'code': 200, 'delay': 9}},
                     {'PM_SAMPLE_BUDGET': '100', 'XRAY': '/bin/false'})
    r, wall = run_sampler(root, env, sample,
                          args=['--device', 'd1', '--health-port', '1', '--shard', '0/4'])
    c.check('budget/union-floor-refused',
            r.returncode != 0 and 'budget-too-small' in r.stderr, r.stderr[-300:])

    # 10. The case that blocked the review: 256 subscribed nodes over three
    #     path groups plus the old members is 774 de-duplicated paths, so the
    #     heaviest of four shards holds ceil(774/4) = 194 paths and a 3600 s
    #     batch pays (3600-10)/194 - 2 = 16 s each: 194*(16+2) = 3492 s, where
    #     the 60 s cap would have cost 194*62 = 12028 s. The window is printed
    #     before any port is taken, so this needs no probe.
    root = c.root / 'union-scale'
    paths = union_inbox(root, 256)
    c.check('budget/union-scale-built', paths == 774, paths)
    env = sample_env(root, {'default': {'code': 200, 'delay': 9}},
                     {'PM_SAMPLE_BUDGET': '3600',
                      'XRAY': '/bin/false', 'SS': '/bin/false'})
    r, wall = run_sampler(root, env, sample,
                          args=['--device', 'd1', '--health-port', '1', '--shard', '0/4'])
    c.check('budget/union-scale-window',
            'path-window=16 paths=774 shard-paths=194 batch=3600' in r.stderr,
            r.stderr[-400:])
    c.check('budget/union-scale-no-window',
            r.returncode != 0 and 'port-window-unavailable' in r.stderr, r.stderr[-300:])

    # 11. A batch that cannot pay for even one standard latency request per
    #     path is refused instead of sampled under terms the design does not
    #     describe.
    root = c.root / 'union-tiny'
    union_inbox(root, 16)
    env = sample_env(root, {'default': {'code': 200, 'delay': 9}},
                     {'PM_SAMPLE_BUDGET': '20', 'XRAY': '/bin/false'})
    r, wall = run_sampler(root, env, sample,
                          args=['--device', 'd1', '--health-port', '1', '--shard', '0/4'])
    c.check('budget/too-small-refused',
            r.returncode != 0 and 'budget-too-small' in r.stderr, r.stderr[-300:])

    # 12. A device slower than the reserves reaches the batch window: what a
    #     cut path gathered is not reported as measured, and the rest of the
    #     batch stays unmeasured, so the comparison refuses the run instead of
    #     scoring a half-measured path.
    root = c.root / 'batchcut'
    env = sample_lab(root, [measure_node('n%d' % i, '192.0.2.%d' % (i + 1)) for i in range(4)],
                     {'default': {'code': 200, 'delay': 9}},
                     {'PM_SAMPLE_BUDGET': '8', 'PM_LATENCY_TIMEOUT': '2',
                      'PM_BATCH_MARGIN': '0', 'PM_PATH_OVERHEAD': '0'})
    env = sample_clock(root, env)
    r, wall = run_sampler(root, env, sample)
    doc = json.loads((root / 'out' / 'measurements.json').read_text())
    c.check('budget/batch-cut-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/batch-cut-token', 'batch-window-cut' in r.stderr, r.stderr[-300:])
    c.check('budget/batch-cut-unmeasured',
            any(m['measured'] is False for m in doc) and
            sum(1 for m in doc if m['measured'] is True) < len(doc), doc)

    # 13. The packaged defaults, with no PM_* set at all: one path gets the
    #     60 s window and the 5/10/5/5 s per-request ceilings, and a node that
    #     answers every probe is measured completely -- three latency answers,
    #     both download rounds, the country lookup, every required site attempt
    #     -- in nine curl processes, none of them outliving its own cap.
    root = c.root / 'defaults'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST, 'rules': SAMPLE_ANSWERS}, {})
    r, wall = run_sampler(root, env, sample)
    row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
    calls = sampler_calls(root)
    c.check('budget/default-window',
            'path-window=60 paths=1 shard-paths=1 batch=0' in r.stderr,
            r.stderr[-400:])
    c.check('budget/default-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/default-latency-cap',
            len([1 for lim, url in calls if 'lat.test' in url]) == 3 and
            all(float(lim) == 5.0 for lim, url in calls if 'lat.test' in url), calls)
    c.check('budget/default-download-cap',
            len([1 for lim, url in calls if 'down.test' in url]) == 2 and
            all(float(lim) == 10.0 for lim, url in calls if 'down.test' in url), calls)
    c.check('budget/default-country-cap',
            [float(lim) for lim, url in calls if 'trace.test' in url] == [5.0], calls)
    c.check('budget/default-site-cap',
            [float(lim) for lim, url in calls if 'sitea.test' in url] == [5.0, 5.0] and
            [float(lim) for lim, url in calls if 'siteb.test' in url] == [5.0], calls)
    c.check('budget/default-curl-count', len(calls) == 9, calls)
    c.check('budget/default-complete',
            row['measured'] is True and row['eligible'] is True and
            row['country'] == 'DE' and row['latency_successes'] == 3 and
            row['download_successes'] == 2 and row['rtt'] is not None and
            row['speed'] is not None and
            all(v is True for v in row['sites'].values()) and
            row['site_attempts'] == {'site_a': 2, 'site_b': 1} and
            row['site_successes'] == {'site_a': 2, 'site_b': 1}, row)
    c.check('budget/default-wall', wall < 20, wall)

    # 14. A generous batch never raises the window above the 60 s cap.
    root = c.root / 'defaults-cap'
    env = sample_lab(root, [measure_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST}, {'PM_SAMPLE_BUDGET': '3600',
                                                'XRAY': '/bin/false'})
    r, wall = run_sampler(root, env, sample)
    c.check('budget/default-cap-holds',
            'path-window=60 paths=1 shard-paths=1 batch=3600' in r.stderr,
            r.stderr[-400:])

    # 15. The platform hook starts the packaged sampler with the packaged
    #     defaults even when the shell that runs it still carries an old
    #     session's tuning: PM_NODE_BUDGET=3 and 1 s ceilings from a previous
    #     version must not replace the 60 s / 5 s / 10 s terms. The sampler is
    #     the real file from the package tree, reached through V11_PKG_ROOT.
    root = c.root / 'hook-defaults'
    lab = root / 'lab'
    paths = union_inbox(lab, 1)      # one node, one work tree, path count
    c.check('budget/hook-lab', paths is not None and paths >= 1, paths)
    scen = {'default': SAMPLE_FAST, 'rules': SAMPLE_ANSWERS}
    env = sample_env(root, scen, {
        'PM_NODE_BUDGET': '3', 'PM_LATENCY_TIMEOUT': '1',
        'PM_DOWNLOAD_TIMEOUT': '1', 'PM_COUNTRY_TIMEOUT': '1',
        'PM_SITE_TIMEOUT': '1', 'PM_PATH_OVERHEAD': '0', 'PM_BATCH_MARGIN': '0',
        'V11_SAMPLE_BUDGET': '3600', 'V11_SAMPLE_SHARDS': '1',
    })
    pkg = root / 'pkg'
    shutil.copytree(COMMON / 'core', pkg / 'core')
    shutil.copytree(COMMON / 'schema', pkg / 'schema')
    env.update({
        'JQ_BIN': REAL_JQ, 'V11_PKG_ROOT': str(pkg),
        'V11_STATE_DIR': str(root / 'state'),
        'V11_DEVICE_ID': 'd1', 'V11_HEALTH_PORT': '1',
        'V11_XRAY_BIN': env['XRAY'], 'V11_CURL_BIN': env['CURL'],
        'V11_SS_BIN': env['SS'],
        'SAMPLE_PORT_WINDOW_START': '18300', 'SAMPLE_PORT_WINDOW_END': '18340',
    })
    (root / 'state').mkdir(mode=0o700)
    out = root / 'hook-ranked.json'
    script = '. %s; platform_measure %s %s' % (
        shlex.quote(str(LINUX / 'platform' / 'linux' / 'v11-hooks.sh')),
        shlex.quote(str(lab / 'inbox')), shlex.quote(str(out)))
    r = subprocess.run(['sh', '-c', script], env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, timeout=180)
    c.check('budget/hook-defaults-exit', r.returncode == 0,
            (r.stdout + r.stderr)[-500:])
    hcalls = sampler_calls(root)
    hlat = [float(lim) for lim, url in hcalls if 'lat.test' in url]
    hdown = [float(lim) for lim, url in hcalls if 'down.test' in url]
    hsite = [float(lim) for lim, url in hcalls
             if 'sitea.test' in url or 'siteb.test' in url]
    c.check('budget/hook-defaults-latency', hlat and all(v == 5.0 for v in hlat),
            hcalls)
    c.check('budget/hook-defaults-download', hdown and all(v == 10.0 for v in hdown),
            hcalls)
    c.check('budget/hook-defaults-site', hsite and all(v == 5.0 for v in hsite),
            hcalls)
    ranked = json.loads(out.read_text()) if out.is_file() else []
    c.check('budget/hook-defaults-ranked',
            len(ranked) == paths and all(row.get('eligible') is True for row in ranked),
            ranked)


def measure_node(tag, address):
    return {
        'tag': tag, 'source_id': 's1', 'digest': '0' * 64, 'retained': True,
        'outbound': {'tag': tag, 'protocol': 'vless',
                     'settings': {'vnext': [{
                         'address': address, 'port': 443,
                         'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                    'encryption': 'none'}]}]},
                     'streamSettings': {'network': 'tcp'}},
    }


def test_measure_sharded(c):
    """Parallel shards: own trees, disjoint windows, merged by snapshot order.

    Nine nodes over four shards (3/2/2/2). The fixture sampler gives each entry
    a key equal to its position, so the merge must reorder the concatenated
    shard arrays (0,4,8 | 1,5 | 2,6 | 3,7) back into snapshot order; a plain
    concatenation would fail the tag-order assertion.
    """
    r = c.install()
    c.check('shard/install', r.returncode == 0, r.stderr[-400:])
    src = c.make_source()
    snapshot = json.loads((src / 'snapshot.json').read_text())
    snapshot['nodes'] = [measure_node('n%d' % i, '192.0.2.%d' % (i + 1))
                         for i in range(9)]
    (src / 'snapshot.json').write_text(
        json.dumps(snapshot, separators=(',', ':')) + '\n')
    c.measurements.write_text(json.dumps([
        {'tag': 'n%d' % i, 'eligible': True, 'rtt': 10.0 + i, 'speed': 100.0 - i,
         'reliability': 1.0, 'country': 'DE', 'sites': {}}
        for i in range(9)], separators=(',', ':')) + '\n')
    c.publish(src)
    envlog = c.root / 'sample-env.log'
    r = c.apply(env_extra={'V11_SAMPLE_ENV_LOG': str(envlog)})
    c.check('shard/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    rows = [line.split('\t') for line in envlog.read_text().splitlines() if line]
    c.check('shard/invocations', len(rows) == 4, rows)
    if len(rows) != 4:
        return
    shards = [row[0] for row in rows]
    c.check('shard/ids', sorted(shards) == ['0/4', '1/4', '2/4', '3/4'], shards)
    c.check('shard/budget', all(row[3] == '3600' for row in rows),
            [row[3] for row in rows])
    c.check('shard/distinct-state', len({row[4] for row in rows}) == 4,
            [row[4] for row in rows])
    c.check('shard/distinct-work', len({row[5] for row in rows}) == 4,
            [row[5] for row in rows])
    windows = sorted((int(row[1]), int(row[2]), int(row[0].split('/')[0]))
                     for row in rows)
    c.check('shard/window-edges',
            windows[0][0] == 18000 and windows[-1][1] == 30000, windows)
    overlaps = [(a, b) for a, b in zip(windows, windows[1:]) if a[1] > b[0]]
    c.check('shard/window-disjoint', not overlaps, windows)
    cover = [(w[1] - w[0]) >= len(range(w[2], 9, 4)) for w in windows]
    c.check('shard/window-covers', all(cover), list(zip(cover, windows)))
    # The merge itself: run the hook helper directly so its output is visible.
    # A plain concatenation would be 0,4,8 | 1,5 | 2,6 | 3,7 and fail here.
    work = c.root / 'fanout-work'
    work.mkdir()
    shutil.copyfile(src / 'snapshot.json', work / 'snapshot.json')
    tmp = c.root / 'fanout-tmp'
    tmp.mkdir()
    merged = c.root / 'merged.json'
    env = c.env({
        'JQ_BIN': REAL_JQ,
        'V11_XRAY_BIN': '/bin/false',
        'V11_CURL_BIN': '/bin/false',
        'V11_SS_BIN': '/bin/true',
        'SAMPLE_PORT_WINDOW_START': '18000',
        'SAMPLE_PORT_WINDOW_END': '30000',
    })
    script = '. %s; _v11_measure_fanout %s %s %s 0 4 %s %s' % (
        shlex.quote(str(c.bundle / 'platform' / 'linux' / 'v11-hooks.sh')),
        shlex.quote(str(work)),
        shlex.quote(str(c.prefix / 'core' / 'sample.sh')),
        shlex.quote(c.device), shlex.quote(str(tmp)), shlex.quote(str(merged)))
    r = subprocess.run(['sh', '-c', script], env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, timeout=120)
    c.check('shard/merge-exit', r.returncode == 0, r.stderr[-400:])
    tags = ([m['tag'] for m in json.loads(merged.read_text())]
            if merged.is_file() else [])
    c.check('shard/merge-order', tags == ['n%d' % i for i in range(9)], tags)
    # V11_SAMPLE_SHARDS=1 is the untouched single-sampler path: one call, no
    # --shard argument, and the same snapshot-ordered result.
    src = c.make_source(version=7)
    snapshot = json.loads((src / 'snapshot.json').read_text())
    snapshot['nodes'] = [measure_node('n%d' % i, '192.0.2.%d' % (i + 1))
                         for i in range(9)]
    (src / 'snapshot.json').write_text(
        json.dumps(snapshot, separators=(',', ':')) + '\n')
    # make_source reset the fixture to one node; restore the nine-node one.
    c.measurements.write_text(json.dumps([
        {'tag': 'n%d' % i, 'eligible': True, 'rtt': 10.0 + i, 'speed': 100.0 - i,
         'reliability': 1.0, 'country': 'DE', 'sites': {}}
        for i in range(9)], separators=(',', ':')) + '\n')
    c.publish(src, att('shard-single'))
    envlog = c.root / 'sample-env-single.log'
    r = c.apply(env_extra={'V11_SAMPLE_ENV_LOG': str(envlog),
                           'V11_SAMPLE_SHARDS': '1'})
    c.check('shard/single-apply', r.returncode == 0, (r.stdout + r.stderr)[-400:])
    rows = [line.split('\t') for line in envlog.read_text().splitlines() if line]
    c.check('shard/single-invocations', len(rows) == 1, rows)
    c.check('shard/single-no-shard', rows and rows[0][0] == '', rows)
    c.check('shard/single-budget', rows and rows[0][3] == '3600', rows)
    c.check('shard/single-state', rows and rows[0][4] == str(c.state), rows)
    # A narrow configured window degrades the shard count instead of failing
    # every shard: 9 nodes in a 10-port window run as 3 shards, not 4.
    shutil.copyfile(src / 'rules.json', work / 'rules.json')
    (work / 'devices.json').write_text(json.dumps({
        'schema_version': 1, 'devices': [{
            'id': c.device, 'platform': 'linux', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'h', 'port': 22,
                          'user': 'u', 'key': '/tmp/k', 'privilege': 'none'},
            'commands': {'apply': 'apply'},
            'paths': {'config': '/tmp/c', 'state': str(c.state),
                      'package': str(c.prefix), 'jq': str(REAL_JQ)},
            'health_port': c.health_port}]}, separators=(',', ':')) + '\n')
    narrowlog = c.root / 'sample-env-narrow.log'
    narrow_out = c.root / 'narrow-out.json'
    env2 = c.env({
        'JQ_BIN': REAL_JQ, 'V11_PKG_ROOT': str(c.prefix),
        'V11_STATE_DIR': str(c.state), 'V11_DEVICE_ID': c.device,
        'V11_HEALTH_PORT': str(c.health_port),
        'V11_XRAY_BIN': '/bin/false', 'V11_CURL_BIN': '/bin/false',
        'V11_SS_BIN': '/bin/true', 'V11_SAMPLE_SHARDS': '4',
        'V11_SAMPLE_ENV_LOG': str(narrowlog),
        'SAMPLE_PORT_WINDOW_START': '20000',
        'SAMPLE_PORT_WINDOW_END': '20010',
    })
    script = '. %s; platform_measure %s %s' % (
        shlex.quote(str(c.prefix / 'platform' / 'linux' / 'v11-hooks.sh')),
        shlex.quote(str(work)), shlex.quote(str(narrow_out)))
    r = subprocess.run(['sh', '-c', script], env=env2, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, timeout=120)
    c.check('shard/narrow-ok', r.returncode == 0, (r.stdout + r.stderr)[-500:])
    nrows = [line.split('\t') for line in narrowlog.read_text().splitlines() if line]
    c.check('shard/narrow-count', len(nrows) == 3, nrows)
    nwin = sorted((int(x[1]), int(x[2])) for x in nrows)
    c.check('shard/narrow-bounds',
            all(a >= 20000 and b <= 20010 for a, b in nwin), nwin)
    c.check('shard/narrow-disjoint',
            all(x[1] <= y[0] for x, y in zip(nwin, nwin[1:])), nwin)


def test_device_measurement(c):
    """Pools rank what this device measured; run.json is not the ranking."""
    r = c.install()
    c.check('measure/install', r.returncode == 0, r.stderr[-400:])
    src = c.make_source()
    snapshot = json.loads((src / 'snapshot.json').read_text())
    snapshot['nodes'] = [measure_node('n1', '192.0.2.10'),
                         measure_node('n2', '192.0.2.11')]
    (src / 'snapshot.json').write_text(
        json.dumps(snapshot, separators=(',', ':')) + '\n')
    sites = {'openai': True}
    # The controller's run.json ranks n2 first ...
    (src / 'run.json').write_text(json.dumps([
        {'tag': 'n2', 'eligible': True, 'score': 0.1, 'country': 'US', 'sites': sites},
        {'tag': 'n1', 'eligible': True, 'score': 0.9, 'country': 'US', 'sites': sites},
    ], separators=(',', ':')) + '\n')
    # ... while the device measures n1 as clearly better.
    c.measurements.write_text(json.dumps([
        {'tag': 'n1', 'eligible': True, 'rtt': 5.0, 'speed': 200.0,
         'reliability': 1.0, 'country': 'DE', 'sites': sites},
        {'tag': 'n2', 'eligible': True, 'rtt': 80.0, 'speed': 5.0,
         'reliability': 1.0, 'country': 'DE', 'sites': sites},
    ], separators=(',', ':')) + '\n')
    c.publish(src)
    slog = c.root / 'sample.log'
    r = c.apply(env_extra={'V11_SAMPLE_LOG': str(slog)})
    c.check('measure/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    applied = json.loads((c.state / 'applied.json').read_text())
    cfg = json.loads((c.state / 'generations' / applied['gen'] / 'config.json').read_text())
    outs = {o['tag']: o for o in cfg['outbounds']}

    def addr(tag):
        return outs[tag]['settings']['vnext'][0]['address']

    c.check('measure/device-order',
           addr('pm-auto-0') == '192.0.2.10' and addr('pm-auto-1') == '192.0.2.11',
           '%s %s' % (addr('pm-auto-0'), addr('pm-auto-1')))
    args = slog.read_text() if slog.exists() else ''
    c.check('measure/args-device', '--device %s' % c.device in args, args)
    c.check('measure/args-health', '--health-port %d' % c.health_port in args, args)
    c.check('measure/args-state', '--state ' in args, args)
    c.check('measure/args-work',
            '--inbox ' in args and '/compare ' in args + ' ', args)

    # A failed measurement must not switch: the previous generation, receipt and
    # service identity all stay exactly as they were.
    applied_before = (c.state / 'applied.json').read_bytes()
    service_before = (c.state / 'service.stat').read_text()
    gens_before = sorted(p.name for p in (c.state / 'generations').iterdir())
    src = c.make_source(version=3)
    c.publish(src, att('device-measurement-fail'))
    r = c.apply(env_extra={'V11_SAMPLE_FAIL': '1'})
    c.check('measure/fail-exit', r.returncode != 0,
           (r.stdout + r.stderr)[-500:])
    receipts = [json.loads(p.read_text())
                for p in (c.state / 'receipts').glob('*.json')]
    failed = [x for x in receipts if x.get('error') == 'measure-failed']
    c.check('measure/fail-receipt', len(failed) == 1 and failed[0]['result'] == 'failed',
           str(receipts))
    c.check('measure/fail-barrier',
           bool(failed) and (c.state / 'barriers' / failed[0]['attempt']).is_file())
    c.check('measure/fail-no-switch',
           (c.state / 'applied.json').read_bytes() == applied_before)
    c.check('measure/fail-service-kept',
           (c.state / 'service.stat').read_text() == service_before)
    c.check('measure/fail-no-generation',
           sorted(p.name for p in (c.state / 'generations').iterdir()) == gens_before)


def pool(name, url, codes=(200,), domains=None, empty='fallback', take=1, enabled=True):
    return {
        'name': name, 'enabled': enabled,
        'site': {'url': url, 'codes': list(codes)},
        'take': take,
        'domains': list(domains or ['domain:%s' % url.split('//', 1)[1].split('/')[0]]),
        'empty_policy': empty,
    }






def test_verify_closure(c):
    """A MainPID change between the first and final read fails verify."""
    r = c.install()
    c.check('closure/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply(env_extra={'FAKE_SHOW_SWITCH': '1'})
    c.check('closure/exit', r.returncode != 0)
    c.check('closure/not-applied', not (c.state / 'applied.json').exists())
    receipts = list((c.state / 'receipts').glob('*.json'))
    c.check('closure/receipt', len(receipts) == 1 and
            json.loads(receipts[0].read_text()).get('result') == 'failed')


def test_existing_unit_refused(c):
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/bin/true\n')
    before = host_snapshot(c)
    r = c.install()
    after = host_snapshot(c)
    c.check('refuse/exit', r.returncode != 0)
    c.check('refuse/zero-change', before == after,
            str(set(before.items()) ^ set(after.items()))[:400])
    c.check('refuse/no-manifest', not (c.state / 'installed.manifest').exists())
    c.check('refuse/no-prefix', not c.prefix.exists())


def test_payload_conflict_zero_change(c):
    (c.prefix / 'bin').mkdir(parents=True)
    victim = c.prefix / 'bin' / 'apply.sh'
    victim.write_text('#!/bin/sh\n# operator copy\n')
    before = host_snapshot(c)
    r = c.install()
    after = host_snapshot(c)
    c.check('pconflict/exit', r.returncode != 0, r.stderr[-300:])
    c.check('pconflict/zero-change', before == after,
            str(set(before.items()) ^ set(after.items()))[:400])
    c.check('pconflict/no-manifest', not (c.state / 'installed.manifest').exists())


def test_state_object_refused(c):
    c.state.mkdir(parents=True)
    (c.state / 'params').symlink_to('/etc/passwd')
    before = host_snapshot(c)
    r = c.install()
    after = host_snapshot(c)
    c.check('sobj/exit', r.returncode != 0, r.stderr[-300:])
    c.check('sobj/zero-change', before == after)
    c.check('sobj/no-manifest', not (c.state / 'installed.manifest').exists())


def test_symlink_target_refused(c):
    outside = c.root / 'outside'
    outside.mkdir()
    (c.prefix).mkdir(parents=True)
    (c.prefix / 'lib').symlink_to(outside)
    before = host_snapshot(c)
    r = c.install()
    after = host_snapshot(c)
    c.check('symlink/exit', r.returncode != 0, r.stderr[-300:])
    c.check('symlink/zero-change', before == after)
    c.check('symlink/no-outside-write', not any(outside.iterdir()))


def test_update_units_foreign_refused(c):
    foreign = c.units / 'proxy-package.service'
    foreign.write_text('[Service]\nExecStart=/bin/false\n')
    before = host_snapshot(c)
    r = c.install(extra=('--update-units',))
    after = host_snapshot(c)
    c.check('upd-foreign/exit', r.returncode != 0, r.stderr[-300:])
    c.check('upd-foreign/zero-change', before == after)
    c.check('upd-foreign/untouched', foreign.read_text() == '[Service]\nExecStart=/bin/false\n')


def test_update_units_package_allowed(c):
    r = c.install()
    c.check('upd-own/install', r.returncode == 0, r.stderr[-300:])
    # A new configuration value makes the guard unit render differently while
    # the installed unit still matches its manifest row; --update-units may
    # replace it because the identity check passes.
    newconf = c.root / 'package.conf.new'
    newconf.write_text(c.conf.read_text().replace('GUARD_TICK=300', 'GUARD_TICK=301'))
    newconf.chmod(0o600)
    shutil.copyfile(newconf, c.prefix / 'config' / 'package.conf')
    (c.prefix / 'config' / 'package.conf').chmod(0o600)
    r = c.install(extra=('--update-units',), conf=newconf)
    c.check('upd-own/exit', r.returncode == 0, r.stderr[-400:])
    c.check('upd-own/replaced', '--tick 301' in (c.units / 'proxy-package.service').read_text())
    rows = manifest_rows(c)
    c.check('upd-own/identity',
            rows[str(c.units / 'proxy-package.service')][4] == 'package')


def test_adopt_service(c):
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    r = c.install(extra=('--adopt-service',))
    c.check('adopt/exit', r.returncode == 0, r.stderr[-500:])
    c.check('adopt/unit-kept', unit.read_text() == original)
    dropin = c.units / 'xray.service.d' / '10-proxy-manager.conf'
    c.check('adopt/dropin', dropin.is_file() and 'ExecStart=' in dropin.read_text())
    rows = manifest_rows(c)
    c.check('adopt/unit-adopted', str(unit) in rows and rows[str(unit)][4] == 'adopted')
    c.check('adopt/dropin-package', str(dropin) in rows and rows[str(dropin)][4] == 'package')
    recs = [d for d in (c.state / 'adopt').glob('unit.*') if (d / 'unit.orig').exists()]
    c.check('adopt/record', len(recs) == 1, str(recs))
    rec = recs[0] if recs else None
    if rec:
        c.check('adopt/record-bytes', (rec / 'unit.orig').read_text() == original)
        c.check('adopt/record-meta',
                (rec / 'unit.sha').is_file() and (rec / 'unit.mode').is_file() and
                (rec / 'unit.ident').is_file() and (rec / 'unit.acl').is_file() and
                (rec / 'enabled').is_file() and (rec / 'active').is_file() and
                (rec / 'dropins.list').is_file())
        c.check('adopt/record-ident',
                (rec / 'unit.ident').read_text().strip() ==
                '%d:%d' % (unit.stat().st_dev, unit.stat().st_ino))
    # A reinstall without --adopt-service keeps the adopted unit and record.
    r = c.install()
    c.check('adopt/reinstall', r.returncode == 0, r.stderr[-400:])
    c.check('adopt/reinstall-unit', unit.read_text() == original)
    c.check('adopt/reinstall-dropin', dropin.is_file())
    rows = manifest_rows(c)
    c.check('adopt/reinstall-owner', rows[str(unit)][4] == 'adopted')
    c.check('adopt/record-kept', rec is not None and rec.is_dir())


def test_adopt_restore_on_failure(c):
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    # The adopted unit reports active, but the restart fails: the takeover must
    # restore the drop-in and service state, or report unknown with evidence.
    r = c.install(extra=('--adopt-service',),
                  env_extra={'FAKE_ADOPT_ACTIVE': '1', 'FAKE_RESTART_FAIL': '1'})
    c.check('ar/exit', r.returncode != 0)
    c.check('ar/unit-kept', unit.read_text() == original)
    dropin = c.units / 'xray.service.d' / '10-proxy-manager.conf'
    c.check('ar/dropin-removed', not dropin.exists())
    c.check('ar/rolled-back', 'the transaction is rolled back' in r.stderr, r.stderr[-500:])
    c.check('ar/evidence-reported', 'journal kept' in r.stderr, r.stderr[-500:])
    c.check('ar/evidence', any((c.state / 'adopt').glob('unit.*')))


def test_adopt_base(c):
    base = c.prefix / 'config' / 'base.json'
    base.parent.mkdir(parents=True, exist_ok=True)
    body = json.dumps({'log': {'loglevel': 'warning'}, 'inbounds': [],
                       'outbounds': [{'tag': 'direct', 'protocol': 'freedom'}],
                       'routing': {'rules': [], 'balancers': []}}, separators=(',', ':'))
    base.write_text(body)
    r = c.install()
    c.check('base/kept-exit', r.returncode == 0, r.stderr[-300:])
    c.check('base/kept', base.read_text() == body)
    rows = manifest_rows(c)
    c.check('base/operator', str(base) in rows and rows[str(base)][4] == 'operator')
    r = c.install(extra=('--adopt-base',))
    c.check('base/adopt-exit', r.returncode == 0, r.stderr[-300:])
    rows = manifest_rows(c)
    c.check('base/adopted', str(base) in rows and rows[str(base)][4] == 'adopted')
    c.check('base/backup', len(list((c.state / 'adopt').glob('*/base.json'))) >= 1)


def test_reinstall_idempotent(c):
    r = c.install()
    c.check('reinstall/first', r.returncode == 0, r.stderr[-300:])
    r = c.install()
    c.check('reinstall/second', r.returncode == 0, r.stderr[-300:])
    rows = manifest_rows(c)
    c.check('reinstall/unit-package', rows[str(c.units / 'xray.service')][4] == 'package')


def test_uninstall_identity(c):
    # (1) content changed after install: the object is kept, listed, and the
    # record survives; the service was still stopped because it matched.
    cc = Case('uninstall-identity-content')
    try:
        cc.check('uid/content/install', cc.install().returncode == 0)
        victim = cc.prefix / 'lib' / 'common.sh'
        victim.write_text(victim.read_text() + '\n# operator edit\n')
        u = cc.uninstall()
        cc.check('uid/content/exit', u.returncode == 5, u.stderr[-400:])
        cc.check('uid/content-kept', victim.exists())
        cc.check('uid/content-listed', str(victim) in u.stderr)
        cc.check('uid/content-manifest-kept', (cc.state / 'installed.manifest').exists())
        log = (cc.sd / 'log').read_text()
        cc.check('uid/content-service-stopped', 'disable --now xray.service' in log)
    finally:
        cc.teardown()

    # (2) same bytes, fresh inode: identity must fail and the object is kept.
    cc = Case('uninstall-identity-inode')
    try:
        cc.check('uid/inode/install', cc.install().returncode == 0)
        victim = cc.prefix / 'lib' / 'common.sh'
        data = victim.read_bytes()
        mode = stat.S_IMODE(victim.stat().st_mode)
        spare = cc.root / 'spare'
        spare.write_bytes(data)
        os.chmod(spare, mode)
        os.replace(spare, victim)          # same bytes, different st_dev/inode
        u = cc.uninstall()
        cc.check('uid/inode/exit', u.returncode == 5, u.stderr[-300:])
        cc.check('uid/inode-present', victim.exists())
        cc.check('uid/inode-others-removed', not (cc.prefix / 'bin' / 'apply.sh').exists())
        cc.check('uid/inode-manifest-kept', (cc.state / 'installed.manifest').exists())
    finally:
        cc.teardown()

    # (3) a row with a foreign install id is never deleted.
    cc = Case('uninstall-identity-foreign')
    try:
        cc.check('uid/foreign/install', cc.install().returncode == 0)
        iid = (cc.state / 'install-id').read_text().strip()
        victim = cc.prefix / 'lib' / 'common.sh'
        m = cc.state / 'installed.manifest'
        lines = []
        for line in m.read_text().splitlines():
            p = line.split(' ')
            if p[2] == str(victim):
                p[3] = 'f' * 32
            lines.append(' '.join(p))
        m.write_text('\n'.join(lines) + '\n')
        u = cc.uninstall()
        cc.check('uid/foreign-exit', u.returncode == 5, u.stderr[-300:])
        cc.check('uid/foreign-kept', victim.exists())
        cc.check('uid/foreign-manifest-kept', m.exists())
        cc.check('uid/install-id-used', iid != 'f' * 32)
    finally:
        cc.teardown()


def test_uninstall_stop_failure(c):
    r = c.install()
    c.check('stop/install', r.returncode == 0, r.stderr[-300:])
    before = tree_snapshot(c.prefix)
    u = c.uninstall(env_extra={'FAKE_STOP_FAIL': '1'})
    after = tree_snapshot(c.prefix)
    c.check('stop/exit', u.returncode == 3, u.stderr[-400:])
    c.check('stop/manifest-kept', (c.state / 'installed.manifest').exists())
    c.check('stop/files-kept', before == after)


def test_uninstall_adopted(c):
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    r = c.install(extra=('--adopt-service',))
    c.check('uad/install', r.returncode == 0, r.stderr[-400:])
    dropin = c.units / 'xray.service.d' / '10-proxy-manager.conf'
    u = c.uninstall()
    c.check('uad/exit', u.returncode == 0, u.stderr[-500:])
    c.check('uad/unit-kept', unit.read_text() == original)
    c.check('uad/dropin-removed', not dropin.exists())
    c.check('uad/manifest-removed', not (c.state / 'installed.manifest').exists())
    c.check('uad/evidence-kept', any((c.state / 'adopt').glob('unit.*')))


def test_uninstall_adopt_unknown(c):
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    r = c.install(extra=('--adopt-service',))
    c.check('uau/install', r.returncode == 0, r.stderr[-400:])
    dropin = c.units / 'xray.service.d' / '10-proxy-manager.conf'
    dropin.write_text(dropin.read_text() + '# operator edit\n')
    u = c.uninstall()
    c.check('uau/exit', u.returncode == 4, u.stderr[-400:])
    c.check('uau/unknown', 'could not prove the adopted unit was restored' in u.stderr,
            u.stderr[-400:])
    c.check('uau/manifest-kept', (c.state / 'installed.manifest').exists())
    c.check('uau/unit-kept', unit.read_text() == original)
    c.check('uau/dropin-kept', dropin.exists())


def test_lock_concurrency(c):
    r = c.install()
    c.check('lock/install', r.returncode == 0, r.stderr[-300:])
    fd = lock_hold(c)
    try:
        before = host_snapshot(c)
        ri = c.install()
        ru = c.upgrade()
        rn = c.uninstall()
        after = host_snapshot(c)
        c.check('lock/install-busy', ri.returncode != 0 and 'another' in ri.stderr,
                ri.stderr[-200:])
        c.check('lock/upgrade-busy', ru.returncode != 0 and 'another' in ru.stderr,
                ru.stderr[-200:])
        c.check('lock/uninstall-busy', rn.returncode != 0 and 'another' in rn.stderr,
                rn.stderr[-200:])
        c.check('lock/no-change', before == after)
    finally:
        release(fd)


def test_lock_injection(c):
    r = c.install()
    c.check('inj/install', r.returncode == 0, r.stderr[-300:])
    lock = c.state / 'apply.lock'
    lock.unlink()
    lock.mkdir()
    ri = c.install()
    ru = c.upgrade()
    rn = c.uninstall()
    c.check('inj/install-fail', ri.returncode != 0)
    c.check('inj/upgrade-fail', ru.returncode != 0)
    c.check('inj/uninstall-fail', rn.returncode != 0)
    c.check('inj/manifest-kept', (c.state / 'installed.manifest').exists())
    lock.rmdir()
    lock.symlink_to('/etc/passwd')
    ri = c.install()
    c.check('inj/symlink-fail', ri.returncode != 0)


def test_sync_probe_refusal(c):
    fake = c.root / 'nosync'
    fake.mkdir()
    (fake / 'sync').write_text(FAKE_SYNC_FAIL)
    (fake / 'sync').chmod(0o755)
    before = host_snapshot(c)
    r = c.install(env_extra={'PATH': '%s:%s' % (fake, os.environ.get('PATH', ''))})
    after = host_snapshot(c)
    c.check('sync/exit', r.returncode != 0, r.stderr[-300:])
    c.check('sync/message', 'sync capability' in r.stderr, r.stderr[-300:])
    c.check('sync/zero-change', before == after)


def test_upgrade_identity(c):
    r = c.install()
    c.check('upg/install', r.returncode == 0, r.stderr[-300:])
    # (1) an edit blocks the upgrade before anything is written.
    victim = c.prefix / 'lib' / 'common.sh'
    original = victim.read_bytes()
    orig_mode = stat.S_IMODE(victim.stat().st_mode)
    victim.write_text(original.decode() + '\n# local edit\n')
    before = tree_snapshot(c.prefix)
    r = c.upgrade()
    after = tree_snapshot(c.prefix)
    c.check('upg/refuse-edit', r.returncode != 0 and 'no longer matches' in r.stderr,
            r.stderr[-400:])
    c.check('upg/no-change', before == after)
    # (2) restore the recorded bytes (same inode) and upgrade for real.
    victim.write_bytes(original)
    os.chmod(victim, orig_mode)
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'lib' / 'json.sh').write_text(
        (c.bundle / 'lib' / 'json.sh').read_text() + '\n# upgraded\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('upg/exit', r.returncode == 0, r.stderr[-500:])
    c.check('upg/new-bytes', (c.prefix / 'lib' / 'json.sh').read_text().endswith('# upgraded\n'))
    rows = manifest_rows(c)
    row = rows[str(c.prefix / 'lib' / 'json.sh')]
    p = c.prefix / 'lib' / 'json.sh'
    c.check('upg/identity', row[5] == '%d:%d' % (p.stat().st_dev, p.stat().st_ino))


def test_upgrade_rollback(c):
    r = c.install()
    c.check('rbk/install', r.returncode == 0, r.stderr[-300:])
    json_sh = c.prefix / 'lib' / 'json.sh'
    original = json_sh.read_bytes()
    orig_ident = '%d:%d' % (json_sh.stat().st_dev, json_sh.stat().st_ino)
    (c.bundle / 'lib' / 'json.sh').write_text(json_sh.read_text() + '\n# new version\n')
    (c.bundle / 'lib' / 'newfile.sh').write_text('#!/bin/sh\n# added by upgrade\n')
    regen_manifest(c.bundle)
    r = c.upgrade(fault='after-replace')
    c.check('rbk/rolled-back', r.returncode == 2, r.stderr[-400:])
    c.check('rbk/restored-bytes', json_sh.read_bytes() == original)
    c.check('rbk/new-file-removed', not (c.prefix / 'lib' / 'newfile.sh').exists())
    # The restore changed the inode, so the manifest must now carry the true
    # identity of the restored file or every later identity check would refuse.
    rows = manifest_rows(c)
    row = rows[str(json_sh)]
    now_ident = '%d:%d' % (json_sh.stat().st_dev, json_sh.stat().st_ino)
    c.check('rbk/true-identity', row[5] == now_ident and now_ident != orig_ident,
            '%s vs %s' % (row[5], now_ident))
    # A clean retry then succeeds on the restored tree.
    r = c.upgrade()
    c.check('rbk/retry', r.returncode == 0, r.stderr[-400:])
    c.check('rbk/applied', (c.prefix / 'lib' / 'newfile.sh').is_file())


def test_upgrade_remove_drift(c):
    """Path A': a drifted file that is *removed* no longer blocks the upgrade.

    The CAS refuses "recorded but different"; a missing path is treated as not
    installed and is written from the bundle. State, device identity and the
    applied generation are untouched either way.
    """
    r = c.install()
    c.check('upgd/install', r.returncode == 0, r.stderr[-300:])
    victim = c.prefix / 'core' / 'sample.sh'
    original = victim.read_bytes()
    victim.write_text(original.decode() + '\n# local drift\n')
    before_state = (c.prefix / 'state' / 'device-id').read_bytes()
    victim.unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('upgd/exit', r.returncode == 0, r.stderr[-400:])
    c.check('upgd/restored', victim.read_bytes() == original)
    c.check('upgd/state-kept', (c.prefix / 'state' / 'device-id').read_bytes() == before_state)
    c.check('upgd/version', (c.prefix / 'VERSION').read_text().strip() == '1.2.0')


def test_upgrade_legacy_baseline(c):
    """Upgrade from a 1.1.1-shaped installation with the NEW bundle's upgrade
    entry: obsolete package files and their manifest rows are removed, bundled
    docs/metadata follow the new bundle, and an old configuration with retired
    keys keeps working for status and the next apply."""
    legacy = {
        'core/check-pools.sh': '#!/bin/sh\n# legacy health helper\n',
        'platform/linux/health.sh': '#!/bin/sh\n# legacy health\n',
        'platform/linux/reload.sh': '#!/bin/sh\n# legacy reload\n',
    }
    for rel, body in legacy.items():
        p = c.bundle / rel
        p.write_text(body)
        p.chmod(0o755)
    (c.bundle / 'VERSION').write_text('1.1.1\n')
    regen_manifest(c.bundle)
    c.conf.write_text(c.conf.read_text() + 'HEALTH_TIMEOUT=60\nAPPLY_SETTLE_SECONDS=10\n')
    c.conf.chmod(0o600)
    r = c.install()
    c.check('leg/install', r.returncode == 0, r.stderr[-500:])
    old_conf = (c.prefix / 'config' / 'package.conf').read_bytes()
    for rel in legacy:
        c.check('leg/installed-%s' % rel.replace('/', '-'),
                (c.prefix / rel).is_file())
    # The new bundle no longer ships the legacy files; docs/metadata change.
    for rel in legacy:
        (c.bundle / rel).unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'docs' / 'README.md').write_text(
        (c.bundle / 'docs' / 'README.md').read_text() + '\n# 1.2.0 docs\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('leg/exit', r.returncode == 0, r.stderr[-600:])
    for rel in legacy:
        c.check('leg/removed-%s' % rel.replace('/', '-'),
                not (c.prefix / rel).exists())
        c.check('leg/reported-%s' % rel.replace('/', '-'),
                ('removed obsolete payload %s' % rel) in r.stderr, r.stderr[-600:])
    rows = manifest_rows(c)
    c.check('leg/no-rows', all(str(c.prefix / rel) not in rows for rel in legacy))
    c.check('leg/version', (c.prefix / 'VERSION').read_text().strip() == '1.2.0')
    c.check('leg/docs', (c.prefix / 'docs' / 'README.md').read_text().endswith('# 1.2.0 docs\n'))
    c.check('leg/manifest-synced',
            (c.prefix / 'MANIFEST.sha256').read_bytes() ==
            (c.bundle / 'MANIFEST.sha256').read_bytes())
    c.check('leg/conf-kept', (c.prefix / 'config' / 'package.conf').read_bytes() == old_conf)
    s = c.status(('--json',))
    c.check('leg/status-old-conf', s.returncode == 0 and
            json.loads(s.stdout).get('version') == '1.2.0',
            (s.stdout + s.stderr)[-500:])
    c.engine = '1.2.0'
    c.publish(c.make_source())
    a = c.apply()
    c.check('leg/apply-old-conf', a.returncode == 0, (a.stdout + a.stderr)[-600:])


def test_upgrade_keeps_changed_obsolete(c):
    """A changed obsolete file is never deleted: it is reported, kept byte for
    byte, and its installed-manifest row survives."""
    old = c.bundle / 'core' / 'check-pools.sh'
    old.write_text('#!/bin/sh\n# legacy health helper\n')
    old.chmod(0o755)
    (c.bundle / 'VERSION').write_text('1.1.1\n')
    regen_manifest(c.bundle)
    r = c.install()
    c.check('chg/install', r.returncode == 0, r.stderr[-400:])
    installed = c.prefix / 'core' / 'check-pools.sh'
    installed.write_text(installed.read_text() + '# operator edit\n')
    kept = installed.read_bytes()
    old.unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('chg/exit', r.returncode == 0, r.stderr[-500:])
    c.check('chg/kept', installed.is_file() and installed.read_bytes() == kept)
    c.check('chg/reported', 'kept changed obsolete file: core/check-pools.sh' in r.stderr,
            r.stderr[-500:])
    c.check('chg/row-kept', str(installed) in manifest_rows(c))


def test_upgrade_rollback_obsolete(c):
    """A failed upgrade restores a deleted obsolete file and the pre-upgrade
    installed record (with true identities) and leaves a rolled-back journal."""
    old = c.bundle / 'core' / 'check-pools.sh'
    old.write_text('#!/bin/sh\n# legacy health helper\n')
    old.chmod(0o755)
    (c.bundle / 'VERSION').write_text('1.1.1\n')
    regen_manifest(c.bundle)
    r = c.install()
    c.check('rbo/install', r.returncode == 0, r.stderr[-400:])
    installed = c.prefix / 'core' / 'check-pools.sh'
    original = installed.read_bytes()
    json_sh = c.prefix / 'lib' / 'json.sh'
    json_original = json_sh.read_bytes()
    old.unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'lib' / 'json.sh').write_text(
        (c.bundle / 'lib' / 'json.sh').read_text() + '\n# new version\n')
    regen_manifest(c.bundle)
    r = c.upgrade(fault='after-replace')
    c.check('rbo/exit', r.returncode == 2, r.stderr[-500:])
    c.check('rbo/obsolete-restored', installed.is_file() and
            installed.read_bytes() == original)
    c.check('rbo/json-restored', json_sh.read_bytes() == json_original)
    c.check('rbo/version-restored', (c.prefix / 'VERSION').read_text().strip() == '1.1.1')
    rows = manifest_rows(c)
    row = rows.get(str(installed))
    c.check('rbo/row-restored', row is not None and row[0] == sha_file(installed) and
            row[5] == '%d:%d' % (installed.stat().st_dev, installed.stat().st_ino),
            str(row))
    c.check('rbo/journal',
            json.loads((c.state / 'upgrade.json').read_text()).get('phase') == 'rolled-back')
    # A clean retry removes the obsolete file again.
    r = c.upgrade()
    c.check('rbo/retry', r.returncode == 0, r.stderr[-500:])
    c.check('rbo/retry-removed', not installed.exists())


def test_upgrade_rollback_unconfirmed(c):
    """Exit 3 when the rollback cannot be confirmed: backup and records stay,
    the journal says rollback-unconfirmed, and the tree is not claimed restored."""
    r = c.install()
    c.check('rbu/install', r.returncode == 0, r.stderr[-400:])
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'lib' / 'json.sh').write_text(
        (c.bundle / 'lib' / 'json.sh').read_text() + '\n# new version\n')
    regen_manifest(c.bundle)
    r = c.upgrade(fault='rollback')
    c.check('rbu/exit', r.returncode == 3, r.stderr[-500:])
    c.check('rbu/journal',
            json.loads((c.state / 'upgrade.json').read_text()).get('phase') == 'rollback-unconfirmed')
    c.check('rbu/not-restored',
            (c.prefix / 'lib' / 'json.sh').read_text().endswith('# new version\n'))
    tokens = list((c.state / 'upgrade-backup').iterdir())
    c.check('rbu/backup-kept', len(tokens) == 1 and
            (tokens[0] / 'manifest.before').is_file() and
            (tokens[0] / 'installed.before').is_file() and
            (tokens[0] / 'tree' / 'lib' / 'json.sh').is_file())


def test_jq_config_path(c):
    hooks = LINUX / 'platform' / 'linux' / 'v11-hooks.sh'
    script = ('. %s; . %s; conf_load %s; export JQ_BIN; . %s; _v11_jq'
              % (LINUX / 'lib' / 'common.sh', LINUX / 'lib' / 'paths.sh',
                 c.conf, hooks))
    # A PATH that has the shell utilities conf_load needs but *no* jq.
    tools = c.root / 'nojq'
    tools.mkdir(exist_ok=True)
    for tool in ('stat', 'tr', 'sed', 'cat', 'dirname', 'id'):
        src = shutil.which(tool)
        if src:
            (tools / tool).symlink_to(src)
    env = dict(os.environ)
    env.update({'PATH': str(tools), 'JQ_BIN': REAL_JQ,
                'V11_JQ_BIN': '/nonexistent/jq'})
    r = subprocess.run(['/bin/sh', '-c', script], env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    c.check('jqcfg/exit', r.returncode == 0, r.stderr[-300:])
    c.check('jqcfg/path', r.stdout.strip() == REAL_JQ, r.stdout)
    # apply.sh and guard.sh must export the configured value themselves.
    for f in (LINUX / 'bin' / 'apply.sh', LINUX / 'platform' / 'linux' / 'guard.sh'):
        text = f.read_text()
        c.check('jqcfg/export-%s' % f.name, 'export JQ_BIN' in text)

    # End to end: a PATH with every tool except jq still installs and applies,
    # because the transaction only ever uses the configured JQ_BIN.
    nj = c.root / 'no-jq'
    nj.mkdir(exist_ok=True)
    for d in ('/usr/local/sbin', '/usr/local/bin', '/usr/sbin', '/usr/bin', '/sbin', '/bin'):
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            if name == 'jq' or (nj / name).exists():
                continue
            try:
                (nj / name).symlink_to(os.path.join(d, name))
            except OSError:
                pass
    r = c.install(env_extra={'PATH': str(nj)})
    c.check('jqcfg/install-no-jq', r.returncode == 0, r.stderr[-400:])
    src = c.make_source()
    c.publish(src)
    r = c.apply(env_extra={'PATH': str(nj)})
    c.check('jqcfg/apply-no-jq', r.returncode == 0, (r.stdout + r.stderr)[-500:])


def test_contract_parity(c):
    """Every shared file is compared byte-for-byte with the shared source.

    The comparison is over the *whole* file set of contract/, core/ and
    schema/ (in both directions), so a file added on one side cannot silently
    escape parity. The three documented exceptions are linux-specific by
    design.
    """
    exempt = {
        'core/apply.sh': 'linux ships a deprecation stub; the legacy core is shared only',
        'core/sample.sh': 'the linux sampler carries the configured port window',
        'core/base-config.jq': 'linux-only base config renderer',
    }
    checked = 0
    for sub in ('contract', 'core', 'schema'):
        lfiles = {p.relative_to(LINUX).as_posix()
                  for p in (LINUX / sub).rglob('*') if p.is_file()}
        cfiles = {p.relative_to(COMMON).as_posix()
                  for p in (COMMON / sub).rglob('*') if p.is_file()}
        for rel in sorted(lfiles | cfiles):
            if rel in exempt:
                continue
            got = LINUX / rel
            want = COMMON / rel
            same = got.is_file() and want.is_file() and \
                subprocess.run(['cmp', '-s', str(got), str(want)]).returncode == 0
            c.check('parity/%s' % rel, same,
                    'packaged copy drifted from %s' % want)
            checked += 1
    c.check('parity/count', checked >= 15, checked)

    scripts = list((LINUX / 'bin').glob('*.sh')) + list((LINUX / 'lib').glob('*.sh')) + \
        list((LINUX / 'platform' / 'linux').glob('*.sh')) + \
        list((LINUX / 'contract').glob('*.sh'))
    busybox = shutil.which('busybox')
    for sh in scripts:
        r = subprocess.run(['sh', '-n', str(sh)], capture_output=True)
        c.check('syntax/%s' % sh.name, r.returncode == 0, r.stderr.decode()[-200:])
        if busybox:
            r = subprocess.run([busybox, 'sh', '-n', str(sh)], capture_output=True)
            c.check('syntax-busybox/%s' % sh.name, r.returncode == 0,
                    r.stderr.decode()[-200:])


def clear_log(c):
    p = c.sd / 'log'
    if p.exists():
        p.unlink()


def test_install_rollback(c):
    """A failure inside the locked install body rolls back every published
    object, directory and service start it made."""
    for hook, label in (('after-payload', 'payload'), ('before-manifest', 'manifest')):
        cc = Case('install-rollback-' + label)
        try:
            before = host_snapshot(cc)
            r = cc.install(fault=hook)
            after = host_snapshot(cc)
            cc.check('rb/%s/exit' % label, r.returncode != 0, r.stderr[-300:])
            cc.check('rb/%s/zero-change' % label, before == after,
                     str(set(before.items()) ^ set(after.items()))[:300])
            cc.check('rb/%s/no-manifest' % label,
                     not (cc.state / 'installed.manifest').exists())
            cc.check('rb/%s/no-prefix-content' % label,
                     not cc.prefix.exists() or not any(cc.prefix.iterdir()))
        finally:
            cc.teardown()

    # A started unit must be stopped and disabled again by the rollback.
    cc = Case('install-rollback-start')
    try:
        before = host_snapshot(cc)
        r = cc.install(fault='after-start')
        after = host_snapshot(cc)
        cc.check('rb/start/exit', r.returncode != 0, r.stderr[-300:])
        cc.check('rb/start/zero-change', before == after,
                 str(set(before.items()) ^ set(after.items()))[:300])
        log = (cc.sd / 'log').read_text() if (cc.sd / 'log').exists() else ''
        cc.check('rb/start/disabled', 'disable --now xray.service' in log, log[-300:])
        cc.check('rb/start/service-down', not (cc.sd / 'pid').exists())
        cc.check('rb/start/no-manifest', not (cc.state / 'installed.manifest').exists())
    finally:
        cc.teardown()


def test_install_identity_swap(c):
    """An identical file that appears between preflight and publish is not
    adopted; the install refuses and rolls back."""
    before = host_snapshot(c)
    r = c.install(fault='before-publish')
    after = host_snapshot(c)
    c.check('swap/refused', r.returncode != 0, r.stderr[-300:])
    c.check('swap/message', 'does not record' in r.stderr, r.stderr[-400:])
    c.check('swap/zero-change', before == after,
            str(set(before.items()) ^ set(after.items()))[:300])
    c.check('swap/no-manifest', not (c.state / 'installed.manifest').exists())


def test_install_replace_binaries(c):
    """--replace-binaries needs the full identity CAS (including inode); an
    identical but unrecorded binary is never adopted."""
    vendor = LINUX.parent.parent / 'vendor' / 'linux' / 'amd64'
    if not vendor.is_dir():
        c.check('bin/vendor-present', False, str(vendor))
        return
    dst = c.bundle / 'vendor' / 'linux' / 'amd64'
    dst.mkdir(parents=True)
    for f in vendor.iterdir():
        os.link(f, dst / f.name)
    regen_manifest(c.bundle)
    conf = c.conf.read_text()
    conf = conf.replace('JQ_BIN=%s' % REAL_JQ, 'JQ_BIN=%s' % (c.bin / 'jq'))
    conf = conf.replace('CURL_BIN=%s' % c.curl, 'CURL_BIN=%s' % (c.bin / 'curl'))
    conf = conf.replace('XRAY_BIN=%s' % c.xray, 'XRAY_BIN=%s' % (c.bin / 'xray'))
    c.conf.write_text(conf)
    c.conf.chmod(0o600)

    env = {'FAKE_XRAY_BIN': str(c.bin / 'xray')}
    # --replace-binaries is the explicit opt-in to destinations outside the
    # package; without it a bundled install publishes under $PREFIX/bin.
    r = c.install(extra=('--replace-binaries',), with_binaries=True, env_extra=env)
    c.check('bin/install', r.returncode == 0, r.stderr[-400:])
    installed = c.bin / 'jq'
    rows = manifest_rows(c)
    c.check('bin/recorded', str(installed) in rows and rows[str(installed)][4] == 'package')
    # An identical reinstall is fine (same record, same inode).
    r = c.install(extra=('--replace-binaries',), with_binaries=True, env_extra=env)
    c.check('bin/reinstall', r.returncode == 0, r.stderr[-300:])
    # Edited bytes: the record no longer matches, so --replace-binaries refuses.
    original = installed.read_bytes()
    installed.write_bytes(original + b'\n# edit\n')
    before = host_snapshot(c)
    r = c.install(extra=('--replace-binaries',), with_binaries=True, env_extra=env)
    after = host_snapshot(c)
    c.check('bin/edit-refused', r.returncode != 0, r.stderr[-300:])
    c.check('bin/edit-message', 'not an unchanged package object' in r.stderr, r.stderr[-400:])
    c.check('bin/edit-zero-change', before == after)
    # Restore the bytes with a fresh inode: identity (including st_ino) fails.
    spare = c.root / 'spare-jq'
    spare.write_bytes(original)
    os.chmod(spare, 0o755)
    os.replace(spare, installed)
    r = c.install(extra=('--replace-binaries',), with_binaries=True, env_extra=env)
    c.check('bin/inode-refused', r.returncode != 0, r.stderr[-300:])
    # Drop the record: identical bytes that are not ours are still refused.
    m = c.state / 'installed.manifest'
    kept = [l for l in m.read_text().splitlines() if l.split(' ')[2] != str(installed)]
    m.write_text('\n'.join(kept) + '\n')
    r = c.install(extra=('--replace-binaries',), with_binaries=True, env_extra=env)
    c.check('bin/unrecorded-refused', r.returncode != 0, r.stderr[-300:])
    c.check('bin/unrecorded-message', 'does not record' in r.stderr, r.stderr[-400:])


def test_install_bundled_binaries_default(c):
    """The default install (--with-binaries) never touches a system path.

    The blocking case is a host where /usr/bin/jq, /usr/bin/curl and an Xray
    asset directory already exist with different bytes. The vended binaries are
    package objects under $PREFIX/bin, the installed configuration names them
    there, and the pre-existing files keep their exact bytes.
    """
    if c._fake_vendor() is None:
        c.check('bundled/arch', False, platform.machine())
        return
    conf, sysbin = c.system_path_config()
    jq_before = sha_file(sysbin / 'jq')
    curl_before = sha_file(sysbin / 'curl')
    host_jq = Path('/usr/bin/jq')
    host_before = sha_file(host_jq) if host_jq.is_file() else None
    env = {'FAKE_XRAY_BIN': str(c.prefix / 'bin' / 'xray')}

    r = c.install(conf=conf, default_binaries=True, env_extra=env)
    c.check('bundled/exit', r.returncode == 0, r.stderr[-500:])
    c.check('bundled/system-jq-untouched', sha_file(sysbin / 'jq') == jq_before)
    c.check('bundled/system-curl-untouched', sha_file(sysbin / 'curl') == curl_before)
    if host_before is not None:
        c.check('bundled/host-jq-untouched', sha_file(host_jq) == host_before)

    values = read_conf(c.prefix / 'config' / 'package.conf')
    c.check('bundled/conf-jq', values.get('JQ_BIN') == str(c.prefix / 'bin' / 'jq'),
            str(values.get('JQ_BIN')))
    c.check('bundled/conf-curl', values.get('CURL_BIN') == str(c.prefix / 'bin' / 'curl'),
            str(values.get('CURL_BIN')))
    c.check('bundled/conf-xray', values.get('XRAY_BIN') == str(c.prefix / 'bin' / 'xray'),
            str(values.get('XRAY_BIN')))
    c.check('bundled/conf-assets',
            values.get('XRAY_ASSET_DIR') == str(c.prefix / 'share' / 'xray'),
            str(values.get('XRAY_ASSET_DIR')))
    c.check('bundled/other-values-kept', values.get('GUARD_TICK') == '300' and
            values.get('PREFIX') == str(c.prefix))
    for name in ('jq', 'curl', 'xray'):
        p = c.prefix / 'bin' / name
        c.check('bundled/%s-exec' % name,
                p.is_file() and not p.is_symlink() and
                stat.S_IMODE(p.stat().st_mode) == 0o755 and os.access(p, os.X_OK))
    c.check('bundled/assets',
            (c.prefix / 'share' / 'xray' / 'geoip.dat').is_file() and
            (c.prefix / 'share' / 'xray' / 'geosite.dat').is_file())
    c.check('bundled/unit-package-xray',
            ('ExecStart=%s run' % (c.prefix / 'bin' / 'xray')) in
            (c.units / 'xray.service').read_text())
    rows = manifest_rows(c)
    for name in ('jq', 'curl', 'xray'):
        p = c.prefix / 'bin' / name
        row = rows.get(str(p))
        c.check('bundled/%s-recorded' % name,
                row is not None and row[4] == 'package' and
                row[0] == sha_file(p) and row[1] == '755')
    # A second run with the same configuration is idempotent.
    r = c.install(conf=conf, default_binaries=True, env_extra=env)
    c.check('bundled/reinstall', r.returncode == 0, r.stderr[-400:])


def test_bundled_binaries_upgrade_uninstall(c):
    """An upgrade keeps the package binaries and their record; uninstall takes
    them away with PREFIX and leaves the pre-existing system files alone."""
    if c._fake_vendor() is None:
        c.check('bun/arch', False, platform.machine())
        return
    conf, sysbin = c.system_path_config()
    jq_before = sha_file(sysbin / 'jq')
    curl_before = sha_file(sysbin / 'curl')
    env = {'FAKE_XRAY_BIN': str(c.prefix / 'bin' / 'xray')}
    r = c.install(conf=conf, default_binaries=True, env_extra=env)
    c.check('bun/install', r.returncode == 0, r.stderr[-500:])
    jq_path = c.prefix / 'bin' / 'jq'
    jq_sha = sha_file(jq_path)

    # Upgrade: code only. The packaged binaries are not in a bundle manifest,
    # so they must neither move nor lose their identity record (otherwise the
    # following uninstall would leave them behind).
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'lib' / 'json.sh').write_text(
        (c.bundle / 'lib' / 'json.sh').read_text() + '\n# upgraded\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('bun/upgrade', r.returncode == 0, r.stderr[-500:])
    c.check('bun/jq-kept', jq_path.is_file() and sha_file(jq_path) == jq_sha and
            stat.S_IMODE(jq_path.stat().st_mode) == 0o755)
    rows = manifest_rows(c)
    row = rows.get(str(jq_path))
    c.check('bun/record-kept',
            row is not None and row[0] == jq_sha and row[4] == 'package' and
            row[5] == '%d:%d' % (jq_path.stat().st_dev, jq_path.stat().st_ino),
            str(row))
    values = read_conf(c.prefix / 'config' / 'package.conf')
    c.check('bun/conf-consistent', values.get('JQ_BIN') == str(jq_path) and
            os.access(values.get('JQ_BIN'), os.X_OK) and
            values.get('CURL_BIN') == str(c.prefix / 'bin' / 'curl'))

    u = c.uninstall()
    c.check('bun/uninstall', u.returncode == 0, u.stderr[-500:])
    c.check('bun/jq-removed', not jq_path.exists())
    c.check('bun/curl-removed', not (c.prefix / 'bin' / 'curl').exists())
    c.check('bun/assets-removed',
            not (c.prefix / 'share' / 'xray' / 'geoip.dat').exists())
    c.check('bun/system-untouched',
            sha_file(sysbin / 'jq') == jq_before and
            sha_file(sysbin / 'curl') == curl_before)


def test_without_binaries_requires_tools(c):
    """--without-binaries keeps the system-path behaviour: a missing tool is a
    clear refusal before the first write; present tools are used as written."""
    missing = c.root / 'missing'
    conf = c.conf.read_text()
    conf = conf.replace('JQ_BIN=%s' % REAL_JQ, 'JQ_BIN=%s' % (missing / 'jq'))
    conf = conf.replace('CURL_BIN=%s' % c.curl, 'CURL_BIN=%s' % (missing / 'curl'))
    path = c.root / 'package.conf.missing'
    path.write_text(conf)
    path.chmod(0o600)
    before = host_snapshot(c)
    r = c.install(conf=path)
    after = host_snapshot(c)
    c.check('wb/exit', r.returncode != 0, r.stderr[-300:])
    c.check('wb/message',
            'required executable not found: JQ_BIN=%s' % (missing / 'jq') in r.stderr,
            r.stderr[-400:])
    c.check('wb/zero-change', before == after)
    c.check('wb/no-prefix', not c.prefix.exists())
    # With the tools present nothing is rendered: the installed configuration
    # is the source byte for byte, as before this change.
    r = c.install()
    c.check('wb/system-install', r.returncode == 0, r.stderr[-400:])
    c.check('wb/config-verbatim',
            (c.prefix / 'config' / 'package.conf').read_bytes() == c.conf.read_bytes())


def test_migrate_system_layout(c):
    """An installation whose record names system-path binaries is moved in place
    by a bundled reinstall: the configuration is re-rendered (journalled), the
    binaries are published under PREFIX and the unit is re-rendered."""
    if c._fake_vendor() is None:
        c.check('mig/arch', False, platform.machine())
        return
    conf, sysbin = c.system_path_config(fixtures=False)
    # Reproduce the old layout: the vended binaries were written to the
    # configured system paths and recorded there (paths that were absent).
    r = c.install(extra=('--replace-binaries',), with_binaries=True, conf=conf,
                  env_extra={'FAKE_XRAY_BIN': str(sysbin / 'xray')})
    c.check('mig/old-install', r.returncode == 0, r.stderr[-500:])
    old_jq_sha = sha_file(sysbin / 'jq')
    c.check('mig/old-record', str(sysbin / 'jq') in manifest_rows(c))

    r = c.install(conf=conf, default_binaries=True, extra=('--update-units',),
                  env_extra={'FAKE_XRAY_BIN': str(c.prefix / 'bin' / 'xray')})
    c.check('mig/new-install', r.returncode == 0, r.stderr[-600:])
    c.check('mig/config-migrated',
            'configuration now names the bundled binaries' in r.stderr, r.stderr[-600:])
    values = read_conf(c.prefix / 'config' / 'package.conf')
    c.check('mig/conf-jq', values.get('JQ_BIN') == str(c.prefix / 'bin' / 'jq'))
    c.check('mig/conf-curl', values.get('CURL_BIN') == str(c.prefix / 'bin' / 'curl'))
    c.check('mig/conf-assets',
            values.get('XRAY_ASSET_DIR') == str(c.prefix / 'share' / 'xray'))
    c.check('mig/binaries',
            all(os.access(c.prefix / 'bin' / n, os.X_OK) for n in ('jq', 'curl', 'xray')))
    c.check('mig/unit',
            ('ExecStart=%s run' % (c.prefix / 'bin' / 'xray')) in
            (c.units / 'xray.service').read_text())
    # The old system copy is neither deleted nor rewritten by the migration.
    c.check('mig/old-copy-untouched', sha_file(sysbin / 'jq') == old_jq_sha)
    rows = manifest_rows(c)
    c.check('mig/old-row-dropped', str(sysbin / 'jq') not in rows)
    c.check('mig/new-row', str(c.prefix / 'bin' / 'jq') in rows)


def test_adopt_unknown_state(c):
    """An unreadable is-active answer refuses the takeover before any change."""
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    r = c.install(extra=('--adopt-service',), env_extra={'FAKE_ISACTIVE_FAIL': '1'})
    c.check('au/exit', r.returncode != 0, r.stderr[-300:])
    c.check('au/state-unknown',
            'while its service state is unknown' in r.stderr, r.stderr[-400:])
    c.check('au/unit-kept', unit.read_text() == original)
    c.check('au/no-dropin', not (c.units / 'xray.service.d' / '10-proxy-manager.conf').exists())


def test_adopt_capture_change(c):
    """A drop-in that appears between capture and takeover refuses it."""
    unit = c.units / 'xray.service'
    unit.write_text('[Service]\nExecStart=/opt/other/xray -c /etc/other.json\n')
    original = unit.read_text()
    r = c.install(extra=('--adopt-service',),
                  fault='adopt-capture-change')
    c.check('acc/exit', r.returncode != 0, r.stderr[-300:])
    c.check('acc/changed', 'objects changed during capture' in r.stderr,
            r.stderr[-400:])
    c.check('acc/unit-kept', unit.read_text() == original)
    c.check('acc/no-dropin',
            not (c.units / 'xray.service.d' / '10-proxy-manager.conf').exists())


def test_uninstall_manifest_malformed(c):
    """A five-field record refuses the whole uninstall before any stop."""
    r = c.install()
    c.check('mm/install', r.returncode == 0, r.stderr[-300:])
    m = c.state / 'installed.manifest'
    lines = m.read_text().splitlines()
    first = lines[0].split(' ')
    lines[0] = ' '.join(first[:5])          # old five-field form
    m.write_text('\n'.join(lines) + '\n')
    clear_log(c)
    before = tree_snapshot(c.prefix)
    u = c.uninstall()
    c.check('mm/exit', u.returncode == 7, u.stderr[-300:])
    c.check('mm/message', 'installed.manifest is malformed' in u.stderr, u.stderr[-300:])
    log = (c.sd / 'log').read_text() if (c.sd / 'log').exists() else ''
    c.check('mm/no-stop', 'disable' not in log, log[-300:])
    c.check('mm/manifest-kept', m.exists())
    c.check('mm/files-kept', before == tree_snapshot(c.prefix))


def test_uninstall_identity_stop(c):
    """A unit whose identity changed is not stopped and nothing is deleted."""
    r = c.install()
    c.check('uis/install', r.returncode == 0, r.stderr[-300:])
    unit = c.units / 'xray.service'
    unit.write_text(unit.read_text() + '\n# operator edit\n')
    clear_log(c)
    u = c.uninstall()
    c.check('uis/exit', u.returncode == 6, u.stderr[-300:])
    log = (c.sd / 'log').read_text() if (c.sd / 'log').exists() else ''
    c.check('uis/no-stop', 'disable' not in log, log[-300:])
    c.check('uis/unit-kept', unit.exists())
    c.check('uis/manifest-kept', (c.state / 'installed.manifest').exists())
    c.check('uis/files-kept', (c.prefix / 'bin' / 'apply.sh').exists())


def test_uninstall_query_failure(c):
    """An is-active query failure is not "inactive": the record is kept."""
    r = c.install()
    c.check('uq/install', r.returncode == 0, r.stderr[-300:])
    u = c.uninstall(env_extra={'FAKE_ISACTIVE_FAIL': '1'})
    c.check('uq/exit', u.returncode == 3, u.stderr[-300:])
    c.check('uq/manifest-kept', (c.state / 'installed.manifest').exists())
    c.check('uq/files-kept', (c.prefix / 'bin' / 'apply.sh').exists())


def test_lock_bootstrap(c):
    """A lock that cannot be taken changes no installation state."""
    c.state.mkdir(parents=True)
    (c.state / 'apply.lock').write_text('')
    fd = lock_hold(c)
    try:
        r = c.install()
    finally:
        release(fd)
    c.check('lb/exit', r.returncode != 0 and 'another' in r.stderr, r.stderr[-300:])
    c.check('lb/no-sync-mode', not (c.state / 'sync-mode').exists())
    c.check('lb/no-install-id', not (c.state / 'install-id').exists())
    c.check('lb/no-params', not (c.state / 'params').exists())
    c.check('lb/no-payload', not (c.prefix / 'bin').exists())
    c.check('lb/no-manifest', not (c.state / 'installed.manifest').exists())


def test_pending_inside_lock(c):
    """Pending transactions are refused by uninstall/upgrade under the lock."""
    r = c.install()
    c.check('pend/install', r.returncode == 0, r.stderr[-300:])
    (c.state / 'pending.json').write_text('{"attempt":"x"}\n')
    before = host_snapshot(c)
    u = c.uninstall()
    c.check('pend/uninstall',
            u.returncode != 0 and 'a transaction is pending; settle it' in u.stderr,
            u.stderr[-300:])
    p = c.upgrade()
    c.check('pend/upgrade',
            p.returncode != 0 and 'a transaction is pending; settle it' in p.stderr,
            p.stderr[-300:])
    c.check('pend/zero-change', before == host_snapshot(c))



def test_install_replace_race(c):
    """A target that changes between preflight and the swap is not overwritten."""
    r = c.install()
    c.check('irr/install', r.returncode == 0, r.stderr[-300:])
    newconf = c.root / 'package.conf.new'
    newconf.write_text(c.conf.read_text().replace('GUARD_TICK=300', 'GUARD_TICK=301'))
    newconf.chmod(0o600)
    shutil.copyfile(newconf, c.prefix / 'config' / 'package.conf')
    (c.prefix / 'config' / 'package.conf').chmod(0o600)
    m = c.state / 'installed.manifest'
    before_manifest = m.read_bytes()
    r = c.install(extra=('--update-units',), conf=newconf,
                  fault='before-replace')
    c.check('irr/exit', r.returncode != 0, r.stderr[-300:])
    c.check('irr/message', 'identity changed since preflight' in r.stderr, r.stderr[-400:])
    c.check('irr/manifest-kept', m.read_bytes() == before_manifest)
    c.check('irr/xray-untouched',
            'tick' not in (c.units / 'xray.service').read_text())


def test_upgrade_replace_race(c):
    """Upgrade re-proves each target immediately before the swap."""
    r = c.install()
    c.check('urr/install', r.returncode == 0, r.stderr[-300:])
    version = c.prefix / 'VERSION'
    original = version.read_bytes()
    (c.bundle / 'VERSION').write_text('1.2.9\n')
    regen_manifest(c.bundle)
    r = c.upgrade(fault='before-replace')
    c.check('urr/exit', r.returncode == 2, r.stderr[-300:])
    c.check('urr/message', 'identity changed since the upgrade check' in r.stderr,
            r.stderr[-400:])
    c.check('urr/restored', version.read_bytes() == original)



def build_with_owner_rules(build_jq, workdir, base, owner_rules):
    """Run build.jq on one fixture: one measured node, no pools, owner rules."""
    workdir.mkdir(parents=True, exist_ok=True)
    docs = {
        'snapshot': {'nodes': [{
            'tag': 'n1', 'source_id': 's1',
            'outbound': {'tag': 'n1', 'protocol': 'vless',
                         'settings': {'vnext': [{
                             'address': '192.0.2.1', 'port': 443,
                             'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                        'encryption': 'none'}]}]},
                         'streamSettings': {'network': 'tcp'}}}]},
        'measurements': [{'tag': 'n1', 'eligible': True, 'score': 1.0,
                          'country': 'US', 'sites': {}}],
        'rules': {'pools': [], 'default_pool': {'name': 'auto', 'take': 1}},
        'devices': {'devices': [{'health_port': 10810, 'inbounds': [],
                                 'owner_rules': owner_rules, 'dns': {}}]},
    }
    args = [REAL_JQ, '-e']
    for name in ('snapshot', 'measurements', 'rules', 'devices'):
        path = workdir / (name + '.json')
        path.write_text(json.dumps(docs[name], separators=(',', ':')) + '\n')
        args += ['--slurpfile', name, str(path)]
    base_path = workdir / 'base.json'
    base_path.write_text(json.dumps(base, separators=(',', ':')) + '\n')
    result = subprocess.run(args + ['-f', str(build_jq), str(base_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, timeout=60)
    if result.returncode != 0:
        raise AssertionError('build.jq failed: %s' % result.stderr[-500:])
    return json.loads(result.stdout)


def test_build_conventional_outbounds(c):
    """Owner rules naming direct/block get the missing conventional outbound."""
    jq_program = LINUX / 'core' / 'build.jq'
    work = c.root / 'build-jq'
    doc = build_with_owner_rules(jq_program, work / 'missing', {'outbounds': []}, [
        {'type': 'field', 'domain': ['geoip:private', 'geoip:cn'],
         'outboundTag': 'direct', 'ruleTag': 'owner:cn'},
        {'type': 'field', 'domain': ['geosite:private', 'geosite:cn'],
         'outboundTag': 'block', 'ruleTag': 'owner:block'},
    ])
    outs = {item['tag']: item for item in doc['outbounds']}
    c.check('build-jq/direct', outs.get('direct', {}).get('protocol') == 'freedom', str(outs))
    c.check('build-jq/block', outs.get('block', {}).get('protocol') == 'blackhole', str(outs))
    c.check('build-jq/settings',
            outs.get('direct', {}).get('settings') == {} and
            outs.get('block', {}).get('settings') == {})
    c.check('build-jq/unique-tags', len(outs) == len(doc['outbounds']))
    doc = build_with_owner_rules(
        jq_program, work / 'present',
        {'outbounds': [{'tag': 'direct', 'protocol': 'freedom', 'settings': {}}]},
        [{'type': 'field', 'domain': ['geoip:cn'],
          'outboundTag': 'direct', 'ruleTag': 'owner:cn'}])
    tags = [item['tag'] for item in doc['outbounds']]
    c.check('build-jq/no-duplicate', tags.count('direct') == 1, str(tags))
    c.check('build-jq/block-absent', 'block' not in tags, str(tags))
    doc = build_with_owner_rules(jq_program, work / 'none', {'outbounds': []}, [
        {'type': 'field', 'domain': ['example.com'],
         'balancerTag': 'auto', 'ruleTag': 'owner:site'}])
    tags = [item['tag'] for item in doc['outbounds']]
    c.check('build-jq/no-reference', 'direct' not in tags and 'block' not in tags, str(tags))


def test_target_path_safety(c):
    """The install root is judged by its own contents, not by anything else on
    the host: a lookalike tree elsewhere is neither read nor touched, while a
    path that is really occupied, a symlink or a plain file is still refused
    before the first write."""
    decoy = c.root / 'offroot' / 'service-tree'
    (decoy / 'package').mkdir(parents=True)
    (decoy / 'package' / 'state').write_text('stale\n')
    (decoy / 'marker').write_text('keep\n')
    before = tree_snapshot(decoy)
    r = c.install()
    c.check('target/decoy-install', r.returncode == 0, r.stderr[-400:])
    c.check('target/decoy-untouched', tree_snapshot(decoy) == before)

    # A non-empty root occupied by something else: refused, nothing changed.
    occupied = c.root / 'occupied'
    occupied.mkdir()
    (occupied / 'someone-elses-file').write_text('x\n')
    before = tree_snapshot(occupied)
    conf = c.root / 'occupied.conf'
    conf.write_text(c.conf.read_text().replace('PREFIX=%s' % c.prefix,
                                               'PREFIX=%s' % occupied))
    conf.chmod(0o600)
    r = c.install(conf=conf)
    c.check('target/occupied-refused', r.returncode != 0, r.stderr[-400:])
    c.check('target/occupied-token', 'does not own' in r.stderr, r.stderr[-400:])
    c.check('target/occupied-untouched', tree_snapshot(occupied) == before)

    # A symlink at PREFIX is not a directory this installer may take over.
    alias = c.root / 'alias'
    alias.symlink_to(occupied)
    conf = c.root / 'alias.conf'
    conf.write_text(c.conf.read_text().replace('PREFIX=%s' % c.prefix,
                                               'PREFIX=%s' % alias))
    conf.chmod(0o600)
    r = c.install(conf=conf)
    c.check('target/alias-refused', r.returncode != 0, r.stderr[-400:])
    c.check('target/alias-kept', alias.is_symlink())

    plain = c.root / 'plain'
    plain.write_text('not a directory\n')
    conf = c.root / 'plain.conf'
    conf.write_text(c.conf.read_text().replace('PREFIX=%s' % c.prefix,
                                               'PREFIX=%s' % plain))
    conf.chmod(0o600)
    r = c.install(conf=conf)
    c.check('target/plain-refused', r.returncode != 0, r.stderr[-400:])
    c.check('target/plain-kept', plain.read_text() == 'not a directory\n')





CASES = [
    ('contract-parity', test_contract_parity),
    ('install-apply-uninstall', test_install_apply_uninstall),
    ('dry-run', test_dry_run),
    ('device-measurement', test_device_measurement),
    ('sample-union-plan', test_sample_union_plan),
    ('sample-node-budget', test_sample_node_budget),
    ('sample-shard-selection', test_sample_shard_selection),
    ('measure-sharded', test_measure_sharded),
    ('verify-closure', test_verify_closure),
    ('existing-unit-refused', test_existing_unit_refused),
    ('payload-conflict', test_payload_conflict_zero_change),
    ('state-object-refused', test_state_object_refused),
    ('symlink-target-refused', test_symlink_target_refused),
    ('update-units-foreign', test_update_units_foreign_refused),
    ('update-units-package', test_update_units_package_allowed),
    ('adopt-service', test_adopt_service),
    ('adopt-restore-failure', test_adopt_restore_on_failure),
    ('adopt-base', test_adopt_base),
    ('upgrade-remove-drift', test_upgrade_remove_drift),
    ('upgrade-legacy-baseline', test_upgrade_legacy_baseline),
    ('upgrade-keeps-changed-obsolete', test_upgrade_keeps_changed_obsolete),
    ('upgrade-rollback-obsolete', test_upgrade_rollback_obsolete),
    ('upgrade-rollback-unconfirmed', test_upgrade_rollback_unconfirmed),
    ('reinstall-idempotent', test_reinstall_idempotent),
    ('uninstall-identity', test_uninstall_identity),
    ('uninstall-stop-failure', test_uninstall_stop_failure),
    ('uninstall-adopted', test_uninstall_adopted),
    ('uninstall-adopt-unknown', test_uninstall_adopt_unknown),
    ('lock-concurrency', test_lock_concurrency),
    ('lock-injection', test_lock_injection),
    ('sync-probe-refusal', test_sync_probe_refusal),
    ('upgrade-identity', test_upgrade_identity),
    ('upgrade-rollback', test_upgrade_rollback),
    ('jq-config-path', test_jq_config_path),
    ('install-rollback', test_install_rollback),
    ('install-identity-swap', test_install_identity_swap),
    ('install-replace-binaries', test_install_replace_binaries),
    ('install-bundled-binaries', test_install_bundled_binaries_default),
    ('bundled-upgrade-uninstall', test_bundled_binaries_upgrade_uninstall),
    ('without-binaries-tools', test_without_binaries_requires_tools),
    ('migrate-system-layout', test_migrate_system_layout),
    ('adopt-unknown-state', test_adopt_unknown_state),
    ('adopt-capture-change', test_adopt_capture_change),
    ('uninstall-manifest-malformed', test_uninstall_manifest_malformed),
    ('uninstall-identity-stop', test_uninstall_identity_stop),
    ('uninstall-query-failure', test_uninstall_query_failure),
    ('lock-bootstrap', test_lock_bootstrap),
    ('pending-inside-lock', test_pending_inside_lock),
    ('install-replace-race', test_install_replace_race),
    ('upgrade-replace-race', test_upgrade_replace_race),
    ('build-conventional-outbounds', test_build_conventional_outbounds),
    ('target-path-safety', test_target_path_safety),
]


def main():
    global SUITE
    ap = argparse.ArgumentParser()
    ap.add_argument('--only', default=None)
    args = ap.parse_args()
    if BASE.exists():
        shutil.rmtree(BASE)
    BASE.mkdir(parents=True)
    for name, fn in CASES:
        if args.only and args.only not in name:
            continue
        SUITE = name
        print('== %s ==' % name)
        c = Case(name)
        try:
            fn(c)
        except Exception as exc:  # noqa: BLE001 - a crashed case is a failure
            c.check('exception', False, repr(exc))
        finally:
            c.teardown()
    print('\nTOTAL %d  PASS %d  FAIL %d' % (PASS + FAIL, PASS, FAIL))
    if FAIL:
        print('FAILURES:')
        for f in FAILURES:
            print('  ' + f)
    return 1 if FAIL else 0


if __name__ == '__main__':
    sys.exit(main())
