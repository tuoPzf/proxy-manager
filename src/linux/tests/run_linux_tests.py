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
from pathlib import Path

HERE = Path(__file__).resolve().parent
LINUX = HERE.parent                       # deliver-v11/src/linux
COMMON = LINUX.parent / 'common'
DISTRIBUTOR = LINUX.parent / 'distributor'
LIBV11 = DISTRIBUTOR / 'lib' / 'v11'
BASE = Path('/tmp/opencode/v11-c-linux')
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
if [ -n "$shardval" ]; then
    # Like the real sampler: publish only this shard's residue class, in the
    # original snapshot order, with the global position kept as the row key.
    idx=${shardval%%/*} k=${shardval#*/}
    "${JQ:-jq}" -c --argjson i "$idx" --argjson k "$k" \
        '[to_entries[] | select((.key % $k) == $i)
          | {key:(.key|tostring)} + .value]' \
        "$V11_SAMPLE_FILE" > "$out/measurements.json" || exit 1
else
    cp -- "$V11_SAMPLE_FILE" "$out/measurements.json" || exit 1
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
            'HEALTH_TIMEOUT=10',
            'APPLY_SETTLE_SECONDS=0',
            'SAMPLE_PORT_WINDOW_START=18000',
            'SAMPLE_PORT_WINDOW_END=30000',
        ]) + '\n'
        self.conf.write_text(conf)
        self.conf.chmod(0o600)

    def env(self, extra=None):
        e = dict(os.environ)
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
                default_binaries=False):
        cmd = ['sh', str(self.bundle / 'bin' / 'install.sh'),
               '--config', str(conf or self.conf), '--device', self.device]
        if default_binaries:
            pass                      # no flag: the documented default
        elif with_binaries:
            cmd.append('--with-binaries')
        else:
            cmd.append('--without-binaries')
        cmd += list(extra)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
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

    def upgrade(self, source=None, env_extra=None, dry=False):
        cmd = ['sh', str(self.prefix / 'bin' / 'upgrade.sh'),
               '--source', str(source or self.bundle)]
        if dry:
            cmd.append('--dry-run')
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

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
                                        'address': '192.0.2.1', 'port': 443,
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
    c.check('measure/args-work', '--inbox ' in args and '/work-' in args, args)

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


def test_health_degraded(c):
    """Only a provable fail-closed empty pool may commit applied-degraded."""
    r = c.install()
    c.check('degraded/install', r.returncode == 0, r.stderr[-300:])
    blocked = pool('claude', 'https://claude.example/', codes=(200,),
                   domains=('domain:claude.example',), empty='block')
    src = c.make_source(pools=[blocked], sites={'claude': False})
    c.publish(src)
    r = c.apply()
    c.check('degraded/exit', r.returncode == 0, (r.stdout + r.stderr)[-500:])
    applied = json.loads((c.state / 'applied.json').read_text())
    c.check('degraded/result', applied.get('result') == 'applied-degraded', applied)
    receipts = list((c.state / 'receipts').glob('*.json'))
    c.check('degraded/receipt', len(receipts) == 1 and
            json.loads(receipts[0].read_text()).get('result') == 'applied-degraded')
    evidence = c.state / 'diagnostics' / 'health-last.log'
    body = evidence.read_text() if evidence.exists() else ''
    c.check('degraded/evidence', 'mode=blocked' in body and 'status=empty' in body, body[-400:])


def test_health_populated_failure(c):
    """A populated pool whose own probe fails is a failure, never degraded."""
    po = pool('openai', 'https://openai.example/', codes=(200,),
              domains=('domain:openai.example',), empty='fallback')

    ok = Case('health-populated-ok')
    try:
        ok.check('pool-ok/install', ok.install().returncode == 0)
        src = ok.make_source(pools=[po])
        ok.publish(src)
        r = ok.apply(env_extra={'FAKE_CURL_SITE_MATCH': 'openai.example',
                                'FAKE_CURL_SITE_CODE': '200'})
        ok.check('pool-ok/exit', r.returncode == 0, (r.stdout + r.stderr)[-500:])
        ok.check('pool-ok/result',
                 json.loads((ok.state / 'applied.json').read_text()).get('result') == 'applied')
    finally:
        ok.teardown()

    fail = Case('health-populated-fail')
    try:
        fail.check('pool-fail/install', fail.install().returncode == 0)
        src = fail.make_source(pools=[po])
        fail.publish(src)
        r = fail.apply(env_extra={'FAKE_CURL_SITE_MATCH': 'openai.example',
                                  'FAKE_CURL_SITE_CODE': '500'})
        fail.check('pool-fail/exit', r.returncode != 0, (r.stdout + r.stderr)[-500:])
        fail.check('pool-fail/no-applied', not (fail.state / 'applied.json').exists())
        results = [json.loads(p.read_text()).get('result')
                   for p in (fail.state / 'receipts').glob('*.json')]
        fail.check('pool-fail/receipt', results == ['failed'], results)
        evidence = fail.state / 'diagnostics' / 'health-last.log'
        body = evidence.read_text() if evidence.exists() else ''
        fail.check('pool-fail/evidence',
                   'mode=populated' in body and 'status=unreachable' in body,
                   body[-400:])
    finally:
        fail.teardown()


def test_health_unverified_failure(c):
    """A populated pool without its own evidence is a failure, not degraded."""
    r = c.install()
    c.check('unv/install', r.returncode == 0, r.stderr[-300:])
    # The site URL host is outside the pool's own domains, so the probe path
    # does not carry this pool: unverified, which must not commit.
    po = pool('openai', 'https://other.example/', codes=(200,),
              domains=('domain:openai.example',), empty='fallback')
    src = c.make_source(pools=[po])
    c.publish(src)
    r = c.apply(env_extra={'FAKE_CURL_SITE_MATCH': 'other.example',
                           'FAKE_CURL_SITE_CODE': '200'})
    c.check('unv/exit', r.returncode != 0, (r.stdout + r.stderr)[-500:])
    c.check('unv/no-applied', not (c.state / 'applied.json').exists())


def test_health_filter_none(c):
    """filter:none has no site gate, so its missing probe path is not a fault."""
    r = c.install()
    c.check('filter-none/install', r.returncode == 0, r.stderr[-300:])
    po = pool('gemini', 'https://gemini.example/', codes=(200,),
              domains=('domain:gemini.example',), empty='block')
    po['filter'] = 'none'
    src = c.make_source(pools=[po], sites={'gemini': False})
    c.publish(src)
    r = c.apply(env_extra={'FAKE_CURL_SITE_MATCH': 'gemini.example',
                           'FAKE_CURL_SITE_CODE': '200'})
    c.check('filter-none/exit', r.returncode == 0, (r.stdout + r.stderr)[-500:])
    applied = json.loads((c.state / 'applied.json').read_text())
    c.check('filter-none/applied', applied.get('result') == 'applied', applied)
    # The applied generation carries the site rule but no probe path (that is
    # exactly why the health check must not call it unverified).
    gen_config = c.state / 'generations' / applied['gen'] / 'config.json'
    active = json.loads(gen_config.read_text())
    rules = [rule.get('ruleTag') for rule in active.get('routing', {}).get('rules', [])]
    c.check('filter-none/site-rule', 'pm:site:gemini' in rules, rules)
    c.check('filter-none/no-probe', 'pm:probe:gemini' not in rules, rules)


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
    r = c.upgrade(env_extra={'PM_UPGRADE_FAIL_AT': 'after-replace'})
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
            r = cc.install(env_extra={'PM_INSTALL_FAIL_AT': hook})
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
        r = cc.install(env_extra={'PM_INSTALL_FAIL_AT': 'after-start'})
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
    r = c.install(env_extra={'PM_INSTALL_FAIL_AT': 'before-publish'})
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
    (c.bundle / 'VERSION').write_text('1.1.1\n')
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
                  env_extra={'PM_INSTALL_FAIL_AT': 'adopt-capture-change'})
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
                  env_extra={'PM_INSTALL_FAIL_AT': 'before-replace'})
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
    r = c.upgrade(env_extra={'PM_UPGRADE_FAIL_AT': 'before-replace'})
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



def test_health_min_available(c):
    """4 members require 2 available: one failure passes, three fail."""
    def setup(name):
        case = Case(name)
        r = case.install()
        case.check('minavail/install', r.returncode == 0, r.stderr[-300:])
        src = case.make_source()
        snap = json.loads((src / 'snapshot.json').read_text())
        base = snap['nodes'][0]
        nodes = []
        rows = []
        for i in range(1, 5):
            node = json.loads(json.dumps(base))
            node['tag'] = 'n%d' % i
            node['outbound']['tag'] = 'n%d' % i
            nodes.append(node)
            rows.append({'tag': 'n%d' % i, 'eligible': True, 'rtt': 10.0 + i,
                         'speed': 100.0, 'reliability': 1.0, 'country': 'DE',
                         'sites': {}})
        snap['nodes'] = nodes
        (src / 'snapshot.json').write_text(json.dumps(snap, separators=(',', ':')) + '\n')
        case.measurements.write_text(json.dumps(rows, separators=(',', ':')) + '\n')
        case.publish(src)
        return case

    ok = setup('health-min-ok')
    try:
        cnt = ok.root / 'curl.count'
        r = ok.apply(env_extra={'FAKE_CURL_COUNT_FILE': str(cnt),
                                'FAKE_CURL_FAIL_FIRST': '2',
                                'HEALTH_PROBE_WORKERS': '1'})
        ok.check('minavail/pass-exit', r.returncode == 0, (r.stdout + r.stderr)[-500:])
        ok.check('minavail/pass-count', int(cnt.read_text().strip()) == 4)
    finally:
        ok.teardown()

    bad = setup('health-min-fail')
    try:
        cnt = bad.root / 'curl.count'
        r = bad.apply(env_extra={'FAKE_CURL_COUNT_FILE': str(cnt),
                                 'FAKE_CURL_FAIL_FIRST': '3',
                                 'HEALTH_PROBE_WORKERS': '1'})
        bad.check('minavail/fail-exit', r.returncode != 0, (r.stdout + r.stderr)[-500:])
        bad.check('minavail/fail-no-applied', not (bad.state / 'applied.json').exists())
    finally:
        bad.teardown()


def test_health_relay_chain(c):
    """Per-member probe config carries the relay landing and its hop outbound."""
    case = Case('health-relay')
    try:
        port = free_port()
        cfg = {
            'inbounds': [{'tag': 'pm-health-socks', 'listen': '127.0.0.1', 'port': port,
                          'protocol': 'socks',
                          'settings': {'auth': 'noauth', 'udp': False}}],
            'outbounds': [
                {'tag': 'pm-auto-0', 'protocol': 'shadowsocks',
                 'settings': {'servers': [{'address': '192.0.2.3', 'port': 443,
                                           'method': 'aes-128-gcm', 'password': 'x'}]},
                 'streamSettings': {'network': 'tcp',
                                    'sockopt': {'dialerProxy': 'pm--hop-auto-0'}}},
                {'tag': 'pm--hop-auto-0', 'protocol': 'trojan',
                 'settings': {'servers': [{'address': '192.0.2.2', 'port': 443,
                                           'password': 'x'}]},
                 'streamSettings': {'network': 'tcp'}},
            ],
            'routing': {
                'rules': [{'type': 'field', 'inboundTag': ['pm-health-socks'],
                           'balancerTag': 'auto', 'ruleTag': 'pm:health'}],
                'balancers': [{'tag': 'auto', 'selector': ['pm-auto-0'],
                               'fallbackTag': 'pm-auto-0',
                               'strategy': {'type': 'leastPing'}}],
            },
        }
        rules = {
            'schema_version': 1,
            'probe': {'latency_url': 'https://x/', 'download_url': 'https://x/',
                      'download_bytes': 1, 'download_rounds': 1,
                      'country_url': 'https://x/', 'protected_rounds': 1},
            'pools': [], 'default_pool': {'name': 'auto', 'take': 4},
        }
        cfg_path = case.root / 'relay-config.json'
        rules_path = case.root / 'rules.json'
        cfg_path.write_text(json.dumps(cfg, separators=(',', ':')) + '\n')
        rules_path.write_text(json.dumps(rules, separators=(',', ':')) + '\n')
        log = case.root / 'xray-configs.log'
        env = dict(os.environ)
        env.update({'JQ': REAL_JQ, 'CURL': str(case.curl), 'XRAY': str(case.xray),
                    'SS': str(case.ss), 'TMPDIR': str(case.tmp),
                    'XRAY_LOCATION_ASSET': str(case.root),
                    'SAMPLE_PORT_WINDOW_START': '18000',
                    'SAMPLE_PORT_WINDOW_END': '30000',
                    'HEALTH_TIMEOUT': '10', 'HEALTH_PROBE_WORKERS': '1',
                    'FAKE_XRAY_CONFIG_LOG': str(log)})
        r = subprocess.run(['sh', str(case.bundle / 'core' / 'check-pools.sh'),
                            str(cfg_path), str(rules_path),
                            'socks5h://127.0.0.1:%d' % port],
                           capture_output=True, text=True, env=env, timeout=60)
        case.check('relay/exit', r.returncode == 0, (r.stdout + r.stderr)[-400:])
        lines = log.read_text().splitlines() if log.exists() else []
        probe = json.loads(lines[-1]) if lines else {}
        tags = [o.get('tag') for o in probe.get('outbounds', [])]
        case.check('relay/landing-in-probe', 'pm-auto-0' in tags, str(tags))
        case.check('relay/hop-in-probe', 'pm--hop-auto-0' in tags, str(tags))
        case.check('relay/route-landing',
                   any(x.get('outboundTag') == 'pm-auto-0'
                       for x in probe.get('routing', {}).get('rules', [])), str(probe))
    finally:
        case.teardown()

CASES = [
    ('contract-parity', test_contract_parity),
    ('install-apply-uninstall', test_install_apply_uninstall),
    ('dry-run', test_dry_run),
    ('device-measurement', test_device_measurement),
    ('sample-shard-selection', test_sample_shard_selection),
    ('measure-sharded', test_measure_sharded),
    ('health-degraded', test_health_degraded),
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
    ('health-populated-failure', test_health_populated_failure),
    ('health-unverified-failure', test_health_unverified_failure),
    ('health-filter-none', test_health_filter_none),
    ('health-min-available', test_health_min_available),
    ('health-relay-chain', test_health_relay_chain),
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
