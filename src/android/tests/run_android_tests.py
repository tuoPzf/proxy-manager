#!/usr/bin/env python3
"""Stage-B test driver for the Android v1.1 package.

Every case runs in its own sandbox under /tmp/opencode/v11-c-android-suite/
(set V11_TEST_BASE to move it). No phone, real Xray or /data/adb path is
touched: the package root is a fake PHONE_ROOT, `xray` is a small compiled C
program that binds the generation's health port, curl is a shell stub,
/system/bin is a directory of symlinks and platform/android/firewall.sh is a
recording test double (no iptables/ip/sysctl is ever executed).

Run:  python3 -B src/android/tests/run_android_tests.py [--only SUBSTRING]
"""
import argparse
import fcntl
import hashlib
import json
import os
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ANDROID = HERE.parent                       # deliver-v11/src/android
COMMON = ANDROID.parent / 'common'
LINUX = ANDROID.parent / 'linux'
DISTRIBUTOR = ANDROID.parent / 'distributor'
LIBV11 = DISTRIBUTOR / 'lib' / 'v11'
BASE = Path(os.environ.get('V11_TEST_BASE', '/tmp/opencode/v11-c-android-suite'))
REAL_JQ = shutil.which('jq') or '/usr/bin/jq'
REAL_BUSYBOX = shutil.which('busybox') or '/usr/bin/busybox'

sys.path.insert(0, str(LIBV11))
import publish  # noqa: E402

PASS = 0
FAIL = 0
FAILURES = []
SUITE = ''
FAKE_XRAY_C = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
static void onterm(int s) { (void)s; _exit(0); }
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "version") == 0) { puts("fake xray 0.0"); return 0; }
    const char *cfg = NULL; int test = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-config") == 0 && i + 1 < argc) cfg = argv[++i];
        if (strcmp(argv[i], "-test") == 0) test = 1;
    }
    if (!cfg) return 2;
    FILE *f = fopen(cfg, "rb");
    if (!f) return 3;
    fclose(f);
    if (test) return 0;
    const char *p = getenv("FAKE_XRAY_PORT");
    int port = p ? atoi(p) : 0;
    if (port <= 0) return 4;
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return 5;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (bind(s, (struct sockaddr *)&a, sizeof a) < 0) return 6;
    if (listen(s, 16) < 0) return 7;
    signal(SIGTERM, onterm);
    signal(SIGINT, onterm);
    for (;;) pause();
}
'''
FAKE_CURL = '''#!/bin/sh
[ -n "${V11_TEST_CURL_LOG:-}" ] && printf '%s\\n' "probe $*" >> "$V11_TEST_CURL_LOG" 2>/dev/null
printf '%s' "${FAKE_CURL_CODE:-204}"
exit 0
'''
# The transaction ranks the snapshot on the device (platform_measure ->
# core/sample.sh -> score.jq). Tests never probe the network: the packaged
# sampler is replaced by this double, which records its argv and publishes a
# fixture measurement array. V11_SAMPLE_FILE selects the fixture,
# V11_SAMPLE_FAIL=1 makes the measurement fail.
FAKE_SAMPLE = '''#!/bin/sh
[ -n "${V11_SAMPLE_LOG:-}" ] && printf '%s\\n' "$*" >> "$V11_SAMPLE_LOG"
if [ "${V11_SAMPLE_FAIL:-0}" = 1 ]; then
    printf '%s\\n' 'sample: fake failure' >&2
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
[ -n "${V11_SAMPLE_ENV_LOG:-}" ] && printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \\
    "$shardval" "$SAMPLE_PORT_WINDOW_START" "$SAMPLE_PORT_WINDOW_END" \\
    "$PM_SAMPLE_BUDGET" "$state" "$work" >> "$V11_SAMPLE_ENV_LOG"
mkdir -p -- "$out" || exit 1
[ -n "$shardval" ] || shardval=0/1
idx=${shardval%%/*} k=${shardval#*/}
if [ -f "$inbox/plan.json" ]; then
    # Joint comparison plan: map each union path back to the published node
    # tag the fixture measures, and fall back to an ineligible row for a path
    # that only the old generation carried.
    "${JQ:-jq}" -nc --slurpfile fx "$V11_SAMPLE_FILE" \\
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
    "${JQ:-jq}" -c --slurpfile fx "$V11_SAMPLE_FILE" \\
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
# Recording double for platform/android/firewall.sh. It keeps a one-line state
# file so `status` can report drift and `ensure` can repair it, and appends one
# line per call to a log the cases assert on. FAKE_FW_ENSURE_RC=1 makes ensure
# fail, which is how the restart gate and the attention path are driven.
FAKE_FIREWALL = '''#!/bin/sh
# tests: recording test double for platform/android/firewall.sh
log=%(log)s
state=%(state)s
printf '%%s\\n' "$*" >> "$log" 2>/dev/null || :
[ -f "$state" ] || printf 'FW ok\\n' > "$state" 2>/dev/null || :
case ${1:-} in
    status)
        out=$(cat "$state" 2>/dev/null) || out=
        printf '%%s\\n' "$out"
        case $out in 'FW ok'*) exit 0 ;; esac
        exit 1 ;;
    ensure)
        rc=${FAKE_FW_ENSURE_RC:-0}
        [ "$rc" = 0 ] || exit "$rc"
        printf 'FW ok\\n' > "$state" 2>/dev/null || :
        exit 0 ;;
    *) exit 0 ;;
esac
'''
# Kernel-tool fixtures for platform/android/firewall-baseline.sh. Nothing here
# calls a real iptables/ip/sysctl: each double prints a fixed rule set and can
# be changed through <root>/fw.variant, which is how a baseline drift is
# driven without touching the host.
FAKE_IPTABLES = r"""#!/bin/sh
dir='%(dir)s'
who='%(who)s'
# Optional invocation log (V11_TEST_TOOL_LOG): the cases count the physical reads
# of one probe, which is how "one capture per tick" is asserted.
[ -n "${V11_TEST_TOOL_LOG:-}" ] && printf '%%s %%s\n' "$who" "$*" >> "$V11_TEST_TOOL_LOG" 2>/dev/null
table= filter= prev=
for a in "$@"; do
    if [ "$prev" = -t ]; then table=$a; fi
    if [ "$prev" = -S ]; then filter=$a; fi
    prev=$a
done
[ -n "$table" ] || table=filter
variant=
[ -f "$dir/fw.variant" ] && variant=$(cat "$dir/fw.variant" 2>/dev/null)
# The kernels this double can present:
#   broken   the tool itself fails (never a fact about the rules)
#   nonat    PH_BG_NAT is not there (the one failure that *is* a fact)
#   extra    an extra rule after our OUTPUT jump
#   pre      an extra rule before our OUTPUT jump (order matters)
#   managed  an extra rule inside a chain this package builds
#   chain    OUTPUT jumps to a PH_BG_* chain this package does not build
#   nested   OUTPUT also jumps to PH_BG_X1, which jumps to PH_BG_X2, which
#            jumps back to PH_BG_X1 (a cycle the walk has to survive)
#   nested-drift  the same nested set, with one rule inside PH_BG_X2 changed
#   nested-broken the same nested set, with the table read failing
#   badjump  PH_BG_OUT also carries the verbatim line in <dir>/badjump.line, so
#            a malformed jump rule is driven from the case, not from here
#   cold     every PH_BG_* chain is gone (the kernel after a reboot)
#   entrydupe  OUTPUT jumps to PH_BG_OUT twice (only one entry is allowed)
#   ownout / own6out / own6pre / ownpre / ownnat
#            one extra rule inside an owned chain, v4 or v6 only
#   ownshort one rule removed from PH_BG_OUT
#   ownreorder  the two PH_BG_OUT rules swapped (order is owned)
#
# A dump has no chain argument (`-S` with no name): it prints every chain of
# the table, exactly the bytes a per-chain `-S <chain>` would print for that
# chain, so the capture can slice it without changing the probe objects.
case $variant in
    broken|nested-broken)
        printf '%%s\n' 'iptables: permission denied (are you root?)' >&2
        exit 1 ;;
esac

emit_chain() {
case $1 in
    OUTPUT)
        printf '%%s\n' '-P OUTPUT ACCEPT'
        [ "$variant" = pre ] && printf '%%s\n' '-A OUTPUT -p tcp --dport 6666 -j ACCEPT'
        if [ "$table" = nat ]; then
            printf '%%s\n' '-A OUTPUT -j PH_BG_NAT'
            return 0
        fi
        if [ "$variant" = chain ]; then
            printf '%%s\n' '-A OUTPUT -j PH_BG_EXTRA'
        else
            printf '%%s\n' '-A OUTPUT -j PH_BG_OUT'
        fi
        case $variant in
            nested*) printf '%%s\n' '-A OUTPUT -j PH_BG_X1' ;;
            entrydupe) printf '%%s\n' '-A OUTPUT -j PH_BG_OUT' ;;
        esac
        [ "$variant" = extra ] && printf '%%s\n' '%(family)s'
        return 0 ;;
    PH_BG_X1)
        printf '%%s\n' '-N PH_BG_X1'
        printf '%%s\n' '-A PH_BG_X1 -p tcp -j PH_BG_X2'
        printf '%%s\n' '-A PH_BG_X1 -p udp -j RETURN'
        return 0 ;;
    PH_BG_X2)
        printf '%%s\n' '-N PH_BG_X2'
        printf '%%s\n' '-A PH_BG_X2 -j PH_BG_X1'
        if [ "$variant" = nested-drift ]; then
            printf '%%s\n' '-A PH_BG_X2 -p udp -j TPROXY --on-port 49084'
        else
            printf '%%s\n' '-A PH_BG_X2 -p udp -j TPROXY --on-port 49083'
        fi
        return 0 ;;
    PREROUTING)
        printf '%%s\n' '-P PREROUTING ACCEPT'
        [ "$variant" = pre ] && printf '%%s\n' '-A PREROUTING -p tcp --dport 6666 -j ACCEPT'
        printf '%%s\n' '-A PREROUTING -i lo -m mark --mark 0x40000000/0x40000000 -j PH_BG_PRE'
        return 0 ;;
    PH_BG_OUT)
        case $variant in
            cold)
                printf '%%s\n' 'iptables: No chain/target/match by that name.' >&2
                return 1 ;;
        esac
        printf '%%s\n' '-N PH_BG_OUT'
        if [ "$variant" = ownshort ]; then
            printf '%%s\n' '-A PH_BG_OUT -m owner --uid-owner 0-9999 -j RETURN'
            return 0
        fi
        if [ "$variant" = ownreorder ]; then
            printf '%%s\n' '-A PH_BG_OUT -p tcp -j MARK --set-xmark 0x60000000/0x60000000'
            printf '%%s\n' '-A PH_BG_OUT -m owner --uid-owner 0-9999 -j RETURN'
            return 0
        fi
        printf '%%s\n' '-A PH_BG_OUT -m owner --uid-owner 0-9999 -j RETURN'
        [ "$variant" = managed ] && printf '%%s\n' '-A PH_BG_OUT -d 10.0.0.0/8 -j RETURN'
        if [ "$variant" = ownout ]; then
            printf '%%s\n' '-A PH_BG_OUT -p udp --dport 53 -j RETURN'
        fi
        if [ "$variant" = own6out ] && [ "$who" = ip6tables ]; then
            printf '%%s\n' '-A PH_BG_OUT -p udp --dport 53 -j RETURN'
        fi
        if [ "$variant" = badjump ] && [ -f "$dir/badjump.line" ]; then
            cat "$dir/badjump.line"
        fi
        printf '%%s\n' '-A PH_BG_OUT -p tcp -j MARK --set-xmark 0x60000000/0x60000000'
        return 0 ;;
    PH_BG_EXTRA)
        printf '%%s\n' '-N PH_BG_EXTRA'
        printf '%%s\n' '-A PH_BG_EXTRA -p udp -j TPROXY --on-port 49083'
        return 0 ;;
    PH_BG_PRE)
        case $variant in
            cold)
                printf '%%s\n' 'iptables: No chain/target/match by that name.' >&2
                return 1 ;;
        esac
        printf '%%s\n' '-N PH_BG_PRE'
        printf '%%s\n' '-A PH_BG_PRE -p tcp -j TPROXY --on-port 49083 --tproxy-mark 0x40000000/0x40000000'
        if [ "$variant" = ownpre ]; then
            printf '%%s\n' '-A PH_BG_PRE -p udp -j TPROXY --on-port 49084'
        fi
        if [ "$variant" = own6pre ] && [ "$who" = ip6tables ]; then
            printf '%%s\n' '-A PH_BG_PRE -p udp -j TPROXY --on-port 49084'
        fi
        return 0 ;;
    PH_BG_NAT)
        case $variant in
            cold|nonat)
                printf '%%s\n' 'iptables: No chain/target/match by that name.' >&2
                return 1 ;;
        esac
        printf '%%s\n' '-N PH_BG_NAT'
        printf '%%s\n' '-A PH_BG_NAT -d 127.0.0.1/32 -p tcp --dport 10808 -j REDIRECT --to-ports 49080'
        if [ "$variant" = ownnat ]; then
            printf '%%s\n' '-A PH_BG_NAT -d 127.0.0.1/32 -p tcp --dport 10809 -j REDIRECT --to-ports 49081'
        fi
        return 0 ;;
esac
printf '%%s\n' 'iptables: No chain/target/match by that name.' >&2
return 1
}

if [ -n "$filter" ]; then
    emit_chain "$filter"
    exit $?
fi
# Full-table dump. Per-chain output is unchanged: the same emit_chain body.
case $table in
    mangle)
        for c in PREROUTING INPUT FORWARD OUTPUT POSTROUTING; do
            emit_chain "$c" 2>/dev/null || :
        done
        for c in PH_BG_OUT PH_BG_PRE PH_BG_X1 PH_BG_X2 PH_BG_EXTRA; do
            emit_chain "$c" 2>/dev/null || :
        done ;;
    nat)
        for c in PREROUTING INPUT OUTPUT POSTROUTING; do
            emit_chain "$c" 2>/dev/null || :
        done
        emit_chain PH_BG_NAT 2>/dev/null || : ;;
    *)
        printf '%%s\n' 'iptables: can not initialize table' >&2
        exit 1 ;;
esac
exit 0
"""

FAKE_IP = r"""#!/bin/sh
dir='%(dir)s'
[ -n "${V11_TEST_TOOL_LOG:-}" ] && printf 'ip %%s\n' "$*" >> "$V11_TEST_TOOL_LOG" 2>/dev/null
fam=4
for a in "$@"; do
    case $a in -4) fam=4 ;; -6) fam=6 ;; esac
done
variant=
[ -f "$dir/ip.variant" ] && variant=$(cat "$dir/ip.variant" 2>/dev/null)
case " $* " in
    *' rule show '*)
        # ip.variant drives what the device's rule set looks like. `extra` and
        # `netd` add rules someone else owns, at a priority *above* the plane's
        # (AOSP netd commonly uses 10000+): rules below our priority are part of
        # the owned comparison. `norule`/`lookup`/`dupe` change our own 9000
        # rule; `v6off` makes the v6 family disappear entirely.
        # `prebase`/`premod`/`predel`/`preinsert` exercise the segment below
        # 9000 (capture under prebase, then change it); `postchange` adds a rule
        # above 9000 only. `markmask`/`selector` keep one rule at 9000 whose
        # text is not exactly `from all fwmark <mark> lookup <table>`;
        # `markother` changes the fwmark base.
        case $variant in
            extra) printf '10000:\tfrom all lookup main\n' ;;
            netd)
                printf '10000:\tfrom all fwmark 0x40000/0x40000 lookup 2023\n'
                printf '32766:\tfrom all lookup main\n' ;;
            norule) printf '0:\tfrom all lookup local\n'; exit 0 ;;
            lookup) printf '9000:\tfrom all fwmark 0x40000000 lookup 2023\n'; exit 0 ;;
            dupe)
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                exit 0 ;;
            prebase)
                printf '0:\tfrom all lookup local\n'
                printf '5000:\tfrom all lookup main\n'
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                exit 0 ;;
            premod)
                printf '0:\tfrom all lookup local\n'
                printf '5000:\tfrom all lookup default\n'
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                exit 0 ;;
            predel)
                printf '0:\tfrom all lookup local\n'
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                exit 0 ;;
            preinsert)
                printf '5000:\tfrom all lookup main\n'
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                exit 0 ;;
            postchange)
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
                printf '10000:\tfrom all lookup main\n'
                exit 0 ;;
            markmask)
                printf '9000:\tfrom all fwmark 0x40000000/0xffffffff lookup 2022\n'
                exit 0 ;;
            markother)
                printf '9000:\tfrom all fwmark 0x20000000/0x20000000 lookup 2022\n'
                exit 0 ;;
            selector)
                printf '9000:\tfrom all fwmark 0x40000000/0x40000000 iif lo lookup 2022\n'
                exit 0 ;;
            v6off) if [ "$fam" = 6 ]; then exit 0; fi ;;
        esac
        printf '9000:\tfrom all fwmark 0x40000000/0x40000000 lookup 2022\n'
        exit 0 ;;
    *' route show '*)
        # route-extra / route-throw change the *plane's* table: they are owned
        # resources, not somebody else's route.
        case $variant in
            route-extra)
                printf 'local default dev lo scope host\n'
                printf '10.0.0.0/8 dev rmnet0 scope link\n' ;;
            route-throw)
                printf 'local default dev lo scope host\n'
                printf 'throw 10.0.0.0/8\n' ;;
            route-throwonly)
                printf 'throw 10.0.0.0/8\n' ;;
            v6off) if [ "$fam" = 6 ]; then exit 0; fi
                printf 'local default dev lo scope host\n' ;;
            *) printf 'local default dev lo scope host\n' ;;
        esac
        exit 0 ;;
esac
exit 1
"""

FAKE_SYSCTL = r"""#!/bin/sh
dir='%(dir)s'
[ -n "${V11_TEST_TOOL_LOG:-}" ] && printf 'sysctl %%s\n' "$*" >> "$V11_TEST_TOOL_LOG" 2>/dev/null
key=
for a in "$@"; do key=$a; done
v=1
# sysctl.variant=0 makes both plane sysctls read back as 0: they are written
# and restored by this package, so the guard may put them back.
[ -f "$dir/sysctl.variant" ] && v=$(cat "$dir/sysctl.variant" 2>/dev/null)
case $key in
    net.ipv4.conf.lo.route_localnet) printf '%%s\n' "$v"; exit 0 ;;
    net.ipv4.conf.lo.accept_local) printf '%%s\n' "$v"; exit 0 ;;
esac
printf '0\n'
exit 0
"""

# Built from fragments so this test file itself never contains a literal old
# architecture reference: `grep -r` over the package must stay empty.
OLD_TOKENS = tuple(''.join(parts) for parts in (
    ('migration', '.json'), ('PLATFORM_', 'MIGRATION'), ('PLATFORM_', 'ROLLBACK'),
    ('transaction', '-dir'), ('pool/state/', 'handoff'), ('proxy', '-paused'),
    ('refresh', '-paused'), ('refresh', '-disabled'), ('seed', '-base'),
    ('lock', 'util'), ('apply.lock', '.d'), ('guard.lock', '.d'),
    ('platform/android/', 'legacy'),
))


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


def port_open(port):
    s = socket.socket()
    s.settimeout(0.5)
    try:
        return s.connect_ex(('127.0.0.1', port)) == 0
    finally:
        s.close()


def compile_fake_xray():
    tools = BASE / 'tools'
    if not tools.exists():
        tools.mkdir(parents=True)
    src = tools / 'fake_xray.c'
    out = tools / 'fake_xray'
    if not out.exists():
        src.write_text(FAKE_XRAY_C)
        r = subprocess.run(['cc', '-O2', '-o', str(out), str(src)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError('cannot compile fake xray: ' + r.stderr)
    return out


def regen_manifest(tree):
    lines = []
    for path in sorted(Path(tree).rglob('*')):
        if path.is_dir():
            continue
        rel = path.relative_to(tree).as_posix()
        if rel == 'MANIFEST.sha256':
            continue
        lines.append('%s %s %s' % (
            hashlib.sha256(path.read_bytes()).hexdigest(),
            format(stat.S_IMODE(path.stat().st_mode), 'o'), rel))
    (Path(tree) / 'MANIFEST.sha256').write_text('\n'.join(lines) + '\n')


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


def with_script_fault(tree, rel, patches, action):
    """Apply a test-only fault to a copied bundle script, then restore it.

    The production entry points carry no environment-controlled fault hooks;
    tests patch their private bundle copy and keep its manifest in sync.
    """
    path = Path(tree) / rel
    original = path.read_bytes()
    text = path.read_text()
    for old, new in patches:
        if old not in text:
            raise AssertionError('fault anchor missing in %s: %r' % (rel, old))
        text = text.replace(old, new, 1)
    path.write_text(text)
    regen_manifest(tree)
    try:
        return action()
    finally:
        path.write_bytes(original)
        regen_manifest(tree)


def tree_snapshot(root):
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


def lock_hold(case):
    fd = os.open(str(case.state / 'apply.lock'), os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return fd


def release(fd):
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)


class Case:
    def __init__(self, name):
        self.name = name
        self.root = BASE / name
        if self.root.exists():
            shutil.rmtree(self.root)
        self.root.mkdir(parents=True)
        self.bundle = self.root / 'bundle'
        self.prefix = self.root / 'prefix'
        self.state = self.prefix / 'state'
        self.inbox = self.prefix / 'inbox'
        self.log = self.prefix / 'logs'
        self.bin = self.root / 'bin'
        self.sys = self.root / 'sys'
        self.sd = self.root / 'service.d'
        self.tmp = self.root / 'tmp'
        for d in (self.bin, self.sys, self.sd, self.tmp):
            d.mkdir(parents=True)
        self.xray = BASE / 'tools' / 'fake_xray'
        self.health_port = free_port()
        self.device = 'dev1'
        self.engine = '1.1.0-dev.B'
        self.measurements = self.root / 'sample-measurements.json'
        self._build_bundle()
        self._fake_tools()
        self.conf = self.root / 'android.conf'
        self._write_conf()

    def _build_bundle(self, with_vendor=False):
        if self.bundle.exists():
            shutil.rmtree(self.bundle)
        shutil.copytree(ANDROID, self.bundle,
                        ignore=shutil.ignore_patterns('__pycache__', '*.pyc', 'tests'))
        # The real firewall.sh would need iptables/ip/sysctl on the host; the
        # installed package gets a recording double with the same interface.
        fw = self.bundle / 'platform' / 'android' / 'firewall.sh'
        fw.write_text(FAKE_FIREWALL % {'log': self.root / 'fw.log',
                                       'state': self.root / 'fw.state'})
        fw.chmod(0o755)
        # No test may probe the network: the packaged sampler is a recording
        # double, installed through the same manifest as the real one.
        sample = self.bundle / 'core' / 'sample.sh'
        sample.write_text(FAKE_SAMPLE)
        sample.chmod(0o755)
        (self.bundle / 'VERSION').write_text(self.engine + '\n')
        if with_vendor:
            v = self.bundle / 'vendor' / 'android' / 'arm64'
            v.mkdir(parents=True)
            shutil.copyfile(self.xray, v / 'xray')
            shutil.copyfile(REAL_JQ, v / 'jq')
            (v / 'geoip.dat').write_text('geoip\n')
            (v / 'geosite.dat').write_text('geosite\n')
        regen_manifest(self.bundle)

    def _fake_tools(self):
        (self.sys / 'sh').symlink_to('/bin/sh')
        (self.sys / 'curl').write_text(FAKE_CURL)
        (self.sys / 'curl').chmod(0o755)
        # Kernel-tool fixtures: install records a firewall baseline and the
        # hooks compare against it, so the tools must exist but must never be
        # real ones.
        for name, body in (
                ('iptables', FAKE_IPTABLES % {'dir': self.root, 'who': 'iptables',
                                              'family': '-A OUTPUT -p udp --dport 6666 -j ACCEPT'}),
                ('ip6tables', FAKE_IPTABLES % {'dir': self.root, 'who': 'ip6tables',
                                               'family': '-A OUTPUT -p udp --dport 6667 -j ACCEPT'}),
                ('ip', FAKE_IP % {'dir': self.root}),
                ('sysctl', FAKE_SYSCTL % {'dir': self.root})):
            path = self.sys / name
            path.write_text(body)
            path.chmod(0o755)
        # A real (non-symlink) executable at the configured paths, so the
        # package's own publish_file/pre_binary_ok can record its identity.
        shutil.copyfile(self.xray, self.bin / 'xray')
        (self.bin / 'xray').chmod(0o755)
        shutil.copyfile(REAL_JQ, self.bin / 'jq')
        (self.bin / 'jq').chmod(0o755)

    def _write_conf(self):
        conf = '\n'.join([
            'PHONE_ROOT=%s' % self.root,
            'PREFIX=%s' % self.prefix,
            'STATE_DIR=%s' % self.state,
            'INBOX_DIR=%s' % self.inbox,
            'LOG_DIR=%s' % self.log,
            'XRAY_BIN=%s' % (self.bin / 'xray'),
            'JQ_BIN=%s' % (self.bin / 'jq'),
            'BUSYBOX_BIN=%s' % REAL_BUSYBOX,
            'SYSTEM_BIN=%s' % self.sys,
            'SERVICE_D_DIR=%s' % self.sd,
            'HOOK_NAME=proxy-package',
            'SSHD_BIN=/bin/false',
            'SSHD_CONFIG=%s' % (self.root / 'sshd_config'),
            'SSHD_LIB=%s' % self.root,
            'SSHD_PORT=',
            'SOCKS_PORT=49080',
            'HTTP_PORT=49081',
            'HEALTH_PORT=%s' % self.health_port,
            'TPROXY_PORT=49083',
            'FW_MARK=0x40000000/0x40000000',
            'FW_TABLE=2022',
            'FW_PRIORITY=9000',
            'FW_CLEAR_MARK=0x0/0x60000000',
            'FW_SET_MARK=0x60000000/0x60000000',
            'FW_CONNMASK=0x60000000',
            'FW_ALIAS_SOCKS_PORT=10808',
            'FW_ALIAS_HTTP_PORT=10809',
            'FW_ALIAS_HEALTH_PORT=10810',
            'EXEMPT_UIDS=0-9999 10335',
            'EXEMPT_DESTS=0.0.0.0/8 127.0.0.0/8',
            'FW_BASELINE_REQUIRED=yes',
            'GUARD_TICK=300',
            # The suite keeps the diagnostic on every tick so the existing
            # cases describe the same ticks; the sampling case overrides it.
            'GUARD_MANAGED_EVERY=1',
            'SSHD_RETRY_SECONDS=60',
            'ATTEMPTED_ORPHAN_SECONDS=900',
            'SAMPLE_PORT_WINDOW_START=18000',
            'SAMPLE_PORT_WINDOW_END=30000',
        ]) + '\n'
        self.conf.write_text(conf)
        self.conf.chmod(0o600)

    def env(self, extra=None):
        e = clean_env()
        e.update({
            'TMPDIR': str(self.tmp),
            'FAKE_XRAY_PORT': str(self.health_port),
            'FAKE_CURL_CODE': '204',
            'V11_SAMPLE_FILE': str(self.measurements),
        })
        e.pop('PM_FAIL_AT', None)
        if extra:
            e.update({k: str(v) for k, v in extra.items()})
        return e

    def install(self, extra=(), env_extra=None, conf=None, shell='sh'):
        cmd = [shell, str(self.bundle / 'bin' / 'install.sh'),
               '--config', str(conf or self.conf), '--device', self.device,
               '--without-binaries'] + list(extra)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def install_bundled(self, extra=(), env_extra=None):
        cmd = ['sh', str(self.bundle / 'bin' / 'install.sh'),
               '--config', str(self.conf), '--device', self.device,
               '--with-binaries'] + list(extra)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def apply(self, args=('--published',), env_extra=None, shell='sh'):
        cmd = [shell, str(self.prefix / 'bin' / 'apply.sh')] + list(args)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def guard(self, tick='300', env_extra=None):
        cmd = ['sh', str(self.prefix / 'platform' / 'android' / 'guard.sh'),
               '--tick', tick, '--once']
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def fw_log(self):
        p = self.root / 'fw.log'
        return p.read_text().splitlines() if p.exists() else []

    def pkg_fw_log(self):
        """The package's own firewall.log (v11-hooks/_v11_fw_log)."""
        p = self.log / 'firewall.log'
        return p.read_text().splitlines() if p.exists() else []

    def fw_calls(self, name):
        return [line for line in self.fw_log() if line.split(' ')[0] == name]

    def rule_writes(self):
        """Calls that would have changed kernel rules. The package itself only
        ever runs `status` and `ensure`; `apply`/`remove` are operator
        subcommands, so any of them here means something rebuilt the plane."""
        return [line for line in self.fw_log()
                if line.split(' ')[0] in ('apply', 'remove')]

    def fw_state(self):
        p = self.root / 'fw.state'
        return p.read_text().strip() if p.exists() else ''

    def set_fw_state(self, value):
        (self.root / 'fw.state').write_text(value + '\n')

    def status(self, env_extra=None):
        cmd = ['sh', str(self.prefix / 'bin' / 'status.sh')]
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.env(env_extra), text=True, timeout=120)

    def hook_call(self, snippet, gen=None, env_extra=None):
        """Run a hook function in its own shell, as a lock-free caller would."""
        applied = json.loads((self.state / 'applied.json').read_text())
        gen = gen or applied['gen']
        e = self.v11_env(env_extra)
        e.update({
            'H': str(self.prefix / 'platform' / 'android' / 'v11-hooks.sh'),
            'G': str(self.state / 'generations' / gen),
        })
        return subprocess.run(['sh', '-c', '. "$H"; ' + snippet],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=e, text=True, timeout=120)

    def v11_env(self, extra=None):
        """Environment a direct engine/hook run needs (what apply.sh exports)."""
        e = self.env(extra)
        for key, value in {
            'V11_PKG_ROOT': str(self.prefix),
            'V11_STATE_DIR': str(self.state),
            'V11_XRAY_BIN': str(self.bin / 'xray'),
            'V11_BUSYBOX_BIN': REAL_BUSYBOX,
            'V11_SYSTEM_BIN': str(self.sys),
            'V11_CURL_BIN': str(self.sys / 'curl'),
            'V11_JQ_BIN': str(self.bin / 'jq'),
            'V11_SERVICE_STAT': str(self.state / 'xray.stat'),
            'V11_LOG_DIR': str(self.log),
            'JQ_BIN': str(self.bin / 'jq'),
            'FW_BASELINE_REQUIRED': 'yes',
        }.items():
            # Callers may override any default (a case that opts out of the
            # baseline gate, or forces a lock implementation).
            e.setdefault(key, value)
        return e

    def repair(self, env_extra=None):
        """Run the engine's --guard-repair path directly (no guard loop)."""
        cmd = ['sh', str(self.prefix / 'core' / 'apply-v11.sh'),
               '--state', str(self.state), '--guard-repair',
               '--hooks', str(self.prefix / 'platform' / 'android' / 'v11-hooks.sh')]
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.v11_env(env_extra), text=True, timeout=120)

    def baseline(self, *args, env_extra=None):
        """Run the real firewall-baseline.sh against this case's fake tools."""
        cmd = ['sh', str(self.prefix / 'platform' / 'android' / 'firewall-baseline.sh'),
               '--config', str(self.prefix / 'config' / 'android.conf')] + list(args)
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.v11_env(env_extra), text=True, timeout=120)

    def fw_variant(self, value=None):
        p = self.root / 'fw.variant'
        if value is None:
            if p.exists():
                p.unlink()
            return ''
        p.write_text(value + '\n')
        return value

    def plane_marker(self):
        """Record what platform/android/firewall.sh records after a build:
        the post-build capture plus the schema=2 marker with its digests. The
        managed-chain digest comes from the tool itself, so the marker is built
        exactly the way the package builds it."""
        ref = self.state / 'firewall-plane-baseline.json'
        r = self.baseline('capture', str(ref))
        if r.returncode != 0:
            raise RuntimeError('cannot capture the plane reference: ' + r.stderr)
        dig = self.baseline('--managed-digest', str(ref))
        if dig.returncode != 0 or not dig.stdout.strip():
            raise RuntimeError('cannot digest the managed chains: ' + dig.stderr)
        base = self.state / 'firewall-baseline.json'
        base_sha = hashlib.sha256(base.read_bytes()).hexdigest() if base.exists() else ''
        lines = [
            'schema=2', 'plane=PH_BG_OUT', 'built=now',
            'baseline_sha256=%s' % base_sha,
            'plane_sha256=%s' % hashlib.sha256(ref.read_bytes()).hexdigest(),
            'chains_sha256=%s' % dig.stdout.strip(),
        ]
        (self.state / 'firewall-plane').write_text('\n'.join(lines) + '\n')
        return ref

    def plane_fields(self):
        p = self.state / 'firewall-plane'
        fields = {}
        for line in p.read_text().splitlines():
            if '=' in line:
                key, value = line.split('=', 1)
                fields[key] = value
        return fields

    def write_plane_fields(self, fields):
        order = ('schema', 'plane', 'built', 'baseline_sha256',
                 'plane_sha256', 'chains_sha256')
        (self.state / 'firewall-plane').write_text(
            '\n'.join('%s=%s' % (k, fields.get(k, '')) for k in order) + '\n')

    def attention_keys(self):
        p = self.state / 'attention'
        if not p.exists():
            return []
        return [line.split('\t')[1] for line in p.read_text().splitlines() if '\t' in line]

    def set_conf(self, **values):
        """Rewrite keys in the *installed* configuration (what guard.sh reads).

        install.sh records the shipped file, so a case that wants a different
        cadence edits the installed copy the way an operator would."""
        path = self.prefix / 'config' / 'android.conf'
        lines = []
        for line in path.read_text().splitlines():
            key = line.split('=', 1)[0]
            if key in values:
                lines.append('%s=%s' % (key, values.pop(key)))
            else:
                lines.append(line)
        for key, value in values.items():
            lines.append('%s=%s' % (key, value))
        path.write_text('\n'.join(lines) + '\n')
        path.chmod(0o600)

    def state_snapshot(self):
        """The package state as a tick must leave it: everything except the
        diagnostic counter the guard rewrites on purpose
        (state/guard-managed-sample). No generation, applied record, stat or
        rule may change behind it."""
        return {k: v for k, v in tree_snapshot(self.state).items()
                if k != 'guard-managed-sample'}

    def ktool_log(self):
        """Every kernel-tool invocation the baseline walked (V11_TEST_TOOL_LOG)."""
        p = self.root / 'ktool.log'
        return p.read_text().splitlines() if p.exists() else []

    def captures(self):
        """One entry per assemble: each walk dumps the v4 mangle table once."""
        return [line for line in self.ktool_log()
                if line == 'iptables -w 2 -t mangle -S']

    def curl_probes(self):
        """Number of external 204 probes the fake curl served."""
        p = self.root / 'curl.log'
        return len(p.read_text().splitlines()) if p.exists() else 0

    def wait_gone(self, pid, timeout=5.0):
        end = time.time() + timeout
        while time.time() < end:
            if not Path('/proc/%d' % pid).exists():
                return True
            time.sleep(0.05)
        return not Path('/proc/%d' % pid).exists()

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

    def make_source(self, version=2, pools=None):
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
        (src / 'run.json').write_text(json.dumps([
            {'tag': 'n1', 'eligible': True, 'score': 1.0, 'country': 'US',
             'sites': {}}], separators=(',', ':')) + '\n')
        # The device-local fixture the sampler double publishes: a real
        # score.jq input, deliberately a different country from run.json so a
        # test can tell which ranking reached build.jq.
        self.measurements.write_text(json.dumps([
            {'tag': 'n1', 'eligible': True, 'rtt': 20.0, 'speed': 100.0,
             'reliability': 1.0, 'country': 'DE', 'sites': {}}],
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
            'id': self.device, 'platform': 'android', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'localhost'},
            'commands': {'apply': 'apply'},
            'paths': {'config': str(self.state / 'base-config.json'),
                      'state': str(self.state), 'package': str(self.prefix),
                      'jq': str(self.bin / 'jq')},
            'health_port': self.health_port,
            'inbounds': [], 'owner_rules': [], 'dns': {},
        }
        return src

    def publish(self, src, attempt=None):
        attempt = attempt or att(self.name)
        self.inbox.mkdir(parents=True, exist_ok=True)
        dest = self.inbox / ('bundle-%s-%s' % (self.snapshot_id, attempt))
        publish.build_device_bundle(str(src), self.device_entry, self.engine,
                                    attempt, str(dest))
        self.attempt = attempt
        return attempt

    def xray_stat(self):
        p = self.state / 'xray.stat'
        if not p.exists():
            return {}
        return dict(line.split('=', 1) for line in p.read_text().splitlines() if '=' in line)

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
        st = self.xray_stat()
        pid = st.get('pid', '')
        if pid.isdigit():
            try:
                os.kill(int(pid), 9)
            except (ProcessLookupError, PermissionError):
                pass


# --- real firewall.sh status fixture ---------------------------------------
# The installed package replaces platform/android/firewall.sh with a recording
# double, so the real status matcher (table dump + in-process comparison) needs
# its own kernel-tool fixture. It accepts only a full-table `-S` read: a `-C`,
# a per-chain `-S` or a mutating call is reported as an unexpected invocation,
# which is how the O(tables) claim below is enforced.
PLANE_FAKE = r'''#!/bin/sh
dir='%(dir)s'
who='%(who)s'
[ -n "${V11_TEST_TOOL_LOG:-}" ] && printf '%%s %%s\n' "$who" "$*" >> "$V11_TEST_TOOL_LOG" 2>/dev/null
table= mode= chain= prev=
for a in "$@"; do
    if [ "$prev" = -t ]; then table=$a; fi
    if [ "$prev" = -S ]; then chain=$a; fi
    case $a in
        -S) mode=S ;;
        -C|-A|-I|-N|-F|-X|-D) mode=bad ;;
    esac
    prev=$a
done
[ -n "$table" ] || table=filter
if [ "$mode" != S ] || [ -n "$chain" ]; then
    printf '%%s\n' "unexpected invocation: $*" >&2
    exit 99
fi
v=
[ -f "$dir/planefw.variant" ] && v=$(cat "$dir/planefw.variant" 2>/dev/null)
case $v in
    fail) printf '%%s\n' 'iptables: permission denied (are you root?)' >&2; exit 1 ;;
    v6fail)
        if [ "$who" = ip6tables ]; then
            printf '%%s\n' 'ip6tables: permission denied (are you root?)' >&2
            exit 1
        fi ;;
esac
case $table in
    mangle) cat "$dir/plane-%(fam)s-mangle.txt" 2>/dev/null || exit 1 ;;
    nat) cat "$dir/plane-%(fam)s-nat.txt" 2>/dev/null || exit 1 ;;
    *) printf '%%s\n' 'iptables: can not initialize table' >&2; exit 1 ;;
esac
'''


def _plane_conf(c):
    conf = {}
    for line in c.conf.read_text().splitlines():
        if '=' in line and not line.startswith('#'):
            k, v = line.split('=', 1)
            conf[k] = v
    return conf


def _plane_rules(conf):
    mark = conf['FW_MARK']
    clear = conf['FW_CLEAR_MARK']
    setmark = conf['FW_SET_MARK']
    connmask = conf['FW_CONNMASK']
    tproxy = conf['TPROXY_PORT']
    uids = conf['EXEMPT_UIDS'].split()
    dests = conf['EXEMPT_DESTS'].split()
    out = []
    for u in uids:
        out.append('-A PH_BG_OUT -m owner --uid-owner %s -j MARK --set-xmark %s' % (u, clear))
        out.append('-A PH_BG_OUT -m owner --uid-owner %s -j RETURN' % u)
    for d in dests:
        if ':' in d:
            continue
        out.append('-A PH_BG_OUT -d %s -j MARK --set-xmark %s' % (d, clear))
        out.append('-A PH_BG_OUT -d %s -j RETURN' % d)
    out += [
        '-A PH_BG_OUT -m conntrack --ctstate RELATED,ESTABLISHED -m connmark ! --mark %s -j RETURN' % mark,
        '-A PH_BG_OUT -m connmark --mark %s -j CONNMARK --restore-mark --nfmask %s --ctmask %s' % (mark, connmask, connmask),
        '-A PH_BG_OUT -m connmark --mark %s -j RETURN' % mark,
    ]
    for p in ('tcp', 'udp'):
        out += [
            '-A PH_BG_OUT -p %s -j MARK --set-xmark %s' % (p, setmark),
            '-A PH_BG_OUT -p %s -j CONNMARK --save-mark --nfmask %s --ctmask %s' % (p, connmask, connmask),
            '-A PH_BG_OUT -p %s -j RETURN' % p,
        ]
    pre4 = []
    pre6 = []
    for p in ('tcp', 'udp'):
        pre4.append('-A PH_BG_PRE -p %s -m mark --mark %s -j TPROXY --on-port %s --on-ip 127.0.0.1 --tproxy-mark %s' % (p, setmark, tproxy, mark))
        pre6.append('-A PH_BG_PRE -p %s -m mark --mark %s -j TPROXY --on-port %s --on-ip ::1 --tproxy-mark %s' % (p, setmark, tproxy, mark))
    nat = []
    for alias, target in ((conf['FW_ALIAS_SOCKS_PORT'], conf['SOCKS_PORT']),
                          (conf['FW_ALIAS_HTTP_PORT'], conf['HTTP_PORT']),
                          (conf['FW_ALIAS_HEALTH_PORT'], conf['HEALTH_PORT'])):
        nat.append('-A PH_BG_NAT -d 127.0.0.1/32 -p tcp -m tcp --dport %s -j REDIRECT --to-ports %s' % (alias, target))
    pol = ['-P PREROUTING ACCEPT', '-P INPUT ACCEPT', '-P FORWARD ACCEPT',
           '-P OUTPUT ACCEPT', '-P POSTROUTING ACCEPT']
    v4m = pol + ['-A OUTPUT -j PH_BG_OUT',
                 '-A PREROUTING -i lo -m mark --mark %s -j PH_BG_PRE' % mark,
                 '-N PH_BG_OUT'] + out + ['-N PH_BG_PRE'] + pre4
    v4n = pol + ['-A OUTPUT -j PH_BG_NAT', '-N PH_BG_NAT'] + nat
    v6m = pol + ['-A OUTPUT -j PH_BG_OUT',
                 '-A PREROUTING -i lo -m mark --mark %s -j PH_BG_PRE' % mark,
                 '-N PH_BG_OUT'] + out + ['-N PH_BG_PRE'] + pre6
    return {'v4-mangle': v4m, 'v4-nat': v4n, 'v6-mangle': v6m}


def _plane_setup(c):
    tree = c.root / 'fwreal'
    shutil.copytree(ANDROID, tree,
                    ignore=shutil.ignore_patterns('tests', '__pycache__'))
    conf = _plane_conf(c)
    binp = c.root / 'planebin'
    binp.mkdir(exist_ok=True)
    for name, fam, who in (('iptables', 'v4', 'iptables'),
                           ('ip6tables', 'v6', 'ip6tables')):
        p = binp / name
        p.write_text(PLANE_FAKE % {'dir': c.root, 'who': who, 'fam': fam})
        p.chmod(0o755)
    for key, lines in _plane_rules(conf).items():
        (c.root / ('plane-%s.txt' % key)).write_text('\n'.join(lines) + '\n')
    (binp / 'ip').write_text(FAKE_IP % {'dir': c.root})
    (binp / 'ip').chmod(0o755)
    (binp / 'sysctl').write_text(FAKE_SYSCTL % {'dir': c.root})
    (binp / 'sysctl').chmod(0o755)
    lines = []
    for line in c.conf.read_text().splitlines():
        if line.startswith('SYSTEM_BIN='):
            line = 'SYSTEM_BIN=%s' % binp
        lines.append(line)
    (tree / 'config' / 'android.conf').write_text('\n'.join(lines) + '\n')
    (tree / 'config' / 'android.conf').chmod(0o600)
    c.state.mkdir(parents=True, exist_ok=True)
    c.state.chmod(0o700)
    # A real apply records the v6 intent before anything asks for status; the
    # fixture plane includes v6, so the record has to say on.
    (c.state / 'firewall-v6').write_text('on\n')
    return tree


def _plane_run(c, tree, *args, log=None):
    if log is not None and Path(log).exists():
        Path(log).unlink()
    env = c.env()
    if log is not None:
        env['V11_TEST_TOOL_LOG'] = str(log)
    return subprocess.run(['sh', str(tree / 'platform' / 'android' / 'firewall.sh')] + list(args),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=env, text=True, timeout=120)


def _plane_ipt_calls(log):
    if not Path(log).exists():
        return []
    return [line for line in Path(log).read_text().splitlines()
            if line.startswith('iptables ') or line.startswith('ip6tables ')]


def _plane_cache(c):
    out = {}
    for p in sorted(c.state.glob('firewall-check-*.cache')):
        f = p.read_text().split()
        if len(f) >= 5:
            out[p.name] = {'sig': f[0], 'sha': f[1], 'run': f[2],
                           'ts': f[3], 'verdict': f[4]}
    return out


def _per_chain_probe(c, name):
    """What the old per-chain `-S <chain>` probe produced for one capture entry."""
    parts = name.split('/')
    fam, table, chain = parts[0], parts[2], parts[3]
    tool = c.sys / ('iptables' if fam == 'v4' else 'ip6tables')
    r = subprocess.run([str(tool), '-w', '2', '-t', table, '-S', chain],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       env=c.env(), text=True, timeout=60)
    if r.returncode == 0:
        present, absent = True, False
    elif ('No chain' in r.stderr or 'does not exist' in r.stderr
          or 'no such' in r.stderr.lower()):
        present, absent = False, True
    else:
        raise AssertionError('probe read failed: %r' % r.stderr)
    lines = [line for line in r.stdout.splitlines() if line]
    return {'name': name, 'rc': r.returncode, 'present': present,
            'absent': absent,
            'count': len([line for line in lines if line.startswith('-A ')]),
            'lines': lines}


def test_firewall_status_processes(c):
    """One tick reads each table once; every owned rule is judged in-process.

    The same fake rule set drives the positive verdict, a missing rule, a
    changed field, a missing chain and an unreadable dump; each negative must
    stay a non-zero status (what makes the guard call ensure), and the verdict
    cache must be reused while the dump is unchanged and invalidated as soon as
    it changes."""
    tree = _plane_setup(c)
    log = c.root / 'plane.log'
    r = _plane_run(c, tree, 'status', log=log)
    c.check('fwt/healthy-exit', r.returncode == 0, (r.stdout + r.stderr)[-300:])
    c.check('fwt/healthy-out', r.stdout.strip() == 'FW ok', r.stdout)
    calls = _plane_ipt_calls(log)
    c.check('fwt/table-reads', len(calls) == 3, str(calls))
    c.check('fwt/all-dumps', all(line.rstrip().endswith(' -S') for line in calls), str(calls))
    c.check('fwt/no-per-rule-check',
            not any(' -C ' in (' ' + line + ' ') for line in calls), str(calls))
    cache1 = _plane_cache(c)
    c.check('fwt/cache-written',
            len(cache1) == 3 and all(v['verdict'] == 'ok' for v in cache1.values()),
            str(cache1))
    r = _plane_run(c, tree, 'status', log=log)
    cache2 = _plane_cache(c)
    c.check('fwt/cached-exit', r.returncode == 0, (r.stdout + r.stderr)[-300:])
    c.check('fwt/cache-reused',
            {k: v['run'] for k, v in cache1.items()} ==
            {k: v['run'] for k, v in cache2.items()}, str(cache2))

    mangle = c.root / 'plane-v4-mangle.txt'
    original = mangle.read_text()
    # A missing rule: still drift, never "nothing to repair".
    mangle.write_text(original.replace('-A PH_BG_OUT -p udp -j RETURN\n', ''))
    r = _plane_run(c, tree, 'status', log=log)
    c.check('fwt/missing-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt/missing-item', 'FW drift:out-udp-return' in r.stdout, r.stdout)
    c.check('fwt/missing-cache', _plane_cache(c)['firewall-check-4-mangle.cache']['verdict'] ==
            'out-udp-return', str(_plane_cache(c)))
    mangle.write_text(original)

    nat = c.root / 'plane-v4-nat.txt'
    nat_orig = nat.read_text()
    alias = _plane_conf(c)['FW_ALIAS_SOCKS_PORT']
    nat.write_text(nat_orig.replace('--to-ports %s' % _plane_conf(c)['SOCKS_PORT'],
                                    '--to-ports 49099'))
    r = _plane_run(c, tree, 'status', log=log)
    c.check('fwt/changed-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt/changed-item', 'FW drift:nat-redirect-%s' % alias in r.stdout, r.stdout)
    nat.write_text(nat_orig)

    # A missing chain: every rule in it is a miss, and the reported item is the
    # first one the old per-rule order would have hit.
    mangle.write_text('\n'.join(
        line for line in original.splitlines()
        if not (line.startswith('-N PH_BG_PRE') or line.startswith('-A PH_BG_PRE'))) + '\n')
    r = _plane_run(c, tree, 'status', log=log)
    c.check('fwt/nochain-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt/nochain-item', 'FW drift:pre-tcp' in r.stdout, r.stdout)
    mangle.write_text(original)

    # An unreadable dump is fail-closed too, and there is no per-rule fallback.
    (c.root / 'planefw.variant').write_text('fail\n')
    r = _plane_run(c, tree, 'status', log=log)
    calls = _plane_ipt_calls(log)
    c.check('fwt/fail-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt/fail-item', 'FW drift:nat-dump' in r.stdout, r.stdout)
    c.check('fwt/fail-no-fallback',
            not any(' -C ' in (' ' + line + ' ') for line in calls), str(calls))
    (c.root / 'planefw.variant').unlink()

    r = _plane_run(c, tree, 'status', log=log)
    c.check('fwt/recovered', r.returncode == 0 and r.stdout.strip() == 'FW ok',
            (r.stdout + r.stderr)[-300:])


def _plane_cache_record(c):
    p = c.state / 'firewall-check-4-mangle.cache'
    lines = p.read_text().splitlines()
    return p, lines


def test_firewall_v6_state_tristate(c):
    """A v6 question that could not be asked is drift, not "nothing to check".

    missing record + a chain we cannot account for, a corrupt/empty record, and
    a failed/empty/garbage dump must all be fail-closed. Only a clean read that
    shows no owned v6 chain may be skipped without a record."""
    tree = _plane_setup(c)
    state = c.state / 'firewall-v6'
    dump = c.root / 'plane-v6-mangle.txt'
    dump_orig = dump.read_text()

    r = _plane_run(c, tree, 'status')
    c.check('fwt6/healthy', r.returncode == 0 and r.stdout.strip() == 'FW ok',
            (r.stdout + r.stderr)[-300:])

    state.unlink()
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/missing-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt6/missing-item', 'FW drift:v6-unknown' in r.stdout, r.stdout)

    for label, body in (('corrupt', 'banana\n'), ('empty-record', '')):
        state.write_text(body)
        r = _plane_run(c, tree, 'status')
        c.check('fwt6/%s-exit' % label, r.returncode == 1, (r.stdout + r.stderr)[-300:])
        c.check('fwt6/%s-item' % label, 'FW drift:v6-unknown' in r.stdout, r.stdout)

    # "off" is a recorded decision, not an unknown: it is skipped.
    state.write_text('off:no-tproxy\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/off-exit', r.returncode == 0, (r.stdout + r.stderr)[-300:])
    c.check('fwt6/off-note', 'IPv6 capture off' in r.stdout, r.stdout)

    # A dump failure with no record is unknown (v6-unknown); with an explicit
    # on record the existing dump drift name is kept.
    state.unlink()
    (c.root / 'planefw.variant').write_text('v6fail\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/dumpfail-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwt6/dumpfail-item', 'FW drift:v6-unknown' in r.stdout, r.stdout)
    state.write_text('on\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/on-dumpfail-item', 'FW drift:mangle-dump-6' in r.stdout, r.stdout)
    (c.root / 'planefw.variant').unlink()

    # Empty and unparsable dumps are unknown, not "chain absent".
    state.unlink()
    for label, body in (('empty-dump', ''), ('garbage-dump', 'garbage\n')):
        dump.write_text(body)
        r = _plane_run(c, tree, 'status')
        c.check('fwt6/%s-exit' % label, r.returncode == 1, (r.stdout + r.stderr)[-300:])
        c.check('fwt6/%s-item' % label, 'FW drift:v6-unknown' in r.stdout, r.stdout)

    # A readable table with no owned v6 chain is the one skippable case.
    dump.write_text('-P PREROUTING ACCEPT\n-P OUTPUT ACCEPT\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/absent-exit', r.returncode == 0, (r.stdout + r.stderr)[-300:])
    c.check('fwt6/absent-out', r.stdout.strip() == 'FW ok', r.stdout)

    dump.write_text(dump_orig)
    state.write_text('on\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwt6/restored', r.returncode == 0 and r.stdout.strip() == 'FW ok',
            (r.stdout + r.stderr)[-300:])


def test_firewall_cache_integrity(c):
    """A cache record is either exactly what this version wrote or a miss.

    Editing a drift verdict to ok, truncating the record, appending a field,
    changing the digest, or leaving a previous-version record must all
    recompute the verdict (the run counter advances) and still report drift."""
    tree = _plane_setup(c)
    mangle = c.root / 'plane-v4-mangle.txt'
    original = mangle.read_text()
    mangle.write_text(original.replace('-A PH_BG_OUT -p udp -j RETURN\n', ''))

    r = _plane_run(c, tree, 'status')
    c.check('fwci/drift-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwci/drift-item', 'FW drift:out-udp-return' in r.stdout, r.stdout)
    path, lines = _plane_cache_record(c)
    c.check('fwci/two-lines', len(lines) == 2, str(lines))
    first = lines[0].split()
    c.check('fwci/six-fields', len(first) == 6, str(lines))
    c.check('fwci/version', len(first) == 6 and first[5] == '2', str(lines))
    c.check('fwci/sum-line', lines[1].startswith('sum ') and len(lines[1]) == 68,
            str(lines))
    run = int(first[2])

    # verdict rewritten to ok with a stale digest and a fresh timestamp: only
    # the digest can catch this, so a run-counter bump proves the recompute.
    edited = first[:]
    edited[3] = str(int(time.time()))
    edited[4] = 'ok'
    path.write_text(' '.join(edited) + '\n' + lines[1] + '\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwci/verdict-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwci/verdict-item', 'FW drift:out-udp-return' in r.stdout, r.stdout)
    _, lines = _plane_cache_record(c)
    c.check('fwci/verdict-recomputed', int(lines[0].split()[2]) > run, str(lines))
    run = int(lines[0].split()[2])

    # truncated: record without its digest.
    path.write_text(lines[0] + '\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwci/truncated-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    _, lines = _plane_cache_record(c)
    c.check('fwci/truncated-recomputed', int(lines[0].split()[2]) > run, str(lines))
    run = int(lines[0].split()[2])

    # extra field on the record line.
    path.write_text(lines[0] + ' extra\n' + lines[1] + '\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwci/extra-field-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    _, lines = _plane_cache_record(c)
    c.check('fwci/extra-field-recomputed', int(lines[0].split()[2]) > run, str(lines))
    run = int(lines[0].split()[2])

    # digest changed but fields left alone.
    path.write_text(lines[0] + '\nsum ' + '0' * 64 + '\n')
    r = _plane_run(c, tree, 'status')
    c.check('fwci/digest-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    _, lines = _plane_cache_record(c)
    c.check('fwci/digest-recomputed', int(lines[0].split()[2]) > run, str(lines))
    run = int(lines[0].split()[2])

    # old-version record (sig sha run ts verdict, no version/digest).
    first = lines[0].split()
    path.write_text('%s %s %d %d out-udp-return\n'
                    % (first[0], first[1], run + 1, int(time.time())))
    r = _plane_run(c, tree, 'status')
    c.check('fwci/old-exit', r.returncode == 1, (r.stdout + r.stderr)[-300:])
    c.check('fwci/old-item', 'FW drift:out-udp-return' in r.stdout, r.stdout)
    _, lines = _plane_cache_record(c)
    c.check('fwci/old-recomputed', int(lines[0].split()[2]) > run, str(lines))
    c.check('fwci/old-rewritten', len(lines) == 2 and len(lines[0].split()) == 6,
            str(lines))

    mangle.write_text(original)
    r = _plane_run(c, tree, 'status')
    c.check('fwci/recovered', r.returncode == 0 and r.stdout.strip() == 'FW ok',
            (r.stdout + r.stderr)[-300:])


def test_firewall_baseline_table_read(c):
    """A capture reads each table once and emits the per-chain probe objects."""
    r = c.install()
    c.check('brd/install', r.returncode == 0, r.stderr[-400:])
    log = c.root / 'cap.log'
    for variant, wanted in ((None, ()), ('nested', ('PH_BG_X1', 'PH_BG_X2')),
                            ('nonat', ()), ('cold', ())):
        c.fw_variant(variant)
        if log.exists():
            log.unlink()
        out = c.root / ('cap-%s.json' % (variant or 'plain'))
        cap = c.baseline('capture', str(out),
                         env_extra={'V11_TEST_TOOL_LOG': str(log)})
        c.check('brd/%s-capture' % (variant or 'plain'), cap.returncode == 0,
                (cap.stdout + cap.stderr)[-400:])
        doc = json.loads(out.read_text())
        by = {p['name']: p for p in doc['probes']}
        bad = [name for name, probe in by.items()
               if '/iptables/' in name and probe != _per_chain_probe(c, name)]
        c.check('brd/%s-probes-match-per-chain' % (variant or 'plain'), not bad,
                str(bad[:3]))
        for chain in wanted:
            c.check('brd/%s-%s-reached' % (variant or 'plain', chain),
                    'v4/iptables/mangle/%s' % chain in by, str(sorted(by)))
        calls = _plane_ipt_calls(log)
        c.check('brd/%s-table-reads' % (variant or 'plain'), len(calls) == 3,
                str(calls))
        c.check('brd/%s-no-chain-reads' % (variant or 'plain'),
                all(line.rstrip().endswith(' -S') for line in calls), str(calls))
    c.fw_variant(None)


def test_firewall_owned_check(c):
    """`--check-owned` judges only the objects this package builds.

    The hot path must not be frozen by netd/vendor churn (other chains, rules of
    a higher priority, other tables), but every object of ours - chains, entry
    jumps, the whole ip-rule segment below the plane priority, the routing rule
    (text exactly `from all fwmark <mark> lookup <table>`), the route set of the
    plane table, the sysctls, exemptions, IPv6 - is still compared exactly, and
    both sides must satisfy the plane's invariants first. A capture that cannot
    answer one of those questions is exit 2, never "no drift"."""
    r = c.install()
    c.check('own/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('own/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    ref = c.plane_marker()

    ok = c.baseline('--check-owned', str(ref))
    c.check('own/ok', ok.returncode == 0 and 'owned: ok' in ok.stdout,
            ok.stdout + ok.stderr)
    c.check('own/ok-no-drift', 'owned-drift' not in ok.stdout, ok.stdout)

    # netd-style: rules appear around ours (AOSP netd commonly uses 10000+).
    # Nothing of ours changed, and no rule runs before our lookup.
    (c.root / 'ip.variant').write_text('netd\n')
    netd = c.baseline('--check-owned', str(ref))
    c.check('own/netd-ok', netd.returncode == 0, netd.stdout + netd.stderr)
    c.check('own/netd-diagnostic',
            'changes outside the plane ignored' in netd.stdout, netd.stdout)
    c.check('own/netd-no-drift', 'owned-drift' not in netd.stdout, netd.stdout)
    (c.root / 'ip.variant').unlink()

    # A rule added at a priority above 9000 runs after our lookup: outside.
    (c.root / 'ip.variant').write_text('postchange\n')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/post-ok', out.returncode == 0, out.stdout + out.stderr)
    c.check('own/post-diagnostic',
            'changes outside the plane ignored' in out.stdout, out.stdout)
    (c.root / 'ip.variant').unlink()

    # The same kind of addition below plane.priority is owned drift: that rule
    # runs before our lookup and can end routing there.
    (c.root / 'ip.variant').write_text('preinsert\n')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/preinsert-exit', out.returncode == 1, out.stdout + out.stderr)
    c.check('own/preinsert-item',
            'owned-drift: rpdb_before.v4' in out.stdout, out.stdout)
    (c.root / 'ip.variant').unlink()

    # A baseline recorded with a rule below 9000: changing or dropping that rule
    # is drift even though our own 9000 rule is untouched.
    pre_ref = c.root / 'pre-baseline.json'
    (c.root / 'ip.variant').write_text('prebase\n')
    cap = c.baseline('capture', str(pre_ref))
    c.check('own/prebase-capture', cap.returncode == 0, cap.stdout + cap.stderr)
    ok = c.baseline('--check-owned', str(pre_ref))
    c.check('own/prebase-ok', ok.returncode == 0, ok.stdout + ok.stderr)
    (c.root / 'ip.variant').write_text('premod\n')
    out = c.baseline('--check-owned', str(pre_ref))
    c.check('own/premod-exit', out.returncode == 1, out.stdout + out.stderr)
    c.check('own/premod-item',
            'owned-drift: rpdb_before.v4' in out.stdout, out.stdout)
    (c.root / 'ip.variant').write_text('predel\n')
    out = c.baseline('--check-owned', str(pre_ref))
    c.check('own/predel-exit', out.returncode == 1, out.stdout + out.stderr)
    c.check('own/predel-item',
            'owned-drift: rpdb_before.v4' in out.stdout, out.stdout)
    (c.root / 'ip.variant').unlink()

    # Every owned object, one change at a time. Each must be exit 1 and name the
    # object that moved.
    cases = [
        ('ip', 'norule', 'rpdb.v4'),
        ('ip', 'lookup', 'rpdb.v4'),
        ('ip', 'dupe', 'rpdb.v4'),
        ('ip', 'markother', 'rpdb.v4'),
        ('ip', 'markmask', 'rpdb.v4'),
        ('ip', 'selector', 'rpdb.v4'),
        ('ip', 'route-extra', 'routes.v4'),
        ('ip', 'route-throw', 'routes.v4'),
        ('ip', 'route-throwonly', 'routes.v4'),
        ('fw', 'ownout', 'chains.v4/mangle/PH_BG_OUT'),
        ('fw', 'ownshort', 'chains.v4/mangle/PH_BG_OUT'),
        ('fw', 'ownreorder', 'chains.v4/mangle/PH_BG_OUT'),
        ('fw', 'ownpre', 'chains.v4/mangle/PH_BG_PRE'),
        ('fw', 'ownnat', 'chains.v4/nat/PH_BG_NAT'),
        ('fw', 'own6out', 'chains.v6/mangle/PH_BG_OUT'),
        ('fw', 'own6pre', 'chains.v6/mangle/PH_BG_PRE'),
        ('fw', 'entrydupe', 'entries.v4/mangle/OUTPUT'),
    ]
    for kind, variant, item in cases:
        if kind == 'ip':
            (c.root / 'ip.variant').write_text(variant + '\n')
        else:
            c.fw_variant(variant)
        out = c.baseline('--check-owned', str(ref))
        c.check('own/%s-exit' % variant, out.returncode == 1,
                '%s %s' % (out.returncode, out.stdout + out.stderr))
        c.check('own/%s-item' % variant,
                ('owned-drift: ' + item) in out.stdout, out.stdout)
        if kind == 'ip':
            (c.root / 'ip.variant').unlink()
        else:
            c.fw_variant(None)

    # A rule that merely pushes our jump down the chain is not our drift: the
    # position is decided by whatever else writes OUTPUT. The jump still exists
    # exactly once with its recorded text, so the verdict is 0 plus a diagnostic.
    c.fw_variant('pre')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/pre-position-exit', out.returncode == 0,
            '%s %s' % (out.returncode, out.stdout + out.stderr))
    c.check('own/pre-position-diagnostic',
            'changes outside the plane ignored' in out.stdout, out.stdout)
    c.fw_variant(None)

    # Invariants are checked before equality. A live side that violates them is
    # owned drift (1) even when it equals the baseline.
    c.fw_variant('cold')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/live-missing-chain-exit', out.returncode == 1,
            out.stdout + out.stderr)
    c.check('own/live-missing-chain-item',
            'owned-drift: chains.' in out.stdout, out.stdout)
    c.fw_variant(None)

    # A baseline that violates them proves nothing and cannot authorise a
    # takeover: 2, never 0 and never 1.
    doc = json.loads(ref.read_text())
    for p in doc['probes']:
        if p['name'] == 'v4/iptables/mangle/PH_BG_OUT':
            p['present'] = False
            p['absent'] = True
            p['count'] = 0
            p['lines'] = []
    bad = c.root / 'bad-chain.json'
    bad.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(bad))
    c.check('own/baseline-missing-chain-exit', out.returncode == 2,
            out.stdout + out.stderr)
    c.check('own/baseline-missing-chain-item',
            'baseline violates' in out.stdout, out.stdout)

    doc = json.loads(ref.read_text())
    for p in doc['probes']:
        if p['name'] == 'v4/iptables/mangle/OUTPUT':
            p['lines'] = ['-P OUTPUT ACCEPT',
                          '-A OUTPUT -p tcp --dport 1 -j ACCEPT',
                          '-A OUTPUT -j PH_BG_OUT']
            p['count'] = 2
    bad = c.root / 'bad-entry.json'
    bad.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(bad))
    # An external rule in front of our jump does not invalidate the baseline:
    # the jump is still there exactly once with its recorded text.
    c.check('own/baseline-entry-exit', out.returncode == 0,
            out.stdout + out.stderr)

    doc = json.loads(ref.read_text())
    doc['rules']['v4'] = ['9000:\tfrom all fwmark 0x20000000/0x20000000 lookup 2022']
    bad = c.root / 'bad-rpdb.json'
    bad.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(bad))
    c.check('own/baseline-mark-exit', out.returncode == 2,
            out.stdout + out.stderr)
    c.check('own/baseline-mark-item',
            'baseline violates' in out.stdout, out.stdout)

    # A live rule whose text is not exactly `from all fwmark <mark> lookup
    # <table>` is drift even though fwmark/lookup parse out correctly.
    for variant in ('markmask', 'selector'):
        (c.root / 'ip.variant').write_text(variant + '\n')
        out = c.baseline('--check-owned', str(ref))
        c.check('own/text-%s-exit' % variant, out.returncode == 1,
                out.stdout + out.stderr)
        c.check('own/text-%s-item' % variant,
                'owned-drift: rpdb.v4.line' in out.stdout, out.stdout)
        (c.root / 'ip.variant').unlink()

    # A sysctl is written by this package, so a changed value is our drift.
    (c.root / 'sysctl.variant').write_text('0\n')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/sysctl-exit', out.returncode == 1, out.stdout + out.stderr)
    c.check('own/sysctl-item', 'owned-drift: sysctl.route_localnet' in out.stdout,
            out.stdout)
    c.check('own/sysctl-accept-local', 'owned-drift: sysctl.accept_local' in out.stdout,
            out.stdout)
    (c.root / 'sysctl.variant').unlink()

    # The exemption set is part of what the plane promises to let through.
    (c.state / 'firewall-exempt-uids').write_text('20000\n')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/exempt-exit', out.returncode == 1, out.stdout + out.stderr)
    c.check('own/exempt-item', 'owned-drift: exempt.uids' in out.stdout, out.stdout)
    (c.state / 'firewall-exempt-uids').unlink()

    # IPv6 appearing/disappearing between capture and check is not drift of our
    # objects: the v6 half is not comparable, so the answer is "unknown" (2).
    (c.root / 'ip.variant').write_text('v6off\n')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/v6-state-exit', out.returncode == 2, out.stdout + out.stderr)
    c.check('own/v6-state-item', 'IPv6 state' in out.stdout, out.stdout)
    (c.root / 'ip.variant').unlink()

    # Unreadable live rules, a missing reference, and a reference that lost one
    # of the owned probes are all 2 - never 0.
    c.fw_variant('broken')
    out = c.baseline('--check-owned', str(ref))
    c.check('own/unreadable-exit', out.returncode == 2, out.stdout + out.stderr)
    c.fw_variant(None)

    out = c.baseline('--check-owned', str(c.root / 'no-such.json'))
    c.check('own/missing-ref-exit', out.returncode == 2, out.stdout + out.stderr)

    doc = json.loads(ref.read_text())
    doc['probes'] = [p for p in doc['probes'] if p['name'] != 'v4/ip/rule']
    cut = c.root / 'cut-probe.json'
    cut.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(cut))
    c.check('own/cut-probe-exit', out.returncode == 2, out.stdout + out.stderr)
    c.check('own/cut-probe-names', 'probe v4/ip/rule' in out.stdout, out.stdout)

    # A capture of another plane (different mark/table/priority) cannot be
    # compared with the live rules this configuration builds.
    doc = json.loads(ref.read_text())
    doc['plane'] = dict(doc['plane'], mark='0x1/0x1')
    wrong = c.root / 'wrong-plane.json'
    wrong.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(wrong))
    c.check('own/wrong-plane-exit', out.returncode == 2, out.stdout + out.stderr)
    c.check('own/wrong-plane-message',
            'does not match the configuration' in out.stdout, out.stdout)

    doc = json.loads(ref.read_text())
    doc['sysctl'] = {'route_localnet': 1, 'accept_local': '1'}
    bad = c.root / 'bad-sysctl.json'
    bad.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    out = c.baseline('--check-owned', str(bad))
    c.check('own/cut-sysctl-exit', out.returncode == 2, out.stdout + out.stderr)

    # The stricter modes are unchanged: the same outside rule still fails
    # `--check`, and `--check-managed` still classifies it as outside.
    (c.root / 'ip.variant').write_text('netd\n')
    whole = c.baseline('--check', str(ref))
    c.check('own/netd-still-strict', whole.returncode == 1, whole.stdout + whole.stderr)
    cls = c.baseline('--check-managed', str(ref))
    c.check('own/netd-classified-outside', cls.returncode == 1 and
            'outside' in cls.stdout, cls.stdout + cls.stderr)
    (c.root / 'ip.variant').unlink()


def test_firewall_owned_hotpath(c):
    """End-to-end: the hot path is refused only for owned drift.

    A netd-style rule change switches normally and writes nothing; an owned
    change refuses without starting a new Xray and without touching applied or
    the marker; a cold boot still rebuilds; an unreadable plane refuses."""
    r = c.install()
    c.check('hot/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('hot/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    ref = c.plane_marker()
    pid = int(c.xray_stat()['pid'])
    applied = (c.state / 'applied.json').read_bytes()
    marker_sha = hashlib.sha256((c.state / 'firewall-plane').read_bytes()).hexdigest()
    c.check('hot/marker-present', ref.is_file())

    # netd churn: allowed, no firewall write, marker/applied untouched.
    (c.root / 'ip.variant').write_text('netd\n')
    h = c.hook_call('platform_restart "$G"')
    c.check('hot/netd-exit', h.returncode == 0, h.stdout + h.stderr)
    pid2 = int(c.xray_stat()['pid'])
    c.check('hot/netd-new-pid', pid2 != pid)
    c.check('hot/netd-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.check('hot/netd-no-attention', not c.attention_keys(), str(c.attention_keys()))
    c.check('hot/netd-marker-unchanged',
            hashlib.sha256((c.state / 'firewall-plane').read_bytes()).hexdigest() ==
            marker_sha)
    c.check('hot/netd-applied-unchanged',
            (c.state / 'applied.json').read_bytes() == applied)
    c.check('hot/netd-logged',
            any('outside the managed chains' in line for line in c.pkg_fw_log()),
            str(c.pkg_fw_log()[-3:]))
    # The same outside drift is not appended again on the next tick.
    before = len([l for l in c.pkg_fw_log() if 'outside the managed chains' in l])
    h = c.hook_call('platform_restart "$G"')
    after = len([l for l in c.pkg_fw_log() if 'outside the managed chains' in l])
    c.check('hot/netd-dedup', h.returncode == 0 and after == before,
            '%s %s' % (after, c.pkg_fw_log()[-3:]))
    pid2 = int(c.xray_stat()['pid'])
    (c.root / 'ip.variant').unlink()

    # Owned drift: refused, nothing started, applied and marker kept.
    c.fw_variant('ownout')
    n = len(c.fw_calls('ensure'))
    h = c.hook_call('platform_restart "$G"')
    c.check('hot/drift-refused', h.returncode != 0, h.stdout + h.stderr)
    c.check('hot/drift-attention', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('hot/drift-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('hot/drift-no-restart', int(c.xray_stat()['pid']) == pid2)
    c.check('hot/drift-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.check('hot/drift-marker-unchanged',
            hashlib.sha256((c.state / 'firewall-plane').read_bytes()).hexdigest() ==
            marker_sha)
    c.check('hot/drift-applied-unchanged',
            (c.state / 'applied.json').read_bytes() == applied)
    c.fw_variant(None)

    # Cold boot (the three anchor chains gone) is still allowed to rebuild.
    c.fw_variant('cold')
    n = len(c.fw_calls('ensure'))
    h = c.hook_call('platform_restart "$G"')
    c.check('hot/cold-exit', h.returncode == 0, h.stdout + h.stderr)
    c.check('hot/cold-ensure', len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('hot/cold-new-pid', int(c.xray_stat()['pid']) != pid2)
    c.fw_variant(None)

    # A plane that cannot be read is a refusal, not "no drift".
    pid3 = int(c.xray_stat()['pid'])
    c.fw_variant('broken')
    n = len(c.fw_calls('ensure'))
    h = c.hook_call('platform_restart "$G"')
    c.check('hot/unreadable-exit', h.returncode != 0, h.stdout + h.stderr)
    c.check('hot/unreadable-attention', 'firewall-probe-failed' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('hot/unreadable-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('hot/unreadable-no-restart', int(c.xray_stat()['pid']) == pid3)
    c.fw_variant(None)


def test_contract_parity(c):
    for name in ('digest.sh', 'lock.sh', 'receipt.sh', 'state.sh'):
        got = ANDROID / 'contract' / name
        for other in (COMMON, LINUX):
            want = other / 'contract' / name
            c.check('parity/contract-%s-%s' % (name, other.name),
                    got.is_file() and want.is_file() and
                    subprocess.run(['cmp', '-s', str(got), str(want)]).returncode == 0)
    # The transaction lock is one artifact installed into three trees: the
    # check is a byte-level cmp of all three, not a normalised diff.
    blob = (ANDROID / 'contract' / 'lock.sh').read_bytes()
    c.check('parity/lock-three-way',
            blob == (COMMON / 'contract' / 'lock.sh').read_bytes() ==
            (LINUX / 'contract' / 'lock.sh').read_bytes(),
            hashlib.sha256(blob).hexdigest())
    c.check('parity/apply-v11',
            subprocess.run(['cmp', '-s', str(ANDROID / 'core' / 'apply-v11.sh'),
                            str(COMMON / 'core' / 'apply-v11.sh')]).returncode == 0)
    for name in ('build.jq', 'compare.jq', 'sample.sh', 'score.jq', 'validate.sh',
                 'validate-input.jq', 'canonical-json.jq', 'sample-example.json'):
        c.check('parity/core-%s' % name,
                subprocess.run(['cmp', '-s', str(ANDROID / 'core' / name),
                                str(COMMON / 'core' / name)]).returncode == 0)
    for name in ('devices.schema.json', 'rules.schema.json', 'snapshot.schema.json'):
        c.check('parity/schema-%s' % name,
                subprocess.run(['cmp', '-s', str(ANDROID / 'schema' / name),
                                str(COMMON / 'schema' / name)]).returncode == 0)
    # The Android base generator must be a valid jq program and must not use
    # the undefined `host` function of the old skeleton.
    base = ANDROID / 'core' / 'base-config.jq'
    c.check('base/no-host-function', 'listen:host' not in base.read_text())
    r = subprocess.run([REAL_JQ, '-n', '--arg', 'log', '/tmp/log',
                        '--argjson', 'socks', '1', '--argjson', 'http', '2',
                        '--argjson', 'health', '3', '--argjson', 'tproxy', '4',
                        '-f', str(base)], capture_output=True, text=True)
    c.check('base/jq-renders', r.returncode == 0 and '"listen": "127.0.0.1"' in r.stdout,
            r.stderr[-300:])

    scripts = []
    for sub in ('bin', 'lib', 'core', 'platform/android', 'contract'):
        scripts += list((ANDROID / sub).glob('*.sh'))
    for sh in scripts:
        r = subprocess.run(['sh', '-n', str(sh)], capture_output=True)
        c.check('syntax/%s' % sh.name, r.returncode == 0, r.stderr.decode()[-200:])
        r = subprocess.run([REAL_BUSYBOX, 'sh', '-n', str(sh)], capture_output=True)
        c.check('syntax-busybox/%s' % sh.name, r.returncode == 0, r.stderr.decode()[-200:])

    deleted = ['platform/android/' + 'legacy', 'platform/android/seed' + '-base.sh',
               'platform/android/pre-write-gate.sh', 'platform/android/reload.sh',
               'platform/android/health.sh']
    c.check('delete/old-files', all(not (ANDROID / p).exists() for p in deleted))
    hits = []
    for path in sorted(ANDROID.rglob('*')):
        if not path.is_file() or path.name == 'MANIFEST.sha256':
            continue
        rel = path.relative_to(ANDROID).as_posix()
        if rel.startswith('tests/'):
            continue
        try:
            text = path.read_text(errors='ignore')
        except OSError:
            continue
        for tok in OLD_TOKENS:
            if tok in text:
                hits.append('%s:%s' % (rel, tok))
    c.check('old-architecture-refs', not hits, str(hits[:8]))


def test_install_basic(c):
    before = tree_snapshot(c.root)
    r = c.install()
    c.check('install/exit', r.returncode == 0, r.stderr[-500:])
    c.check('install/engine', (c.prefix / 'core' / 'apply-v11.sh').is_file())
    c.check('install/contract', (c.prefix / 'contract' / 'lock.sh').is_file())
    c.check('install/hooks', (c.prefix / 'platform' / 'android' / 'v11-hooks.sh').is_file())
    iid = (c.state / 'install-id').read_text().strip()
    c.check('install/install-id', len(iid) == 32 and all(ch in '0123456789abcdef' for ch in iid))
    rows = manifest_rows(c)
    c.check('install/manifest-nonempty', len(rows) > 20)
    c.check('install/manifest-install-id', all(v[3] == iid for v in rows.values()))
    bad = [p for p, v in rows.items()
           if v[4] != 'package' or not v[5] or
           v[5] != '%d:%d' % (os.stat(p).st_dev, os.stat(p).st_ino)]
    c.check('install/manifest-identity', not bad, str(bad[:3]))
    base = c.state / 'base-config.json'
    c.check('install/base-created', base.is_file() and base.stat().st_mode & 0o777 == 0o600)
    doc = json.loads(base.read_text())
    ports = {i['tag']: i.get('listen') for i in doc['inbounds'] if isinstance(i, dict)}
    c.check('install/base-listen', ports.get('socks') == '127.0.0.1' and
            ports.get('transparent-v4') == '127.0.0.1' and
            ports.get('transparent-v6') == '::1', str(ports))
    c.check('install/sync-mode', (c.state / 'sync-mode').read_text().strip() in ('file', 'global'))
    params = (c.state / 'params').read_bytes()
    c.check('install/params-platform', b'platform=android\x00' in params)
    c.check('install/params-ports', b'health_port=%d\x00' % c.health_port in params)
    hook = c.sd / 'proxy-package.sh'
    c.check('install/hook', hook.is_file() and oct(hook.stat().st_mode & 0o777) == '0o755')
    c.check('install/hook-recorded', rows.get(str(hook), [None] * 5)[4] == 'package')
    c.check('install/no-xray-start', not (c.state / 'xray.stat').exists())
    c.check('install/no-generation', not any((c.state / 'generations').iterdir()))
    # A first install leaves no git of its own outside the fake root.
    after = tree_snapshot(c.root)
    c.check('install/only-inside-root', set(before) <= set(after))


def test_install_bundled(c):
    c._build_bundle(with_vendor=True)
    r = c.install_bundled()
    c.check('vendor/exit', r.returncode == 0, r.stderr[-500:])
    for name, mode in (('xray', 0o755), ('jq', 0o755)):
        p = c.bin / name
        c.check('vendor/%s' % name, p.is_file() and p.stat().st_mode & 0o777 == mode)
    c.check('vendor/geoip', (c.bin / 'geoip.dat').is_file())
    rows = manifest_rows(c)
    c.check('vendor/recorded', rows.get(str(c.bin / 'xray'), [None] * 5)[4] == 'package')


def test_apply_flow(c):
    r = c.install()
    c.check('flow/install', r.returncode == 0, r.stderr[-400:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('flow/apply-exit', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.check('flow/applied-output', 'apply-v11: applied' in r.stdout, r.stdout)
    applied = json.loads((c.state / 'applied.json').read_text())
    c.check('flow/result', applied.get('result') in ('applied', 'applied-degraded'), applied)
    gen = applied['gen']
    cfg = c.state / 'generations' / gen / 'config.json'
    meta = json.loads((c.state / 'generations' / gen / 'meta.json').read_text())
    c.check('flow/gen-config', cfg.is_file())
    c.check('flow/config-mode', stat.S_IMODE(cfg.stat().st_mode) == 0o400)
    c.check('flow/config-sha', hashlib.sha256(cfg.read_bytes()).hexdigest() ==
            meta['config_sha256'])
    st = c.xray_stat()
    c.check('flow/stat-config', st.get('config') == str(cfg), str(st))
    c.check('flow/stat-pid', st.get('pid', '').isdigit(), str(st))
    pid = int(st['pid'])
    cmdline = Path('/proc/%d/cmdline' % pid).read_bytes().split(b'\0')
    c.check('flow/cmdline-exact',
            cmdline[:4] == [str(c.bin / 'xray').encode(), b'run', b'-config', str(cfg).encode()],
            str(cmdline))
    targets = []
    try:
        targets = [os.readlink('/proc/%d/fd/%s' % (pid, fd))
                   for fd in os.listdir('/proc/%d/fd' % pid)]
    except OSError:
        pass
    c.check('flow/socket-owned', any(t.startswith('socket:[') for t in targets))

    # A guard tick is read-only on the package state: no new generation, no
    # stat change, no restart. The one thing it may (re)write is its own
    # sampling bookkeeping: state/health-external schedules the external probe
    # and state/guard-managed-sample counts the ticks between drift diagnostics.
    before = c.state_snapshot()
    pid_before = st['pid']
    g = c.guard()
    after = c.state_snapshot()
    c.check('flow/guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('flow/guard-readonly', before == after,
            str(sorted(set(before) ^ set(after))[:6]))
    c.check('flow/guard-same-pid', c.xray_stat().get('pid') == pid_before)

    # status sees the applied generation and a running process.
    s = subprocess.run(['sh', str(c.prefix / 'bin' / 'status.sh')],
                       capture_output=True, text=True, env=c.env())
    c.check('flow/status', s.returncode == 0 and 'xray=running' in s.stdout, s.stderr[-300:])
    c.check('flow/status-result', 'applied_result=applied' in s.stdout or
            'applied_result=applied-degraded' in s.stdout, s.stdout)


def test_dry_run(c):
    r = c.install()
    c.check('dry/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    out = c.root / 'candidate.json'
    r = c.apply(('--dry-run', '--out', str(out)))
    c.check('dry/exit', r.returncode == 0, (r.stdout + r.stderr)[-400:])
    c.check('dry/candidate', out.is_file() and
            any(i.get('tag') == 'pm-health-socks'
                for i in json.loads(out.read_text())['inbounds']))
    c.check('dry/no-applied', not (c.state / 'applied.json').exists())
    c.check('dry/no-generation', not any((c.state / 'generations').iterdir()))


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


# core/sample.sh's per-path network window is exercised for real: xray is a
# double that binds the port the rendered config names, curl is a double that
# sleeps and codes from a scenario file and records the --max-time it was
# given, and ss reports the real /proc listeners so port ownership is checked
# against a live process. No outbound socket is opened on the phone or here:
# only the answers are scripted, the probe lifecycle is the shipped one.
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


def budget_node(tag, address):
    return {
        'tag': tag, 'source_id': 's1', 'digest': '0' * 64, 'retained': True,
        'outbound': {'tag': tag, 'protocol': 'vless',
                     'settings': {'vnext': [{
                         'address': address, 'port': 443,
                         'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                    'encryption': 'none'}]}]},
                     'streamSettings': {'network': 'tcp'}},
    }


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


def run_sampler(root, env, sampler, shell=None, args=()):
    t0 = time.time()
    r = subprocess.run(
        list(shell or ['sh']) + [str(sampler), '--inbox', str(root / 'inbox'),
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
        [budget_node(('m%d' % i), '198.18.%d.%d' % (i // 200, i % 200 + 1))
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
    # identically on the phone and on the Linux device.
    blobs = [hashlib.sha256(p.read_bytes()).hexdigest()
             for p in (ANDROID / 'core' / 'sample.sh', COMMON / 'core' / 'sample.sh',
                       LINUX / 'core' / 'sample.sh')]
    c.check('budget/copies-identical', len(set(blobs)) == 1, blobs)
    sample = ANDROID / 'core' / 'sample.sh'

    # 1. A node that cannot be dialled ends in its own window: one request, no
    #    download, no country probe and no site attempt, still a measured row.
    root = c.root / 'unreachable'
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
                     {'default': {'rc': 7, 'delay': 0.05}},
                     {'PM_NODE_BUDGET': '20'})
    r, wall = run_sampler(root, env, sample)
    c.check('budget/dead-exit', r.returncode == 0, r.stderr[-300:])
    row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
                     {'default': SAMPLE_FAST}, {'PM_NODE_BUDGET': '20'})
    env['XRAY'] = '/bin/false'
    r, wall = run_sampler(root, env, sample)
    rowsdoc = json.loads((root / 'out' / 'measurements.json').read_text())
    c.check('budget/unmeasured-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/unmeasured-marked', rowsdoc[0]['measured'] is False, rowsdoc)
    plan = {'snapshot': sample_snapshot([budget_node('n0', '192.0.2.1')]),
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1'),
                            budget_node('n1', '192.0.2.2')],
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
    env = sample_lab(root, [budget_node('n%d' % i, '192.0.2.%d' % (i + 1))
                            for i in range(3)],
                     {'default': {'code': 200, 'delay': 9}},
                     {'PM_NODE_BUDGET': '4'})
    r, wall = run_sampler(root, env, sample)
    doc = json.loads((root / 'out' / 'measurements.json').read_text())
    c.check('budget/bounded-exit', r.returncode == 0, r.stderr[-300:])
    c.check('budget/bounded-wall', wall <= 3 * (4 + 2), wall)
    c.check('budget/bounded-rows',
            len(doc) == 3 and all(m['measured'] is True for m in doc), doc)

    # 8. The 256-candidate ceiling the window is sized for, checked against the
    #    packaged validator: 256 nodes validate, 257 do not.
    nodes = [budget_node('m%d' % i, '192.0.2.%d' % (i % 250 + 1))
             for i in range(256)]
    snap = c.root / 'snapshot-256.json'
    snap.write_text(json.dumps(sample_snapshot(nodes), separators=(',', ':')) + '\n')
    r = subprocess.run(
        ['sh', str(c.bundle / 'core' / 'validate.sh'), 'snapshot', str(snap)],
        capture_output=True, text=True)
    c.check('budget/schema-256', r.returncode == 0, (r.stdout + r.stderr)[-300:])
    nodes.append(budget_node('m256', '192.0.2.9'))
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
    env = sample_lab(root, [budget_node('n%d' % i, '192.0.2.%d' % (i + 1)) for i in range(4)],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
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
    env = sample_env(root, {'default': SAMPLE_FAST, 'rules': SAMPLE_ANSWERS}, {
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
        'V11_BUSYBOX_BIN': REAL_BUSYBOX, 'ANDROID_SH': 'sh',
        'V11_XRAY_BIN': env['XRAY'], 'V11_CURL_BIN': env['CURL'],
        'V11_SS_BIN': env['SS'],
        'SAMPLE_PORT_WINDOW_START': '18300', 'SAMPLE_PORT_WINDOW_END': '18340',
    })
    (root / 'state').mkdir(mode=0o700)
    out = root / 'hook-ranked.json'
    script = '. %s; platform_measure %s %s' % (
        shlex.quote(str(ANDROID / 'platform' / 'android' / 'v11-hooks.sh')),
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

    # 9. The phone runs the sampler under its own shell: the packaged busybox
    #    asks the same questions and gets the same row.
    bb = shutil.which('busybox') or REAL_BUSYBOX
    if bb and os.access(str(bb), os.X_OK):
        root = c.root / 'busybox'
        env = sample_lab(root, [budget_node('n0', '192.0.2.1')],
                         {'default': SAMPLE_FAST, 'rules': SAMPLE_ANSWERS},
                         {'PM_NODE_BUDGET': '20'})
        r, wall = run_sampler(root, env, sample, shell=[str(bb), 'sh'])
        row = json.loads((root / 'out' / 'measurements.json').read_text())[0]
        c.check('budget/busybox-exit', r.returncode == 0, r.stderr[-300:])
        c.check('budget/busybox-row',
                row['eligible'] is True and row['country'] == 'DE' and
                all(v is True for v in row['sites'].values()), row)
    else:
        print('    busybox not available: the packaged shell path is not covered')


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
    env = c.v11_env({
        'V11_XRAY_BIN': '/bin/false',
        'V11_CURL_BIN': '/bin/false',
        'V11_SS_BIN': '/bin/true',
        'SAMPLE_PORT_WINDOW_START': '18000',
        'SAMPLE_PORT_WINDOW_END': '30000',
    })
    script = '. %s; _v11_measure_fanout %s %s %s 0 4 %s %s' % (
        shlex.quote(str(c.bundle / 'platform' / 'android' / 'v11-hooks.sh')),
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
            'id': c.device, 'platform': 'android', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'h', 'port': 22,
                          'user': 'u', 'key': '/tmp/k', 'privilege': 'none'},
            'commands': {'apply': 'apply'},
            'paths': {'config': '/tmp/c', 'state': str(c.state),
                      'package': str(c.prefix), 'jq': str(REAL_JQ)},
            'health_port': c.health_port}]}, separators=(',', ':')) + '\n')
    narrowlog = c.root / 'sample-env-narrow.log'
    narrow_out = c.root / 'narrow-out.json'
    env2 = c.v11_env({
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
        shlex.quote(str(c.prefix / 'platform' / 'android' / 'v11-hooks.sh')),
        shlex.quote(str(work)), shlex.quote(str(narrow_out)))
    r = subprocess.run(['sh', '-c', script], env=env2, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, text=True, timeout=120)
    c.check('shard/narrow-ok', r.returncode == 0, r.stderr[-300:])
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
    # The controller's run.json ranks n2 first ...
    (src / 'run.json').write_text(json.dumps([
        {'tag': 'n2', 'eligible': True, 'score': 0.1, 'country': 'US', 'sites': {}},
        {'tag': 'n1', 'eligible': True, 'score': 0.9, 'country': 'US', 'sites': {}},
    ], separators=(',', ':')) + '\n')
    # ... while the device measures n1 as clearly better.
    c.measurements.write_text(json.dumps([
        {'tag': 'n1', 'eligible': True, 'rtt': 5.0, 'speed': 200.0,
         'reliability': 1.0, 'country': 'DE', 'sites': {}},
        {'tag': 'n2', 'eligible': True, 'rtt': 80.0, 'speed': 5.0,
         'reliability': 1.0, 'country': 'DE', 'sites': {}},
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
    c.check('measure/args-work', '--inbox ' in args and '/compare' in args, args)

    applied_before = (c.state / 'applied.json').read_bytes()
    stat_before = c.xray_stat()
    gens_before = sorted(p.name for p in (c.state / 'generations').iterdir())
    src = c.make_source(version=3)
    c.publish(src, att('android-measure-fail'))
    r = c.apply(env_extra={'V11_SAMPLE_FAIL': '1'})
    c.check('measure/fail-exit', r.returncode != 0, (r.stdout + r.stderr)[-500:])
    receipts = [json.loads(p.read_text())
                for p in (c.state / 'receipts').glob('*.json')]
    failed = [x for x in receipts if x.get('error') == 'measure-failed']
    c.check('measure/fail-receipt', len(failed) == 1 and failed[0]['result'] == 'failed',
           str(receipts))
    c.check('measure/fail-barrier',
           bool(failed) and (c.state / 'barriers' / failed[0]['attempt']).is_file())
    c.check('measure/fail-no-switch',
           (c.state / 'applied.json').read_bytes() == applied_before)
    c.check('measure/fail-service-kept', c.xray_stat() == stat_before,
           '%s vs %s' % (c.xray_stat(), stat_before))
    c.check('measure/fail-no-generation',
           sorted(p.name for p in (c.state / 'generations').iterdir()) == gens_before)



def test_verify_failure(c):
    r = c.install()
    c.check('vfail/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    # The fake Xray binds a different port than the config's health inbound, so
    # the listener-ownership proof must fail and the transaction must roll back.
    r = c.apply(env_extra={'FAKE_XRAY_PORT': str(free_port())})
    c.check('vfail/exit', r.returncode != 0, (r.stdout + r.stderr)[-500:])
    c.check('vfail/not-applied', not (c.state / 'applied.json').exists())
    receipts = list((c.state / 'receipts').glob('*.json'))
    c.check('vfail/receipt', len(receipts) == 1 and
            json.loads(receipts[0].read_text()).get('result') == 'failed')


def test_lock_concurrency(c):
    r = c.install()
    c.check('lock/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    fd = lock_hold(c)
    try:
        before = tree_snapshot(c.state)
        ra = c.apply()
        ri = c.install()
        ru = c.uninstall()
        after = tree_snapshot(c.state)
        c.check('lock/apply-busy', ra.returncode == 75, ra.stderr[-200:])
        c.check('lock/install-busy', ri.returncode != 0 and 'another' in ri.stderr,
                ri.stderr[-200:])
        c.check('lock/uninstall-busy', ru.returncode != 0 and 'another' in ru.stderr,
                ru.stderr[-200:])
        c.check('lock/no-state-change', before == after)
    finally:
        release(fd)


def test_uninstall_identity(c):
    r = c.install()
    c.check('un/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('un/apply', r.returncode == 0, (r.stdout + r.stderr)[-400:])
    pid = int(c.xray_stat()['pid'])
    rows = manifest_rows(c)
    package_paths = {p for p, v in rows.items()
                     if v[4] == 'package' and p != str(c.state / 'base-config.json')}
    u = c.uninstall()
    c.check('un/exit', u.returncode == 0, u.stderr[-500:])
    still = [p for p in package_paths if os.path.exists(p) or os.path.islink(p)]
    c.check('un/all-removed', not still, str(still[:5]))
    c.check('un/state-kept', (c.state / 'applied.json').exists() and
            (c.state / 'install-id').exists())
    c.check('un/base-kept', (c.state / 'base-config.json').is_file())
    c.check('un/manifest-removed', not (c.state / 'installed.manifest').exists())
    c.check('un/xray-stopped', not Path('/proc/%d' % pid).exists())
    c.check('un/config-kept', (c.prefix / 'config' / 'android.conf').exists())
    c.check('un/hook-removed', not (c.sd / 'proxy-package.sh').exists())


def test_uninstall_modified(c):
    r = c.install()
    c.check('umod/install', r.returncode == 0, r.stderr[-300:])
    victim = c.prefix / 'lib' / 'common.sh'
    victim.write_text(victim.read_text() + '\n# operator edit\n')
    u = c.uninstall()
    c.check('umod/exit', u.returncode == 5, u.stderr[-400:])
    c.check('umod/kept', victim.exists())
    c.check('umod/manifest-kept', (c.state / 'installed.manifest').exists())


def test_adopt_base(c):
    c.state.mkdir(parents=True, exist_ok=True)
    base = c.state / 'base-config.json'
    body = json.dumps({'log': {'loglevel': 'warning'},
                       'inbounds': [], 'outbounds': [], 'routing': {'rules': []}},
                      separators=(',', ':'))
    base.write_text(body)
    r = c.install()
    c.check('adopt/install-kept', r.returncode == 0, r.stderr[-300:])
    c.check('adopt/base-unchanged', base.read_text() == body)
    rows = manifest_rows(c)
    c.check('adopt/base-operator', rows.get(str(base), [None] * 5)[4] == 'operator')
    r = c.install(extra=('--adopt-base',))
    c.check('adopt/exit', r.returncode == 0, r.stderr[-300:])
    rows = manifest_rows(c)
    c.check('adopt/base-adopted', rows.get(str(base), [None] * 5)[4] == 'adopted')
    backups = list((c.state / 'adopt').glob('*/base.json'))
    c.check('adopt/backup', len(backups) == 1 and backups[0].read_text() == body)
    u = c.uninstall()
    c.check('adopt/uninstall-exit', u.returncode == 0, u.stderr[-300:])
    c.check('adopt/base-restored-kept', base.exists() and base.read_text() == body)


def test_no_base(c):
    r = c.install(extra=('--no-base',))
    c.check('nobase/exit', r.returncode == 0, r.stderr[-400:])
    c.check('nobase/absent', not (c.state / 'base-config.json').exists())
    c.check('nobase/message', 'not generated' in (r.stdout + r.stderr), r.stdout + r.stderr)
    c.check('nobase/manifest', (c.state / 'installed.manifest').is_file())
    # A later install without --no-base generates it on the same state.
    r = c.install()
    c.check('nobase/later', r.returncode == 0 and (c.state / 'base-config.json').is_file(),
            r.stderr[-300:])


def test_reinstall_idempotent(c):
    c.check('re/1', c.install().returncode == 0)
    c.check('re/2', c.install().returncode == 0)
    c.check('re/no-generation', not any((c.state / 'generations').iterdir()))


def test_upgrade(c):
    r = c.install()
    c.check('upg/install', r.returncode == 0, r.stderr[-300:])
    target = c.prefix / 'lib' / 'json.sh'
    (c.bundle / 'lib' / 'json.sh').write_text(target.read_text() + '\n# upgraded\n')
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('upg/exit', r.returncode == 0, r.stderr[-500:])
    c.check('upg/new-bytes', target.read_text().endswith('# upgraded\n'))
    rows = manifest_rows(c)
    c.check('upg/identity', rows[str(target)][5] ==
            '%d:%d' % (target.stat().st_dev, target.stat().st_ino))
    c.check('upg/version', (c.prefix / 'VERSION').read_text().strip() == '1.2.0')


def test_upgrade_remove_drift(c):
    """A drifted file that is removed no longer blocks the upgrade (path A').

    The CAS refuses "recorded but different"; a missing path is written from
    the bundle. State and device identity must survive untouched.
    """
    r = c.install()
    c.check('upgd/install', r.returncode == 0, r.stderr[-300:])
    victim = c.prefix / 'core' / 'sample.sh'
    original = victim.read_bytes()
    victim.write_text(original.decode() + '\n# local drift\n')
    before_state = (c.prefix / 'device-id').read_bytes()
    victim.unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('upgd/exit', r.returncode == 0, r.stderr[-400:])
    c.check('upgd/restored', victim.read_bytes() == original)
    c.check('upgd/state-kept', (c.prefix / 'device-id').read_bytes() == before_state)
    c.check('upgd/version', (c.prefix / 'VERSION').read_text().strip() == '1.2.0')


def test_upgrade_legacy_baseline(c):
    """Upgrade from a 1.1.1-shaped installation with the NEW bundle's upgrade
    entry: the legacy core/check-pools.sh and its row are removed, bundled
    docs/metadata follow the new bundle, and an old android.conf carrying the
    retired network-health keys keeps working."""
    old = c.bundle / 'core' / 'check-pools.sh'
    old.write_text('#!/system/bin/sh\n# legacy health helper\n')
    old.chmod(0o755)
    (c.bundle / 'VERSION').write_text('1.1.1\n')
    regen_manifest(c.bundle)
    c.conf.write_text(c.conf.read_text() +
                      'HEALTH_TIMEOUT=60\nAPPLY_SETTLE_SECONDS=10\n'
                      'HEALTH_EXTERNAL_EVERY=300\n')
    c.conf.chmod(0o600)
    r = c.install()
    c.check('leg/install', r.returncode == 0, r.stderr[-400:])
    old_conf = (c.prefix / 'config' / 'android.conf').read_bytes()
    installed = c.prefix / 'core' / 'check-pools.sh'
    c.check('leg/installed', installed.is_file())
    old.unlink()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    (c.bundle / 'docs' / 'README.md').write_text(
        (c.bundle / 'docs' / 'README.md').read_text() + '\n# 1.2.0 docs\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('leg/exit', r.returncode == 0, r.stderr[-500:])
    c.check('leg/removed', not installed.exists())
    c.check('leg/reported', 'removed obsolete payload core/check-pools.sh' in r.stderr,
            r.stderr[-500:])
    c.check('leg/no-row', str(installed) not in manifest_rows(c))
    c.check('leg/version', (c.prefix / 'VERSION').read_text().strip() == '1.2.0')
    c.check('leg/docs', (c.prefix / 'docs' / 'README.md').read_text().endswith('# 1.2.0 docs\n'))
    c.check('leg/manifest-synced',
            (c.prefix / 'MANIFEST.sha256').read_bytes() ==
            (c.bundle / 'MANIFEST.sha256').read_bytes())
    c.check('leg/conf-kept', (c.prefix / 'config' / 'android.conf').read_bytes() == old_conf)
    s = c.status()
    c.check('leg/status-old-conf', s.returncode == 0 and
            (('version=1.2.0' in s.stdout) or ('"version": "1.2.0"' in s.stdout)),
            (s.stdout + s.stderr)[-400:])


def test_upgrade_keeps_changed_obsolete(c):
    """A changed obsolete file is kept, reported and still recorded."""
    old = c.bundle / 'core' / 'check-pools.sh'
    old.write_text('#!/system/bin/sh\n# legacy health helper\n')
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
    """A failed upgrade restores the deleted obsolete file and the pre-upgrade
    record and leaves a rolled-back journal."""
    old = c.bundle / 'core' / 'check-pools.sh'
    old.write_text('#!/system/bin/sh\n# legacy health helper\n')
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
    c.check('rbo/row-restored', row is not None and
            row[0] == hashlib.sha256(installed.read_bytes()).hexdigest() and
            row[1] == '755' and row[3] ==
            (c.state / 'install-id').read_text().strip(), str(row))
    c.check('rbo/journal',
            json.loads((c.state / 'upgrade.json').read_text()).get('phase') == 'rolled-back')
    r = c.upgrade()
    c.check('rbo/retry', r.returncode == 0, r.stderr[-500:])
    c.check('rbo/retry-removed', not installed.exists())


def test_upgrade_rollback_unconfirmed(c):
    """Exit 3 keeps the backup and records and does not claim a restore."""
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


def test_upgrade_unrecorded_refused(c):
    """An identical but unrecorded target is never adopted by upgrade."""
    r = c.install()
    c.check('uur/install', r.returncode == 0, r.stderr[-300:])
    manifest = c.state / 'installed.manifest'
    rows = [line for line in manifest.read_text().splitlines()
            if line.split(' ')[2] != str(c.prefix / 'lib' / 'json.sh')]
    manifest.write_text('\n'.join(rows) + '\n')
    manifest.chmod(0o600)
    before = (c.prefix / 'VERSION').read_bytes()
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('uur/exit', r.returncode == 1, r.stderr[-400:])
    c.check('uur/message', 'refusing to overwrite an unrecorded path' in r.stderr,
            r.stderr[-400:])
    c.check('uur/untouched', (c.prefix / 'VERSION').read_bytes() == before)


def test_firewall_restart_gate(c):
    r = c.install()
    c.check('fwgate/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply(env_extra={'FAKE_FW_ENSURE_RC': '1'})
    c.check('fwgate/exit', r.returncode != 0, (r.stdout + r.stderr)[-600:])
    c.check('fwgate/no-applied', not (c.state / 'applied.json').exists())
    receipts = list((c.state / 'receipts').glob('*.json'))
    c.check('fwgate/receipt', len(receipts) == 1 and
            json.loads(receipts[0].read_text()).get('result') == 'failed',
            str(receipts))
    c.check('fwgate/no-xray-start', not (c.state / 'xray.stat').exists())
    c.check('fwgate/no-listener', not port_open(c.health_port))
    c.check('fwgate/ensure-called', len(c.fw_calls('ensure')) >= 1, c.fw_log())
    # One retry repairs a partially applied plane; a second failure stops here.
    c.check('fwgate/ensure-retried', len(c.fw_calls('ensure')) == 2, c.fw_log())
    c.check('fwgate/rules-not-torn', 'remove' not in ' '.join(c.fw_log()), c.fw_log())


def test_firewall_guard_repair(c):
    r = c.install()
    c.check('fwrep/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('fwrep/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.check('fwrep/plane-ok', c.fw_state() == 'FW ok', c.fw_state())
    c.set_fw_state('FW drift:out-jump')
    before = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('fwrep/guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('fwrep/guard-ok', 'guard:ok' in g.stdout, g.stdout)
    c.check('fwrep/status-ok', c.fw_state() == 'FW ok', c.fw_state())
    c.check('fwrep/ensure-once', len(c.fw_calls('ensure')) == before + 1, c.fw_log())
    c.check('fwrep/no-attention', not (c.state / 'attention').exists())


def test_firewall_guard_attention(c):
    r = c.install()
    c.check('fwatt/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('fwatt/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.set_fw_state('FW drift:route-4')
    g = c.guard(env_extra={'FAKE_FW_ENSURE_RC': '1'})
    c.check('fwatt/guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('fwatt/health-not-blocked', 'guard:ok' in g.stdout, g.stdout)
    att = c.state / 'attention'
    c.check('fwatt/attention', att.is_file() and
            'firewall-drift-unrepaired' in att.read_text(), att.read_text()[:300])
    c.check('fwatt/plane-unchanged', c.fw_state() == 'FW drift:route-4', c.fw_state())
    g2 = c.guard(env_extra={'FAKE_FW_ENSURE_RC': '1'})
    keys = [line.split('\t')[1] for line in att.read_text().splitlines() if '\t' in line]
    c.check('fwatt/dedup', keys.count('firewall-drift-unrepaired') == 1, str(keys))
    c.check('fwatt/second-tick-ok', g2.returncode == 0, g2.stderr[-300:])


def test_firewall_readonly(c):
    r = c.install()
    c.check('fwro/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('fwro/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.set_fw_state('FW drift:iprule-4')
    n_ensure = len(c.fw_calls('ensure'))
    s = c.status()
    c.check('fwro/status-exit', s.returncode == 0, s.stderr[-300:])
    c.check('fwro/status-sees-drift', 'firewall=drift' in s.stdout, s.stdout)
    c.check('fwro/status-no-ensure', len(c.fw_calls('ensure')) == n_ensure, c.fw_log())
    c.check('fwro/status-state-unchanged', c.fw_state() == 'FW drift:iprule-4')
    c.check('fwro/status-no-attention', not (c.state / 'attention').exists())
    # A bare run-generation hook (what a lock-free reader may call) never
    # repairs the plane.
    h = c.hook_call('platform_verify "$G"')
    c.check('fwro/verify', h.returncode == 0, (h.stdout + h.stderr)[-300:])
    c.check('fwro/verify-no-ensure', len(c.fw_calls('ensure')) == n_ensure, c.fw_log())


def test_firewall_idempotent(c):
    r = c.install()
    c.check('fwidem/install', r.returncode == 0, r.stderr[-300:])
    src = c.make_source()
    c.publish(src)
    r = c.apply()
    c.check('fwidem/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.set_fw_state('FW drift:pre-tcp')
    g1 = c.guard()
    c.check('fwidem/first-repairs', g1.returncode == 0 and c.fw_state() == 'FW ok',
            c.fw_state())
    n = len(c.fw_calls('ensure'))
    g2 = c.guard()
    g3 = c.guard()
    c.check('fwidem/steady', g2.returncode == 0 and g3.returncode == 0,
            (g2.stderr + g3.stderr)[-300:])
    # A healthy plane is verified with status only: no rebuild is requested.
    c.check('fwidem/no-rebuild', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('fwidem/status-called', len(c.fw_calls('status')) >= 3, c.fw_log())


def test_guard_repair(c):
    """A dead generation is restarted by the guard tick, in-lock, without any
    change to active/applied and without writing a receipt."""
    r = c.install()
    c.check('grepair/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('grepair/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    applied_before = json.loads((c.state / 'applied.json').read_text())
    receipts_before = sorted(p.name for p in (c.state / 'receipts').glob('*'))
    old = c.xray_stat()
    c.check('grepair/pid', old.get('pid', '').isdigit(), str(old))
    pid = int(old['pid'])
    os.kill(pid, 9)
    c.check('grepair/dead', c.wait_gone(pid), 'process did not exit')
    v = c.hook_call('platform_verify "$G"')
    c.check('grepair/verify-fails-first', v.returncode != 0, v.stderr[-200:])

    g = c.guard()
    c.check('grepair/guard-exit', g.returncode == 0, (g.stdout + g.stderr)[-400:])
    new = c.xray_stat()
    c.check('grepair/restarted', new.get('pid', '').isdigit() and int(new['pid']) != pid, str(new))
    c.check('grepair/port', port_open(c.health_port))
    v = c.hook_call('platform_verify "$G"')
    c.check('grepair/verify-passes-after', v.returncode == 0, v.stderr[-200:])
    c.check('grepair/applied-unchanged',
            json.loads((c.state / 'applied.json').read_text()) == applied_before)
    c.check('grepair/no-receipts',
            sorted(p.name for p in (c.state / 'receipts').glob('*')) == receipts_before,
            str(sorted(p.name for p in (c.state / 'receipts').glob('*'))))
    c.check('grepair/no-attention', not c.attention_keys(), str(c.attention_keys()))
    log = c.state / 'guard-repair.log'
    c.check('grepair/log', log.is_file() and 'repaired' in log.read_text(), 'no repair log')


def test_guard_repair_guards(c):
    """The repair path is inert when there is nothing to prove, frozen, busy or
    in the middle of a transaction scene."""
    r = c.install()
    c.check('grg/install', r.returncode == 0, r.stderr[-400:])
    # No active generation: nothing to repair, nothing started.
    p = c.repair()
    c.check('grg/no-active', p.returncode == 0 and 'guard-repair:no-active' in p.stdout, p.stdout)
    c.check('grg/no-active-stat', not (c.state / 'xray.stat').exists())

    c.publish(c.make_source())
    r = c.apply()
    c.check('grg/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    pid = int(c.xray_stat()['pid'])

    # Frozen: the engine refuses with 10 before anything is read or written.
    (c.state / 'freeze').write_text('operator\n')
    frozen = tree_snapshot(c.state)
    p = c.repair()
    c.check('grg/frozen-exit', p.returncode == 10, p.stdout + p.stderr)
    c.check('grg/frozen-no-write', tree_snapshot(c.state) == frozen)
    c.check('grg/frozen-pid', int(c.xray_stat()['pid']) == pid)
    (c.state / 'freeze').unlink()

    # Busy: a live holder of apply.lock makes the repair skip (75).
    fd = lock_hold(c)
    try:
        p = c.repair()
        c.check('grg/busy-exit', p.returncode == 75, p.stdout + p.stderr)
        c.check('grg/busy-pid', int(c.xray_stat()['pid']) == pid)
    finally:
        release(fd)

    # Unprovable lock: 76, nothing restarted.
    p = c.repair(env_extra={'PM_LOCK_FORCE_IMPL': 'none'})
    c.check('grg/no-lock-76', p.returncode == 76, p.stdout + p.stderr)
    c.check('grg/no-lock-pid', int(c.xray_stat()['pid']) == pid)

    # A pending scene belongs to reconcile: the guard must not restart over it.
    os.kill(pid, 9)
    c.check('grg/killed', c.wait_gone(pid))
    (c.state / 'pending.json').write_text('{"schema":1}\n')
    stat_before = (c.state / 'xray.stat').read_text()
    p = c.repair()
    c.check('grg/pending-skip', p.returncode == 0 and 'skipped:pending.json' in p.stdout, p.stdout)
    c.check('grg/pending-no-restart',
            (c.state / 'xray.stat').read_text() == stat_before and
            not port_open(c.health_port))
    c.check('grg/pending-no-attention', not c.attention_keys(), str(c.attention_keys()))
    (c.state / 'pending.json').unlink()

    # Without the pending scene the same dead generation is repaired.
    p = c.repair()
    c.check('grg/repaired', p.returncode == 0 and 'guard-repair:repaired' in p.stdout, p.stdout)
    c.check('grg/repaired-running', port_open(c.health_port))


def test_guard_inbox(c):
    """Android has no apply timer, so the guard tick is the inbox poller: it
    applies one committed bundle on a clean scene, skips while a live
    transaction holds the lock, never touches an empty inbox, and records a
    failed apply as one attention key instead of retrying in a loop."""
    r = c.install()
    c.check('ginbox/install', r.returncode == 0, r.stderr[-400:])

    # An empty inbox leaves the tick read-only: no claim, no generation.
    g = c.guard()
    c.check('ginbox/idle-exit', g.returncode == 0, (g.stdout + g.stderr)[-300:])
    c.check('ginbox/idle-no-active', 'guard:no-active' in g.stdout, g.stdout)
    c.check('ginbox/idle-no-applied', not (c.state / 'applied.json').exists())
    c.check('ginbox/idle-inbox-empty', not list(c.inbox.glob('bundle-*')))

    # A committed bundle with the lock held by a live transaction: skip (75),
    # leave the bundle exactly where the controller put it.
    attempt = c.publish(c.make_source())
    bundle_dir = c.inbox / ('bundle-%s-%s' % (c.snapshot_id, attempt))
    fd = lock_hold(c)
    try:
        g = c.guard()
    finally:
        release(fd)
    c.check('ginbox/busy-exit', g.returncode == 75, (g.stdout + g.stderr)[-300:])
    c.check('ginbox/busy-no-applied', not (c.state / 'applied.json').exists())
    c.check('ginbox/busy-bundle-kept', bundle_dir.is_dir(), str(list(c.inbox.iterdir())))

    # The next clean tick claims and applies it, writing the attempt receipt.
    g = c.guard()
    c.check('ginbox/apply-exit', g.returncode == 0, (g.stdout + g.stderr)[-600:])
    c.check('ginbox/applied-output', 'apply-v11: applied' in g.stdout, g.stdout)
    applied = json.loads((c.state / 'applied.json').read_text())
    c.check('ginbox/applied-result',
            applied.get('result') in ('applied', 'applied-degraded'), applied)
    c.check('ginbox/applied-attempt', applied.get('attempt') == attempt, applied)
    receipt = c.state / 'receipts' / (attempt + '.json')
    c.check('ginbox/receipt', receipt.is_file(),
            str(sorted(p.name for p in (c.state / 'receipts').glob('*'))))
    c.check('ginbox/receipt-result', json.loads(receipt.read_text()).get('result') == 'applied')
    c.check('ginbox/xray', c.xray_stat().get('pid', '').isdigit(), str(c.xray_stat()))
    c.check('ginbox/bundle-consumed', not bundle_dir.exists(), str(list(c.inbox.iterdir())))

    # An open transaction scene belongs to reconcile: the tick observes but
    # never claims a second bundle over it.
    attempt_p = c.publish(c.make_source(version=4), attempt=att('ginbox-pending'))
    bundle_p = c.inbox / ('bundle-%s-%s' % (c.snapshot_id, attempt_p))
    (c.state / 'pending.json').write_text(_scene(attempt_p))
    g = c.guard()
    c.check('ginbox/pending-exit', g.returncode == 0, (g.stdout + g.stderr)[-300:])
    c.check('ginbox/pending-not-claimed',
            bundle_p.is_dir() and not (c.state / 'receipts' / (attempt_p + '.json')).exists())
    (c.state / 'pending.json').unlink()

    # A frozen device is read-only: no apply, the observation reports 10.
    (c.state / 'freeze').write_text('operator\n')
    g = c.guard()
    c.check('ginbox/freeze-exit', g.returncode == 10, (g.stdout + g.stderr)[-300:])
    c.check('ginbox/freeze-not-claimed',
            bundle_p.is_dir() and not (c.state / 'receipts' / (attempt_p + '.json')).exists())
    (c.state / 'freeze').unlink()
    bundle_p.rename(bundle_p.parent / ('skipped-' + bundle_p.name))  # drop from the scene

    # A bundle that fails verification leaves one attention key; the failure
    # lives in the receipt, and a later tick does not repeat it.
    gen_before = json.loads((c.state / 'applied.json').read_text())
    pid_before = c.xray_stat().get('pid')
    bad_attempt = c.publish(c.make_source(version=5), attempt=att('ginbox-bad'))
    bad_dir = c.inbox / ('bundle-%s-%s' % (c.snapshot_id, bad_attempt))
    snap = bad_dir / 'snapshot.json'
    snap.write_text(snap.read_text() + ' ')
    g = c.guard()
    c.check('ginbox/fail-exit', g.returncode == 0, (g.stdout + g.stderr)[-400:])
    keys = c.attention_keys()
    c.check('ginbox/fail-attention', keys.count('inbox-apply-failed') == 1, str(keys))
    freceipt = c.state / 'receipts' / (bad_attempt + '.json')
    c.check('ginbox/fail-receipt',
            freceipt.is_file() and json.loads(freceipt.read_text()).get('result') == 'failed',
            str(sorted(p.name for p in (c.state / 'receipts').glob('*'))))
    c.check('ginbox/fail-applied-unchanged',
            json.loads((c.state / 'applied.json').read_text()) == gen_before)
    c.check('ginbox/fail-pid', c.xray_stat().get('pid') == pid_before)
    before = c.state_snapshot()
    g = c.guard()
    c.check('ginbox/fail-no-repeat',
            g.returncode == 0 and c.attention_keys() == keys, str(c.attention_keys()))
    c.check('ginbox/fail-readonly-after', c.state_snapshot() == before)


def test_firewall_baseline(c):
    """The baseline export is read-only and its diff is exact."""
    r = c.install()
    c.check('base/install', r.returncode == 0, r.stderr[-500:])
    path = c.state / 'firewall-baseline.json'
    c.check('base/captured', path.is_file() and stat.S_IMODE(path.stat().st_mode) == 0o600)
    doc = json.loads(path.read_text())
    names = [p['name'] for p in doc['probes']]
    c.check('base/probes', 'v4/iptables/mangle/PH_BG_OUT' in names and
            'v4/ip/rule' in names and 'v6/ip/rule' in names, str(names))
    c.check('base/counts', doc['counts'].get('v4/iptables/mangle/PH_BG_OUT', 0) >= 2,
            str(doc['counts']))
    c.check('base/rules', doc['rules']['v4'] and 'fwmark' in doc['rules']['v4'][0], str(doc['rules']))
    c.check('base/sysctl', doc['sysctl'] == {'route_localnet': '1', 'accept_local': '1'},
            str(doc['sysctl']))
    c.check('base/exempt', '10335' in doc['exempt']['uids'] and
            '127.0.0.0/8' in doc['exempt']['dests'], str(doc['exempt']))
    before = tree_snapshot(c.state)

    ok = c.baseline('--check', str(path))
    c.check('base/check-identical', ok.returncode == 0 and 'identical' in ok.stdout, ok.stdout + ok.stderr)
    c.check('base/check-readonly', tree_snapshot(c.state) == before)

    # One extra rule on OUTPUT is drift, reported by path.
    c.fw_variant('extra')
    drift = c.baseline('--check', str(path))
    c.check('base/check-drift', drift.returncode == 1 and 'drift' in drift.stdout, drift.stdout)
    c.check('base/drift-path', 'v4/iptables/mangle/OUTPUT' in drift.stdout, drift.stdout)

    live = c.root / 'live.json'
    cap = c.baseline('capture', str(live))
    c.check('base/capture-live', cap.returncode == 0 and live.is_file(), cap.stdout + cap.stderr)
    d = c.baseline('--diff', str(path), str(live))
    c.check('base/diff-drift', d.returncode == 1, d.stdout)
    c.check('base/diff-lines', '- ' in d.stdout and '+ ' in d.stdout, d.stdout)
    c.check('base/capture-ignores-time', 'captured_at' not in d.stdout, d.stdout)
    c.fw_variant(None)
    clean = c.root / 'clean.json'
    c.check('base/capture-clean', c.baseline('capture', str(clean)).returncode == 0)
    same = c.baseline('--diff', str(path), str(clean))
    c.check('base/diff-same', same.returncode == 0 and 'identical' in same.stdout, same.stdout)
    c.check('base/missing-check', c.baseline('--check', str(c.root / 'nope.json')).returncode == 1)


def test_firewall_baseline_gate(c):
    """Takeover is refused when the live rules no longer match the baseline."""
    r = c.install()
    c.check('gate/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('gate/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    pid = int(c.xray_stat()['pid'])

    # Matching baseline: restart through the hook works.
    ok = c.hook_call('platform_restart "$G"')
    c.check('gate/restart-ok', ok.returncode == 0, ok.stderr[-300:])
    pid2 = int(c.xray_stat()['pid'])
    c.check('gate/restart-new-pid', pid2 != pid)

    # Drift: the takeover is refused before any rule or process is touched.
    ensure_before = len(c.fw_calls('ensure'))
    c.fw_variant('extra')
    bad = c.hook_call('platform_restart "$G"')
    c.check('gate/drift-refused', bad.returncode != 0, bad.stdout + bad.stderr)
    c.check('gate/drift-attention', 'firewall-baseline-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('gate/drift-no-restart', int(c.xray_stat()['pid']) == pid2)
    c.check('gate/drift-ensure-not-called', len(c.fw_calls('ensure')) == ensure_before)
    c.fw_variant(None)

    # No baseline at all: fail closed, and there is no configuration opt-out -
    # FW_BASELINE_REQUIRED=no is still parsed but no longer relaxes the gate.
    base = c.state / 'firewall-baseline.json'
    saved = base.read_bytes()
    base.unlink()
    miss = c.hook_call('platform_restart "$G"')
    c.check('gate/missing-refused', miss.returncode != 0, miss.stdout + miss.stderr)
    c.check('gate/missing-attention', 'firewall-baseline-missing' in c.attention_keys(),
            str(c.attention_keys()))
    n = len(c.fw_calls('ensure'))
    optout = c.hook_call('platform_restart "$G"',
                         env_extra={'FW_BASELINE_REQUIRED': 'no'})
    c.check('gate/opt-out-refused', optout.returncode != 0, optout.stdout + optout.stderr)
    c.check('gate/opt-out-attention', 'firewall-baseline-missing' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('gate/opt-out-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('gate/opt-out-no-restart', int(c.xray_stat()['pid']) == pid2)
    c.check('gate/opt-out-no-rule-write', not c.rule_writes(), c.rule_writes())
    base.write_bytes(saved)

    # Once the package owns the plane the baseline no longer gates, but the
    # marker and the owned objects do: a validated marker starts, and an owned
    # drift is refused by the very same gate restart uses. A change outside the
    # owned objects (a rule another tool added to OUTPUT) no longer refuses the
    # switch; it is only logged.
    c.plane_marker()
    owned = c.hook_call('platform_restart "$G"')
    c.check('gate/owned-restart', owned.returncode == 0, owned.stderr[-300:])
    pid3 = int(c.xray_stat()['pid'])
    c.check('gate/owned-new-pid', pid3 != pid2)

    c.fw_variant('extra')
    n = len(c.fw_calls('ensure'))
    outside = c.hook_call('platform_restart "$G"')
    c.check('gate/outside-allowed', outside.returncode == 0,
            outside.stdout + outside.stderr)
    pid4 = int(c.xray_stat()['pid'])
    c.check('gate/outside-new-pid', pid4 != pid3)
    c.check('gate/outside-no-owned-drift',
            'firewall-owned-drift' not in c.attention_keys(),
            str(c.attention_keys()))
    c.check('gate/outside-logged',
            any('outside the managed chains' in line for line in c.pkg_fw_log()),
            str(c.pkg_fw_log()[-3:]))
    c.check('gate/outside-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.fw_variant(None)

    # A change inside an owned object is drift: refuse, touch nothing.
    c.fw_variant('managed')
    n = len(c.fw_calls('ensure'))
    drifted = c.hook_call('platform_restart "$G"')
    c.check('gate/owned-drift-refused', drifted.returncode != 0,
            drifted.stdout + drifted.stderr)
    c.check('gate/owned-drift-attention',
            'firewall-owned-drift' in c.attention_keys(), str(c.attention_keys()))
    c.check('gate/owned-drift-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('gate/owned-drift-no-restart', int(c.xray_stat()['pid']) == pid4)
    c.check('gate/owned-drift-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.fw_variant(None)


def test_gray_install(c):
    """A gray install is a package on disk: no hook, no firewall, no process."""
    gray = c.root / 'gray'
    hook_before = sorted(p.name for p in c.sd.iterdir())
    fw_before = list(c.fw_log())
    before_state = c.state.exists()
    r = c.install(extra=['--gray', '--prefix', str(gray)])
    c.check('gray/exit', r.returncode == 0, r.stderr[-600:])
    c.check('gray/result-line', 'gray result:' in r.stdout and 'hooks=none' in r.stdout, r.stdout)
    c.check('gray/payload', (gray / 'bin' / 'install.sh').is_file() and
            (gray / 'core' / 'apply-v11.sh').is_file())
    c.check('gray/install-id', (gray / 'state' / 'install-id').is_file())
    c.check('gray/base', (gray / 'state' / 'base-config.json').is_file() and
            stat.S_IMODE((gray / 'state' / 'base-config.json').stat().st_mode) == 0o600)
    c.check('gray/manifest', (gray / 'state' / 'installed.manifest').is_file())
    conf = (gray / 'config' / 'android.conf').read_text()
    c.check('gray/config-rebased', ('PREFIX=%s\n' % gray) in conf and
            ('STATE_DIR=%s/state\n' % gray) in conf, conf[:400])
    c.check('gray/no-hook', sorted(p.name for p in c.sd.iterdir()) == hook_before)
    c.check('gray/no-firewall', c.fw_log() == fw_before, str(c.fw_log()))
    c.check('gray/no-baseline', not (gray / 'state' / 'firewall-baseline.json').exists())
    c.check('gray/no-xray', not (gray / 'state' / 'xray.stat').exists() and
            not any((gray / 'state' / 'generations').iterdir()))
    c.check('gray/configured-prefix-untouched', c.state.exists() == before_state)
    # The generated base config passes xray -test with the configured binary.
    t = subprocess.run([str(c.bin / 'xray'), 'run', '-test', '-config',
                        str(gray / 'state' / 'base-config.json')], capture_output=True)
    c.check('gray/xray-test', t.returncode == 0, str(t.returncode))
    u = subprocess.run(['sh', str(gray / 'bin' / 'uninstall.sh')],
                       capture_output=True, text=True, env=c.env())
    c.check('gray/uninstall', u.returncode == 0, (u.stdout + u.stderr)[-400:])
    c.check('gray/uninstall-removed', not (gray / 'bin' / 'install.sh').exists() and
            not (gray / 'state' / 'installed.manifest').exists())
    c.check('gray/uninstall-keeps-state', (gray / 'state' / 'install-id').is_file())


def test_gray_install_bundled(c):
    c._build_bundle(with_vendor=True)
    gray = c.root / 'gray'
    r = c.install_bundled(['--gray', '--prefix', str(gray)])
    c.check('grayb/exit', r.returncode == 0, r.stderr[-600:])
    c.check('grayb/binaries', (gray / 'bin' / 'xray').is_file() and (gray / 'bin' / 'jq').is_file() and
            (gray / 'bin' / 'geoip.dat').is_file())
    # The configured device binaries were not replaced by the gray install.
    c.check('grayb/device-binary-untouched',
            hashlib.sha256((c.bin / 'xray').read_bytes()).hexdigest() ==
            hashlib.sha256(c.xray.read_bytes()).hexdigest())
    c.check('grayb/base', (gray / 'state' / 'base-config.json').is_file())
    conf = (gray / 'config' / 'android.conf').read_text()
    c.check('grayb/config-binary', ('XRAY_BIN=%s/bin/xray\n' % gray) in conf, conf[:500])
    t = subprocess.run([str(gray / 'bin' / 'xray'), 'run', '-test', '-config',
                        str(gray / 'state' / 'base-config.json')], capture_output=True)
    c.check('grayb/xray-test', t.returncode == 0, str(t.returncode))
    c.check('grayb/no-hook', not (c.sd / 'proxy-package.sh').exists())
    u = subprocess.run(['sh', str(gray / 'bin' / 'uninstall.sh')],
                       capture_output=True, text=True, env=c.env())
    c.check('grayb/uninstall', u.returncode == 0, (u.stdout + u.stderr)[-400:])
    c.check('grayb/uninstall-binary', not (gray / 'bin' / 'xray').exists())


def shell_quote(text):
    """Quote one value for /bin/sh (the sandbox paths contain no quotes)."""
    return "'" + str(text).replace("'", "'\\''") + "'"


LOCK_SH = '/bin/sh' if os.path.exists('/bin/sh') else 'sh'


def lock_snippet(c, snippet, env_extra=None):
    """Run a snippet with the bundle's contract/lock.sh sourced.

    The parent shell is pinned instead of taken from PATH: the suite itself may
    be started under a close-on-exec shell (that is the case this file tests),
    and the "descriptors are inherited" side has to be observed on a normal one.
    """
    e = c.env(env_extra)
    return subprocess.run([LOCK_SH, '-c',
                           '. %s; %s' % (c.bundle / 'contract' / 'lock.sh', snippet)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=e, text=True, timeout=120)


def test_lock_shell_capability(c):
    """On Android, "flock cannot be proven" is a property of the
    *shell*, not of the filesystem. mksh (the phone's /system/bin/sh) marks
    every descriptor it opens FD_CLOEXEC, so the flock child got EBADF; BusyBox
    ash passes them through unchanged. The contract has to prove that property,
    refuse with 76 when it is missing, and let the entry point re-execute itself
    under the configured BusyBox shell when one exists."""
    c.state.mkdir(parents=True)
    lock = c.state / 'apply.lock'
    lock.write_text('')
    lock.chmod(0o600)
    # A "shell" whose child cannot see descriptor 8 is exactly what mksh does to
    # a redirection; the detector must answer "not inherited" for it.
    dropping = c.root / 'drop-fd-sh'
    dropping.write_text('#!/bin/sh\nexec 8<&-\nexec /bin/sh "$@"\n')
    dropping.chmod(0o755)

    r = lock_snippet(c, 'pm_lock_fd_inherit; echo inherit=$?')
    c.check('shell/inherit-detected', 'inherit=0' in r.stdout, r.stdout + r.stderr)
    r = lock_snippet(c, 'PM_LOCK_PROBE_SH=%s; export PM_LOCK_PROBE_SH; '
                        'pm_lock_fd_inherit; echo cloexec=$?' % shell_quote(str(dropping)))
    c.check('shell/cloexec-detected', 'cloexec=1' in r.stdout, r.stdout + r.stderr)

    # The forced verdict is a test-only hook: without PM_LOCK_TESTING=1 an
    # exported PM_LOCK_FD_INHERIT is ignored and the real probe answers.
    r = lock_snippet(c, 'PM_LOCK_FD_INHERIT=no; export PM_LOCK_FD_INHERIT; '
                        'pm_lock_fd_inherit; echo ignored=$?')
    c.check('shell/hook-ignored-without-testing', 'ignored=0' in r.stdout,
            r.stdout + r.stderr)
    r = lock_snippet(c, 'PM_LOCK_TESTING=1; PM_LOCK_FD_INHERIT=no; '
                        'export PM_LOCK_TESTING PM_LOCK_FD_INHERIT; '
                        'pm_lock_fd_inherit; echo honoured=$?')
    c.check('shell/hook-honoured-when-testing', 'honoured=1' in r.stdout,
            r.stdout + r.stderr)

    # A shell that hides descriptors can never prove (or take) the lock: both
    # entry points answer 76, and neither runs the command.
    marker = c.root / 'ran'
    r = lock_snippet(c, 'PM_LOCK_TESTING=1; PM_LOCK_FD_INHERIT=no; '
                        'export PM_LOCK_TESTING PM_LOCK_FD_INHERIT; '
                        'pm_lock_capability %s; echo cap=$?; '
                        'pm_lock_run %s sh -c "echo ran > %s"; echo run=$?'
                        % (shell_quote(str(c.state)), shell_quote(str(lock)),
                           shell_quote(str(marker))))
    c.check('shell/capability-76', 'cap=76' in r.stdout, r.stdout + r.stderr)
    c.check('shell/run-76', 'run=76' in r.stdout, r.stdout + r.stderr)
    c.check('shell/nothing-ran', not marker.exists())

    # Already re-executed once and still unusable: refuse instead of looping.
    r = lock_snippet(c, 'PM_LOCK_TESTING=1; PM_LOCK_FD_INHERIT=no; PM_LOCK_SHELL=busybox; '
                        'BUSYBOX_BIN=%s; export PM_LOCK_TESTING PM_LOCK_FD_INHERIT '
                        'PM_LOCK_SHELL BUSYBOX_BIN; '
                        'pm_lock_shell_init; echo init=$?' % shell_quote(REAL_BUSYBOX))
    c.check('shell/init-refuses-loop', 'init=1' in r.stdout, r.stdout + r.stderr)

    # The whole entry point: a shell proven close-on-exec makes install.sh
    # re-execute itself under BUSYBOX_BIN's sh, and the install then succeeds.
    # Before the re-exec the lock was impossible, so this is the regression.
    # (PM_LOCK_SHELL=busybox is the exported loop guard of an entry point that
    # already re-executed once: it must refuse, not loop. The proof comes from
    # PM_LOCK_PROBE_SH, never from the test-only PM_LOCK_FD_INHERIT hook, which
    # a production entry point unsets.)
    before = tree_snapshot(c.root)
    r = c.install(env_extra={'PM_LOCK_SHELL': 'busybox',
                             'PM_LOCK_PROBE_SH': str(dropping)})
    c.check('shell/install-fail-closed', r.returncode == 76 and
            'flock cannot be proven' in r.stderr, r.stderr[-400:])
    c.check('shell/fail-closed-no-write', tree_snapshot(c.root) == before,
            'a refused install changed the file tree')
    # A production entry point unsets the test hook, so the same variable that
    # the contract would honour under PM_LOCK_TESTING=1 changes nothing here.
    r = c.install(env_extra={'PM_LOCK_FD_INHERIT': 'no'})
    c.check('shell/re-exec-install', r.returncode == 0, r.stderr[-400:])
    c.check('shell/re-exec-installed', (c.state / 'install-id').is_file())


def test_lock_shell_refusal_76(c):
    """The re-exec target is proven *before* the exec, and every
    failure is the contract's 76 with no transaction write. A shell that cannot
    hand its descriptor over must never be papered over."""
    r = c.install()
    c.check('ref76/install', r.returncode == 0, r.stderr[-400:])
    lock = c.state / 'apply.lock'
    lock.write_text('')
    lock.chmod(0o600)
    dropping = c.root / 'drop-fd-sh'
    dropping.write_text('#!/bin/sh\nexec 8<&-\nexec /bin/sh "$@"\n')
    dropping.chmod(0o755)
    drop_q = shell_quote(str(dropping))
    # A PATH with nothing but the shell's own helper: no `busybox` to find.
    nobb = c.root / 'nobb'
    nobb.mkdir()
    (nobb / 'dirname').symlink_to('/usr/bin/dirname')

    # ---- unit level: every unusable BusyBox answers 1 (the caller's 76) ----
    noexec = c.root / 'noexec-bb'
    noexec.write_text('#!/bin/sh\nexit 0\n')
    noexec.chmod(0o600)
    nosh = c.root / 'nosh-bb'
    nosh.write_text('#!/bin/sh\ncase $1 in --list) printf "flock\\ncat\\n" ;; '
                    'sh) shift; exec /bin/sh "$@" ;; esac\nexit 0\n')
    nosh.chmod(0o755)
    deadsh = c.root / 'deadsh-bb'
    deadsh.write_text('#!/bin/sh\ncase $1 in --list) printf "flock\\nsh\\n" ;; '
                      'sh) exit 1 ;; esac\nexit 0\n')
    deadsh.chmod(0o755)

    unit_env = 'PM_LOCK_TESTING=1; PM_LOCK_FD_INHERIT=no; PM_LOCK_PROBE_SH=%s; ' \
               'export PM_LOCK_TESTING PM_LOCK_FD_INHERIT PM_LOCK_PROBE_SH; ' % drop_q
    for label, body in (
            ('no-busybox', 'PATH=%s; export PATH; unset BUSYBOX_BIN PM_BUSYBOX; '
                           % shell_quote(str(nobb))),
            ('not-executable', 'BUSYBOX_BIN=%s; export BUSYBOX_BIN; PATH=%s; export PATH; '
                               % (shell_quote(str(noexec)), shell_quote(str(nobb)))),
            ('no-sh-applet', 'BUSYBOX_BIN=%s; export BUSYBOX_BIN; '
                             % shell_quote(str(nosh))),
            ('sh-cannot-run', 'BUSYBOX_BIN=%s; export BUSYBOX_BIN; '
                              % shell_quote(str(deadsh)))):
        r = lock_snippet(c, unit_env + body + 'pm_lock_shell_init; echo init=$?')
        c.check('ref76/unit-%s' % label, 'init=1' in r.stdout, r.stdout + r.stderr)

    # ---- the re-exec itself: $0, the arguments and the environment survive ----
    marker = c.root / 'marker.sh'
    marker.write_text('#!/bin/sh\n'
                      'printf "marker-argv:%s\\n" "$(tr "\\0" " " < /proc/$$/cmdline)"\n'
                      'printf "marker-args:%s\\n" "$*"\n'
                      'printf "marker-env:%s\\n" "${PM_MARK:-unset}"\n'
                      'printf "marker-fd-inherit:%s\\n" "${PM_LOCK_FD_INHERIT:-unset}"\n')
    marker.chmod(0o755)
    r = lock_snippet(c, unit_env + 'PKG_SELF=%s; PM_MARK=carried; '
                      'export PKG_SELF PM_MARK; '
                      'pm_lock_shell_init one two; echo not-executed'
                      % shell_quote(str(marker)))
    c.check('ref76/exec-rc', r.returncode == 0, r.stderr[-300:])
    c.check('ref76/exec-argv', 'busybox' in r.stdout and 'marker.sh' in r.stdout,
            r.stdout)
    c.check('ref76/exec-args', 'marker-args:one two' in r.stdout, r.stdout)
    c.check('ref76/exec-env', 'marker-env:carried' in r.stdout, r.stdout)
    c.check('ref76/exec-drops-hook', 'marker-fd-inherit:unset' in r.stdout, r.stdout)
    c.check('ref76/exec-no-return', 'not-executed' not in r.stdout, r.stdout)

    # ---- end to end: 76, a diagnostic, and nothing written ----
    before = tree_snapshot(c.root)
    for label, extra in (
            ('no-busybox', {'PATH': str(nobb), 'PM_LOCK_PROBE_SH': str(dropping)}),
            ('no-sh-applet', {'BUSYBOX_BIN': str(nosh),
                              'PM_LOCK_PROBE_SH': str(dropping)}),
            ('not-executable', {'BUSYBOX_BIN': str(noexec), 'PATH': str(nobb),
                                'PM_LOCK_PROBE_SH': str(dropping)}),
            ('re-entered', {'PM_LOCK_SHELL': 'busybox',
                            'PM_LOCK_PROBE_SH': str(dropping)})):
        r = c.install(shell='/bin/sh', env_extra=extra)
        c.check('ref76/install-%s-76' % label, r.returncode == 76, r.stderr[-400:])
        c.check('ref76/install-%s-message' % label,
                'flock cannot be proven' in r.stderr, r.stderr[-400:])
        c.check('ref76/install-%s-no-write' % label,
                tree_snapshot(c.root) == before, 'a refused install wrote')
    # Same for upgrade and uninstall: 76 before anything is read or replaced.
    r = c.upgrade(env_extra={'PM_LOCK_SHELL': 'busybox',
                             'PM_LOCK_PROBE_SH': str(dropping)})
    c.check('ref76/upgrade-76', r.returncode == 76, r.stderr[-400:])
    r = c.uninstall(env_extra={'PM_LOCK_SHELL': 'busybox',
                               'PM_LOCK_PROBE_SH': str(dropping)})
    c.check('ref76/uninstall-76', r.returncode == 76, r.stderr[-400:])
    c.check('ref76/no-write', tree_snapshot(c.root) == before,
            'a refused transaction wrote')

    # ---- status stays read-only and reports unknown instead of refusing ----
    # (The recorded firewall double appends to its own log, so the comparison
    # is over the installed prefix: nothing the package owns may change.)
    before_status = tree_snapshot(c.prefix)
    s = c.status(env_extra={'PM_LOCK_SHELL': 'busybox',
                            'PM_LOCK_PROBE_SH': str(dropping)})
    c.check('ref76/status-exit', s.returncode == 0, s.stderr[-300:])
    c.check('ref76/status-unknown', 'apply_lock=unknown' in s.stdout, s.stdout)
    c.check('ref76/status-no-write', tree_snapshot(c.prefix) == before_status,
            'status wrote something')


def test_lock_capability_prewrite(c):
    """The lock capability is proved before the first write.

    PM_LOCK_FORCE_IMPL=none removes every usable flock implementation: the
    capability probe answers 76 while the shell is perfectly usable, so this is
    the capability failure itself, not the descriptor re-exec. Install has to
    refuse with 76 while the tree is still untouched: no state directory, no
    sync-mode, no payload - the old code created all three and only then ran the
    proof (and reported 1 through die, not 76)."""
    env = {'PM_LOCK_FORCE_IMPL': 'none'}

    # A fresh device: the proof runs on STATE's nearest existing ancestor.
    before = tree_snapshot(c.root)
    r = c.install(env_extra=env)
    c.check('cap-pre/install-76', r.returncode == 76, r.stdout + r.stderr)
    c.check('cap-pre/install-message',
            'flock cannot be proven' in r.stderr, r.stderr[-400:])
    c.check('cap-pre/install-no-write', tree_snapshot(c.root) == before,
            'a refused install wrote before the capability proof')
    c.check('cap-pre/install-no-state', not c.state.exists())
    c.check('cap-pre/install-no-prefix', not c.prefix.exists())

    # An installed tree: the proof now runs on STATE itself and still refuses
    # before anything is replaced, so the whole tree stays byte-identical.
    r = c.install()
    c.check('cap-pre/base-install', r.returncode == 0, r.stderr[-400:])
    before = tree_snapshot(c.root)
    r = c.install(env_extra=env)
    c.check('cap-pre/reinstall-76', r.returncode == 76, r.stdout + r.stderr)
    c.check('cap-pre/reinstall-message',
            'flock cannot be proven' in r.stderr, r.stderr[-400:])
    c.check('cap-pre/reinstall-no-write', tree_snapshot(c.root) == before,
            'a refused reinstall changed the installed tree')


def test_lock_shell_mksh(c):
    """The phone's shell is mksh, so this case is mandatory: a host without an
    mksh fails the suite instead of skipping it (set V11_MKSH=/path/to/mksh for
    a binary that is not on PATH). It runs the real shell: install must succeed
    (the lock is impossible without the re-exec) and the lock must still
    exclude an outside holder."""
    mksh = os.environ.get('V11_MKSH') or shutil.which('mksh')
    if not mksh or not os.access(str(mksh), os.X_OK):
        c.check('mksh/available', False,
                'no mksh found: install mksh or set V11_MKSH=/path/to/mksh '
                '(this case must not be skipped)')
        return
    mksh = str(mksh)
    print('    mksh: %s' % mksh)
    n = [0]

    def check(label, cond, detail=''):
        n[0] += 1
        c.check(label, cond, detail)

    # The premise: this shell really does hide an ``exec`` descriptor from a
    # child, which is what makes the re-exec necessary at all.
    probe = subprocess.run([mksh, '-c', 'exec 8</dev/null; '
                                       'sh -c "test -e /proc/self/fd/8"'],
                           capture_output=True, text=True)
    check('mksh/hides-descriptor', probe.returncode != 0, probe.stderr[-300:])
    r = c.install(shell=mksh)
    check('mksh/install', r.returncode == 0, r.stderr[-500:])
    check('mksh/installed', (c.state / 'install-id').is_file())
    fd = lock_hold(c)
    try:
        ri = c.install(shell=mksh)
    finally:
        release(fd)
    check('mksh/lock-exclusive', ri.returncode != 0 and 'another' in ri.stderr,
          ri.stderr[-300:])
    print('    mksh assertions: %d' % n[0])


def test_default_config_preflight(c):
    """The shipped config/android.conf.example has to pass the installer's own
    preconditions: syntax, known keys, every path absolute and inside
    PHONE_ROOT, so a fresh device works with exactly the documented defaults."""
    example = (ANDROID / 'config' / 'android.conf.example').read_text()
    overrides = {
        'PHONE_ROOT': str(c.root),
        'PREFIX': str(c.prefix),
        'STATE_DIR': str(c.state),
        'INBOX_DIR': str(c.inbox),
        'LOG_DIR': str(c.log),
        'XRAY_BIN': str(c.bin / 'xray'),
        'JQ_BIN': str(c.bin / 'jq'),
        'BUSYBOX_BIN': REAL_BUSYBOX,
        'SYSTEM_BIN': str(c.sys),
        'SERVICE_D_DIR': str(c.sd),
        'SSHD_BIN': '/bin/false',
        'SSHD_CONFIG': str(c.root / 'sshd_config'),
        'SSHD_LIB': str(c.root),
    }
    lines = []
    seen = set()
    for line in example.splitlines():
        key = line.split('=', 1)[0]
        if '=' in line and not line.startswith('#') and key in overrides:
            lines.append('%s=%s' % (key, overrides[key]))
            seen.add(key)
        else:
            lines.append(line)
    c.check('example/all-paths-rebound', seen == set(overrides), sorted(set(overrides) - seen))
    # The shipped defaults must not carry one device's assumptions: application
    # uids belong to the operator's device, and the sshd metadata must stay the
    # documented neutral placeholders.
    for forbidden in ('10335', '10109'):
        c.check('example/no-%s' % forbidden, forbidden not in example,
                'device-specific value in the example: %s' % forbidden)
    exempt = [line for line in example.splitlines() if line.startswith('EXEMPT_UIDS=')]
    c.check('example/exempt-uids-system-only', exempt == ['EXEMPT_UIDS=0-9999'], exempt)
    placeholders = {'SSHD_BIN': '/data/adb/ssh/bin/sshd',
                    'SSHD_CONFIG': '/data/adb/ssh/sshd_config',
                    'SSHD_LIB': '/data/adb/ssh/lib'}
    for key, want in placeholders.items():
        vals = [line.split('=', 1)[1] for line in example.splitlines()
                if line.startswith(key + '=')]
        c.check('example/%s-placeholder' % key.lower(), vals == [want], vals)
    conf = c.root / 'example.conf'
    conf.write_text('\n'.join(lines) + '\n')
    conf.chmod(0o600)
    r = c.install(conf=conf)
    c.check('example/install', r.returncode == 0, r.stderr[-500:])
    c.check('example/prefix-inside-root',
            str(c.prefix).startswith(str(c.root) + '/') and (c.prefix / 'VERSION').is_file())
    c.check('example/state-inside-root', (c.state / 'install-id').is_file())

def test_firewall_ensure_gate(c):
    """An open transaction scene blocks every path that can run `ensure`; only
    the transaction that owns the scene may touch the plane."""
    r = c.install()
    c.check('esg/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('esg/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    pid = int(c.xray_stat()['pid'])
    scene = json.dumps({'schema': 1, 'attempt': att('scene'), 'stage': 'prepared'}) + '\n'
    for obj, label in (('pending.json', 'pending'), ('claim.json', 'claim')):
        (c.state / obj).write_text(scene)
        c.set_fw_state('FW drift:out-jump')
        n = len(c.fw_calls('ensure'))
        g = c.guard()
        c.check('esg/%s-guard-exit' % label, g.returncode == 0, g.stderr[-300:])
        c.check('esg/%s-no-ensure' % label, len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('esg/%s-attention' % label,
                'firewall-transaction-open' in c.attention_keys(), str(c.attention_keys()))
        c.check('esg/%s-plane-kept' % label, c.fw_state() == 'FW drift:out-jump')
        h = c.hook_call('platform_restart "$G"')
        c.check('esg/%s-restart-refused' % label, h.returncode != 0, h.stdout + h.stderr)
        c.check('esg/%s-restart-no-ensure' % label, len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('esg/%s-no-restart' % label, int(c.xray_stat()['pid']) == pid)
        (c.state / obj).unlink()
    # The same drift is repaired once the scene is gone.
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('esg/repaired', c.fw_state() == 'FW ok' and
            len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('esg/repaired-exit', g.returncode == 0, g.stderr[-300:])


def test_firewall_baseline_probe_failure(c):
    """A failed tool read fails the capture instead of being recorded as
    'absent'; a chain that really is missing is still recorded."""
    c.fw_variant('broken')
    r = c.install()
    c.check('pbf/install-refused', r.returncode != 0, (r.stdout + r.stderr)[-400:])
    c.check('pbf/install-no-baseline', not (c.state / 'firewall-baseline.json').exists())
    c.fw_variant(None)
    r = c.install()
    c.check('pbf/install', r.returncode == 0, r.stderr[-400:])
    path = c.state / 'firewall-baseline.json'
    c.publish(c.make_source())
    r = c.apply()
    c.check('pbf/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])

    c.fw_variant('broken')
    chk = c.baseline('--check', str(path))
    c.check('pbf/check-exit', chk.returncode == 2,
            '%s %s %s' % (chk.returncode, chk.stdout, chk.stderr))
    c.check('pbf/check-message', 'cannot capture' in chk.stdout, chk.stdout)
    live = c.root / 'live.json'
    cap = c.baseline('capture', str(live))
    c.check('pbf/capture-fails', cap.returncode != 0 and not live.exists(),
            cap.stdout + cap.stderr)
    n = len(c.fw_calls('ensure'))
    h = c.hook_call('platform_restart "$G"')
    c.check('pbf/restart-refused', h.returncode != 0, h.stdout + h.stderr)
    c.check('pbf/attention', 'firewall-probe-failed' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('pbf/no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.fw_variant(None)
    ok = c.baseline('--check', str(path))
    c.check('pbf/recovered', ok.returncode == 0 and 'identical' in ok.stdout, ok.stdout)

    # The one non-zero exit that is a fact: the chain is simply not there.
    c.fw_variant('nonat')
    live2 = c.root / 'live2.json'
    cap = c.baseline('capture', str(live2))
    c.check('pbf/absent-capture', cap.returncode == 0, cap.stdout + cap.stderr)
    doc = json.loads(live2.read_text())
    by = {p['name']: p for p in doc['probes']}
    nat = by.get('v4/iptables/nat/PH_BG_NAT', {})
    c.check('pbf/absent-recorded',
            nat.get('present') is False and nat.get('absent') is True and nat.get('rc') != 0,
            str(nat))
    c.check('pbf/absent-counted', doc['counts'].get('v4/iptables/nat/PH_BG_NAT') == 0,
            str(doc['counts'].get('v4/iptables/nat/PH_BG_NAT')))
    c.fw_variant(None)


def test_firewall_baseline_jump_parse(c):
    """A jump rule whose target cannot be read fails the whole capture.

    A line carrying -j/-g/--jump/--goto that is dropped in silence would leave
    the nested chains that rule reaches unmeasured, and the resulting baseline
    would "match" a plane nobody fully read. A legal line without a jump stays
    ignored, so the strictness must not spill over into ordinary rules."""
    bad = (
        ('empty-target', '-A PH_BG_OUT -p tcp -j ""'),
        ('missing-arg', '-A PH_BG_OUT -p tcp -j'),
        ('long-missing-arg', '-A PH_BG_OUT -p tcp --jump'),
        ('goto-missing-arg', '-A PH_BG_OUT -p tcp -g'),
        ('quoted-target', '-A PH_BG_OUT -p tcp --jump "PH_BG X1"'),
        ('unknown-token', '-A PH_BG_OUT -p tcp -jump PH_BG_X1'),
        ('attached-value', '-A PH_BG_OUT -p tcp --jump=PH_BG_X1'),
        ('two-targets', '-A PH_BG_OUT -p tcp -j PH_BG_X1 -g PH_BG_X2'),
    )
    c.fw_variant('badjump')
    for label, line in bad:
        (c.root / 'badjump.line').write_text(line + '\n')
        out = c.root / ('bad-%s.json' % label)
        cap = c.baseline('capture', str(out))
        c.check('bjp/%s-exit' % label, cap.returncode != 0,
                '%s %s' % (cap.returncode, cap.stdout + cap.stderr))
        c.check('bjp/%s-no-artifact' % label, not out.exists(), str(out))

    # The same failure at install time: no takeover baseline is recorded, so a
    # later gate cannot "match" a half-read plane.
    (c.root / 'badjump.line').write_text('-A PH_BG_OUT -p tcp -j\n')
    r = c.install()
    c.check('bjp/install-refused', r.returncode != 0, (r.stdout + r.stderr)[-500:])
    c.check('bjp/install-no-baseline',
            not (c.state / 'firewall-baseline.json').exists())

    c.fw_variant(None)
    (c.root / 'badjump.line').unlink()
    r = c.install()
    c.check('bjp/install', r.returncode == 0, r.stderr[-500:])
    path = c.state / 'firewall-baseline.json'
    chk = c.baseline('--check', str(path))
    c.check('bjp/check-clean', chk.returncode == 0 and 'identical' in chk.stdout,
            '%s %s' % (chk.returncode, chk.stdout))
    c.publish(c.make_source())
    r = c.apply()
    c.check('bjp/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])

    # The gate: a plane it cannot read is a refusal, and nothing is touched.
    pid = int(c.xray_stat()['pid'])
    n = len(c.fw_calls('ensure'))
    writes = c.rule_writes()
    plane_state = c.fw_state()
    c.fw_variant('badjump')
    (c.root / 'badjump.line').write_text('-A PH_BG_OUT -p tcp -j ""\n')
    chk = c.baseline('--check', str(path))
    c.check('bjp/check-exit', chk.returncode == 2,
            '%s %s' % (chk.returncode, chk.stdout + chk.stderr))
    c.check('bjp/check-message', 'cannot capture' in chk.stdout, chk.stdout)
    h = c.hook_call('platform_restart "$G"')
    c.check('bjp/restart-refused', h.returncode != 0, h.stdout + h.stderr)
    c.check('bjp/attention', 'firewall-probe-failed' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('bjp/no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('bjp/no-rule-write', c.rule_writes() == writes and not writes,
            c.fw_log())
    c.check('bjp/plane-kept', c.fw_state() == plane_state, c.fw_state())
    c.check('bjp/no-restart', int(c.xray_stat()['pid']) == pid)

    c.fw_variant(None)
    ok = c.baseline('--check', str(path))
    c.check('bjp/recovered', ok.returncode == 0 and 'identical' in ok.stdout,
            '%s %s' % (ok.returncode, ok.stdout))


def test_firewall_baseline_jump_quoting(c):
    """A jump target is read from the rule as written, not from a quote-stripped
    copy of it.

    Stripping quotes first turns `-j "" ACCEPT` into `-j ACCEPT` and
    `-j "PH_BG X1"` into `-j PH_BG`, so the walk would silently follow a chain
    the device never referenced (or, for the empty target, a builtin that looks
    perfectly legal). The tokenizer must therefore be quote-aware in both
    directions: a quoted target fails the capture, while a comment that merely
    contains `-j` text is data and must not fail it - nor be mistaken for a
    jump."""
    r = c.install()
    c.check('bjq/install', r.returncode == 0, r.stderr[-500:])
    c.check('bjq/baseline', (c.state / 'firewall-baseline.json').is_file())
    c.publish(c.make_source())
    r = c.apply()
    c.check('bjq/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])

    pid = int(c.xray_stat()['pid'])
    n = len(c.fw_calls('ensure'))
    writes = c.rule_writes()
    plane_state = c.fw_state()
    c.fw_variant('badjump')

    bad = (
        # The quote-stripping regression: empty quoted target followed by a
        # real builtin name used to read as `-j ACCEPT`.
        ('empty-then-builtin', '-A PH_BG_OUT -p tcp -j "" ACCEPT'),
        ('empty-long-then-builtin', '-A PH_BG_OUT -p tcp --jump "" ACCEPT'),
        # A quoted target with a space used to read as its first word.
        ('quoted-space', '-A PH_BG_OUT -p tcp -j "PH_BG X1"'),
        ('quoted-space-then-name', '-A PH_BG_OUT -p tcp -j "PH_BG X1" PH_BG_X1'),
        ('quoted-space-goto', '-A PH_BG_OUT -p tcp -g "PH_BG X1"'),
        ('quoted-space-long', '-A PH_BG_OUT -p tcp --jump "PH_BG X1"'),
        # A target may not start with `-`, quoted or not.
        ('dash-target', '-A PH_BG_OUT -p tcp -j -X1'),
        ('dash-target-quoted', '-A PH_BG_OUT -p tcp -j "-X1"'),
        # An unterminated quote cannot be tokenised reliably at all.
        ('unterminated-quote',
         '-A PH_BG_OUT -m comment --comment "see -j PH_BG_X1'),
        # A trailing backslash leaves the tokeniser in an escape state.
        ('trailing-backslash',
         '-A PH_BG_OUT -p tcp -j PH_BG_X1 \\'),
    )
    for label, line in bad:
        (c.root / 'badjump.line').write_text(line + '\n')
        out = c.root / ('quote-%s.json' % label)
        cap = c.baseline('capture', str(out))
        c.check('bjq/%s-exit' % label, cap.returncode != 0,
                '%s %s' % (cap.returncode, cap.stdout + cap.stderr))
        c.check('bjq/%s-no-artifact' % label, not out.exists(), str(out))

    # The gate sees the same failure: a plane it cannot read refuses the
    # takeover, and nothing on the device moves.
    (c.root / 'badjump.line').write_text('-A PH_BG_OUT -p tcp -j "" ACCEPT\n')
    chk = c.baseline('--check', str(c.state / 'firewall-baseline.json'))
    c.check('bjq/check-exit', chk.returncode == 2,
            '%s %s %s' % (chk.returncode, chk.stdout, chk.stderr))
    c.check('bjq/check-message', 'cannot capture' in chk.stdout, chk.stdout)
    h = c.hook_call('platform_restart "$G"')
    c.check('bjq/restart-refused', h.returncode != 0, h.stdout + h.stderr)
    c.check('bjq/attention', 'firewall-probe-failed' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('bjq/no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('bjq/no-rule-write', c.rule_writes() == writes and not writes,
            c.fw_log())
    c.check('bjq/plane-kept', c.fw_state() == plane_state, c.fw_state())
    c.check('bjq/no-restart', int(c.xray_stat()['pid']) == pid)

    good = (
        # A quoted comment that mentions a jump keyword is a value, not a rule.
        ('comment-mentions-jump',
         '-A PH_BG_OUT -m comment --comment "see -j PH_BG_X1"'),
        ('comment-mentions-goto',
         '-A PH_BG_OUT -m comment --comment "jump via -g PH_BG_X1"'),
        # Ordinary rules without a jump stay legal.
        ('plain-rule', '-A PH_BG_OUT -p tcp --dport 443 -m comment --comment "no jump here"'),
        # A quoting comment next to a real jump must not hide the target.
        ('comment-and-jump',
         '-A PH_BG_OUT -m comment --comment "a -j b" -j PH_BG_EXTRA'),
    )
    for label, line in good:
        (c.root / 'badjump.line').write_text(line + '\n')
        out = c.root / ('ok-%s.json' % label)
        cap = c.baseline('capture', str(out))
        c.check('bjq/%s-ok' % label, cap.returncode == 0,
                '%s %s' % (cap.returncode, cap.stdout + cap.stderr))
        c.check('bjq/%s-artifact' % label, out.is_file(), str(out))
        if out.is_file():
            doc = json.loads(out.read_text())
            by = {p['name']: p for p in doc['probes']}
            lines = by.get('v4/iptables/mangle/PH_BG_OUT', {}).get('lines', [])
            c.check('bjq/%s-line-kept' % label, line in lines, str(lines))
            if label == 'comment-and-jump':
                # The jump that follows the comment is still followed.
                c.check('bjq/%s-walked' % label,
                        'v4/iptables/mangle/PH_BG_EXTRA' in by, str(sorted(by)))
        c.check('bjq/%s-no-ensure' % label, len(c.fw_calls('ensure')) == n,
                c.fw_log())
        c.check('bjq/%s-no-rule-write' % label, c.rule_writes() == writes,
                c.fw_log())
        c.check('bjq/%s-no-restart' % label,
                int(c.xray_stat()['pid']) == pid)

    c.fw_variant(None)
    (c.root / 'badjump.line').unlink()
    ok = c.baseline('--check', str(c.state / 'firewall-baseline.json'))
    c.check('bjq/recovered', ok.returncode == 0 and 'identical' in ok.stdout,
            '%s %s' % (ok.returncode, ok.stdout))


def test_firewall_baseline_coverage(c):
    """Every PH_BG_* chain an entry chain jumps to is captured, including ones
    this package does not build itself."""
    r = c.install()
    c.check('cov/install', r.returncode == 0, r.stderr[-400:])
    path = c.state / 'firewall-baseline.json'
    names = [p['name'] for p in json.loads(path.read_text())['probes']]
    c.check('cov/default-no-foreign', 'v4/iptables/mangle/PH_BG_EXTRA' not in names,
            str(names))
    c.check('cov/managed-probed',
            'v4/iptables/mangle/PH_BG_OUT' in names and
            'v4/iptables/nat/PH_BG_NAT' in names, str(names))
    c.fw_variant('chain')
    live = c.root / 'live.json'
    cap = c.baseline('capture', str(live))
    c.check('cov/capture', cap.returncode == 0, cap.stdout + cap.stderr)
    doc = json.loads(live.read_text())
    by = {p['name']: p for p in doc['probes']}
    c.check('cov/referenced-probed', 'v4/iptables/mangle/PH_BG_EXTRA' in by,
            str(sorted(by)))
    c.check('cov/referenced-lines',
            any('TPROXY' in line for line in by.get('v4/iptables/mangle/PH_BG_EXTRA',
                                                   {}).get('lines', [])),
            str(by.get('v4/iptables/mangle/PH_BG_EXTRA')))
    d = c.baseline('--diff', str(path), str(live))
    c.check('cov/drift-seen', d.returncode == 1, d.stdout)
    # The entry chain is outside the chains this package builds, and the
    # classification names it even though the raw diff is index-based.
    cls = c.baseline('--check-managed', str(path))
    c.check('cov/classified-outside', cls.returncode == 1 and
            'v4/iptables/mangle/OUTPUT' in cls.stdout, cls.stdout + cls.stderr)
    c.fw_variant(None)


def test_firewall_plane_marker(c):
    """Only drift inside the chains this package builds may be repaired; the
    marker's digests are what makes that judgement possible."""
    r = c.install()
    c.check('pmk/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('pmk/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()

    # A tick against a plane that still matches its build: no repair, no note.
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('pmk/clean-exit', g.returncode == 0, g.stderr[-300:])
    c.check('pmk/clean-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())

    # Managed-chain drift: the recorded plane says the chains are ours to fix.
    c.set_fw_state('FW drift:out-uid-0')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('pmk/managed-guard', g.returncode == 0, g.stderr[-300:])
    c.check('pmk/managed-repaired', c.fw_state() == 'FW ok', c.fw_state())
    c.check('pmk/managed-ensure', len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('pmk/managed-no-attention', not c.attention_keys(), str(c.attention_keys()))

    # A rule another tool added to the entry chain is outside the owned
    # objects: our jump is still the first rule, so the repair goes ahead.
    c.fw_variant('extra')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('pmk/extra-guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('pmk/extra-repairs', c.fw_state() == 'FW ok' and
            len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('pmk/extra-no-owned-drift',
            'firewall-owned-drift' not in c.attention_keys(),
            str(c.attention_keys()))
    c.fw_variant(None)

    # A rule placed *before* our jump moves the jump out of position: that is
    # an owned drift (the capture path is no longer provable) and is refused.
    c.fw_variant('entrydupe')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('pmk/dupe-guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('pmk/dupe-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('pmk/dupe-attention', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('pmk/dupe-plane-kept', c.fw_state() == 'FW drift:out-jump')
    c.fw_variant(None)

    # `status` cannot see an extra rule outside the managed chains, so the
    # comparison runs on every tick, not only when status reports drift.
    c.fw_variant('extra')
    c.set_fw_state('FW ok')
    before = len([l for l in c.pkg_fw_log() if 'outside the managed chains' in l])
    n = len(c.fw_calls('ensure'))
    c.guard()
    after = len([l for l in c.pkg_fw_log() if 'outside the managed chains' in l])
    c.check('pmk/compares-every-tick', after == before + 1, str(c.pkg_fw_log()[-3:]))
    c.check('pmk/ok-status-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.fw_variant(None)

    # A change inside an owned chain is owned drift: it is refused, because a
    # plane someone edited is not the plane the marker recorded. Rolling that
    # back is a normal transaction's job, not `ensure`'s.
    c.fw_variant('managed')
    c.set_fw_state('FW drift:out-tcp-mark')
    n = len(c.fw_calls('ensure'))
    c.guard()
    c.check('pmk/inside-refused', c.fw_state() == 'FW drift:out-tcp-mark' and
            len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('pmk/inside-attention', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.fw_variant(None)

    # The two sysctls are owned objects: a changed value is refused, because
    # the capture path depends on it. `--check-managed` still classifies it as
    # outside the managed chains; only the owned view decides.
    (c.root / 'sysctl.variant').write_text('0\n')
    c.set_fw_state('FW drift:route-localnet')
    cls = c.baseline('--check-managed', str(c.state / 'firewall-plane-baseline.json'))
    c.check('pmk/sysctl-classified-outside', cls.returncode == 1 and 'sysctl' in cls.stdout,
            cls.stdout + cls.stderr)
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('pmk/sysctl-guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('pmk/sysctl-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('pmk/sysctl-plane-kept', c.fw_state() == 'FW drift:route-localnet', c.fw_state())
    (c.root / 'sysctl.variant').unlink()

    # An ip rule added by someone else is shared state outside the plane: it is
    # logged, not a refusal. Our own 9000 rule is untouched, so `ensure` may
    # still run.
    (c.root / 'ip.variant').write_text('extra\n')
    c.set_fw_state('FW drift:iprule-4')
    n = len(c.fw_calls('ensure'))
    c.guard()
    c.check('pmk/iprule-repairs', c.fw_state() == 'FW ok' and
            len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    before = len([l for l in c.pkg_fw_log() if 'outside the managed chains' in l])
    c.check('pmk/iprule-logged', before >= 1, str(c.pkg_fw_log()[-3:]))
    (c.root / 'ip.variant').unlink()

    # The reference must still hash to what the marker recorded.
    ref = c.state / 'firewall-plane-baseline.json'
    saved = ref.read_bytes()
    ref.write_bytes(saved + b' ')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    c.guard()
    c.check('pmk/tampered-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('pmk/tampered-attention',
            'firewall-plane-reference-changed' in c.attention_keys(),
            str(c.attention_keys()))
    ref.write_bytes(saved)

    # A marker without the build digests proves nothing.
    marker = c.state / 'firewall-plane'
    saved_marker = marker.read_bytes()
    marker.write_text('schema=1\nplane=PH_BG_OUT\nbuilt=now\n')
    n = len(c.fw_calls('ensure'))
    c.guard()
    c.check('pmk/unverified-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('pmk/unverified-attention',
            'firewall-plane-unverified' in c.attention_keys(), str(c.attention_keys()))
    marker.write_bytes(saved_marker)


def _scene(attempt):
    obj = {'schema': 1, 'stage': 'prepared'}
    if attempt is not None:
        obj['attempt'] = attempt
    return json.dumps(obj) + '\n'


def test_firewall_scene_ownership(c):
    """Every open scene object has to name this run's attempt: one foreign
    object behind our own is enough to freeze the plane."""
    r = c.install()
    c.check('scene/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('scene/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()
    pid = int(c.xray_stat()['pid'])
    mine = att('mine')
    theirs = att('theirs')
    cases = [
        ('both-foreign', {'pending.json': theirs, 'claim.json': theirs}),
        ('own-then-foreign', {'pending.json': mine, 'claim.json': theirs}),
        ('foreign-then-own', {'pending.json': theirs, 'claim.json': mine}),
        ('claim-only-foreign', {'claim.json': theirs}),
        ('no-attempt', {'pending.json': None}),
    ]
    for label, objs in cases:
        for name, value in objs.items():
            (c.state / name).write_text(_scene(value))
        c.set_fw_state('FW drift:out-jump')
        n = len(c.fw_calls('ensure'))
        g = c.guard(env_extra={'V11_TXN_ATTEMPT': mine})
        c.check('scene/%s-guard-exit' % label, g.returncode == 0, g.stderr[-300:])
        c.check('scene/%s-no-ensure' % label, len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('scene/%s-attention' % label,
                'firewall-transaction-open' in c.attention_keys(),
                str(c.attention_keys()))
        h = c.hook_call('platform_restart "$G"', env_extra={'V11_TXN_ATTEMPT': mine})
        c.check('scene/%s-restart-refused' % label, h.returncode != 0,
                h.stdout + h.stderr)
        c.check('scene/%s-restart-no-ensure' % label,
                len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('scene/%s-no-restart' % label, int(c.xray_stat()['pid']) == pid)
        c.check('scene/%s-plane-kept' % label, c.fw_state() == 'FW drift:out-jump')
        c.check('scene/%s-no-rule-write' % label, not c.rule_writes(), c.rule_writes())
        for name in objs:
            (c.state / name).unlink()

    # Both objects naming this run's attempt pass the scene gate and the drift
    # is repaired: the refusals above are about ownership, not a blanket stop.
    (c.state / 'pending.json').write_text(_scene(mine))
    (c.state / 'claim.json').write_text(_scene(mine))
    n = len(c.fw_calls('ensure'))
    g = c.guard(env_extra={'V11_TXN_ATTEMPT': mine})
    c.check('scene/owned-guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('scene/owned-repairs', len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('scene/owned-plane-ok', c.fw_state() == 'FW ok', c.fw_state())
    (c.state / 'pending.json').unlink()
    (c.state / 'claim.json').unlink()


def test_firewall_marker_contract(c):
    """The marker is re-validated in full by every ensure path: schema, the
    three digests, the capture and the baseline they name, and the managed-chain
    digest recomputed from that capture."""
    r = c.install()
    c.check('mkc/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('mkc/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    ref = c.plane_marker()
    pid = int(c.xray_stat()['pid'])
    good = c.plane_fields()
    c.check('mkc/schema', good.get('schema') == '2', str(good))
    c.check('mkc/digests',
            all(len(good.get(k, '')) == 64 for k in
                ('baseline_sha256', 'plane_sha256', 'chains_sha256')), str(good))

    tamper = [
        ('schema-1', {'schema': '1'}, 'firewall-plane-unverified'),
        ('schema-empty', {'schema': ''}, 'firewall-plane-unverified'),
        ('plane-empty', {'plane': ''}, 'firewall-plane-unverified'),
        ('plane-sha-missing', {'plane_sha256': ''}, 'firewall-plane-unverified'),
        ('plane-sha-short', {'plane_sha256': 'abc'}, 'firewall-plane-unverified'),
        ('baseline-sha-missing', {'baseline_sha256': ''}, 'firewall-plane-unverified'),
        ('chains-sha-missing', {'chains_sha256': ''}, 'firewall-plane-unverified'),
        ('chains-sha-short', {'chains_sha256': '0' * 40}, 'firewall-plane-unverified'),
        ('plane-sha-wrong', {'plane_sha256': '0' * 64},
         'firewall-plane-reference-changed'),
        ('baseline-sha-wrong', {'baseline_sha256': '0' * 64},
         'firewall-baseline-changed'),
        ('chains-sha-wrong', {'chains_sha256': '0' * 64},
         'firewall-plane-chains-mismatch'),
    ]
    for label, patch, key in tamper:
        fields = dict(good)
        fields.update(patch)
        c.write_plane_fields(fields)
        c.set_fw_state('FW drift:out-jump')
        n = len(c.fw_calls('ensure'))
        g = c.guard()
        c.check('mkc/%s-guard-exit' % label, g.returncode == 0, g.stderr[-300:])
        c.check('mkc/%s-no-ensure' % label, len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('mkc/%s-attention' % label, key in c.attention_keys(),
                str(c.attention_keys()))
        c.check('mkc/%s-plane-kept' % label, c.fw_state() == 'FW drift:out-jump')
        h = c.hook_call('platform_restart "$G"')
        c.check('mkc/%s-restart-refused' % label, h.returncode != 0,
                h.stdout + h.stderr)
        c.check('mkc/%s-restart-no-ensure' % label,
                len(c.fw_calls('ensure')) == n, c.fw_log())
        c.check('mkc/%s-no-restart' % label, int(c.xray_stat()['pid']) == pid)
        c.check('mkc/%s-no-rule-write' % label, not c.rule_writes(), c.rule_writes())

    # A capture whose managed chains were edited in place, with plane_sha256
    # updated to match its new bytes: only the end-to-end recomputation of the
    # managed digest catches it.
    saved_ref = ref.read_bytes()
    doc = json.loads(saved_ref.decode())
    for probe in doc['probes']:
        if probe['name'] == 'v4/iptables/mangle/PH_BG_OUT':
            probe['lines'].append('-A PH_BG_OUT -p tcp --dport 9999 -j RETURN')
            probe['count'] = probe['count'] + 1
    ref.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
    fields = dict(good)
    fields['plane_sha256'] = hashlib.sha256(ref.read_bytes()).hexdigest()
    c.write_plane_fields(fields)
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('mkc/rewritten-capture-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('mkc/rewritten-capture-attention',
            'firewall-plane-chains-mismatch' in c.attention_keys(),
            str(c.attention_keys()))
    h = c.hook_call('platform_restart "$G"')
    c.check('mkc/rewritten-capture-restart-refused', h.returncode != 0,
            h.stdout + h.stderr)
    c.check('mkc/rewritten-capture-no-restart', int(c.xray_stat()['pid']) == pid)
    c.check('mkc/rewritten-capture-no-rule-write', not c.rule_writes(), c.rule_writes())
    ref.write_bytes(saved_ref)
    c.write_plane_fields(good)

    # With the untouched marker the same restart works again.
    h = c.hook_call('platform_restart "$G"')
    c.check('mkc/valid-restart', h.returncode == 0, h.stderr[-300:])
    c.check('mkc/valid-new-pid', int(c.xray_stat()['pid']) != pid)


def test_firewall_drift_scope(c):
    """Only the objects this package builds gate the hot path. A sysctl and a
    missing owned entry jump refuse; a foreign chain reachable from an entry
    rule (and a change inside it) is outside and only logged. The capture walk
    still follows nested references, survives a cycle, and fails when a read
    fails."""
    r = c.install()
    c.check('scope/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('scope/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    ref = c.plane_marker()
    pid = int(c.xray_stat()['pid'])

    # A sysctl is an owned object: a changed value refuses the repair.
    (c.root / 'sysctl.variant').write_text('0\n')
    c.set_fw_state('FW drift:route-localnet')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('scope/sysctl-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('scope/sysctl-plane-kept', c.fw_state() == 'FW drift:route-localnet')
    c.check('scope/sysctl-no-restart', int(c.xray_stat()['pid']) == pid)
    c.check('scope/sysctl-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.check('scope/sysctl-owned-drift', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    (c.root / 'sysctl.variant').unlink()

    # A chain this package does not build is outside; but replacing our entry
    # jump with a jump to it removes the owned jump, which refuses.
    c.fw_variant('chain')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('scope/foreign-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    h = c.hook_call('platform_restart "$G"')
    c.check('scope/foreign-restart-refused', h.returncode != 0, h.stdout + h.stderr)
    c.check('scope/foreign-owned-drift', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('scope/foreign-no-restart', int(c.xray_stat()['pid']) == pid)
    c.check('scope/foreign-no-rule-write', not c.rule_writes(), c.rule_writes())

    # Nested references: OUTPUT -> PH_BG_X1 -> PH_BG_X2 -> PH_BG_X1 (a cycle).
    # Both nested chains are captured, no builtin target becomes a probe, and
    # the walk terminates (an identical re-capture proves it).
    c.fw_variant('nested')
    ref = c.plane_marker()
    doc = json.loads(ref.read_text())
    names = [p['name'] for p in doc['probes']]
    c.check('scope/nested-probed',
            'v4/iptables/mangle/PH_BG_X1' in names and
            'v4/iptables/mangle/PH_BG_X2' in names, str(names))
    c.check('scope/nested-v6-probed', 'v6/ip6tables/mangle/PH_BG_X2' in names, str(names))
    c.check('scope/no-builtin-probes',
            not any(n.endswith(('/RETURN', '/ACCEPT', '/MARK', '/TPROXY'))
                    for n in names), str(names))
    again = c.baseline('--check', str(ref))
    c.check('scope/cycle-terminates', again.returncode == 0 and 'identical' in again.stdout,
            again.stdout + again.stderr)
    # A plane that still matches its capture is verified, never rebuilt.
    c.set_fw_state('FW ok')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('scope/nested-clean', g.returncode == 0, g.stderr[-300:])
    c.check('scope/nested-clean-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())

    # One rule inside the nested chain changes: that chain is not ours, and the
    # owned entry jump is still first, so the repair is allowed. The change is
    # still visible to `--check-managed`, but only as a diagnostic.
    c.fw_variant('nested-drift')
    cls = c.baseline('--check-managed', str(ref))
    c.check('scope/nested-classified-outside',
            cls.returncode == 1 and 'PH_BG_X2' in cls.stdout, cls.stdout + cls.stderr)
    own = c.baseline('--check-owned', str(ref))
    c.check('scope/nested-owned-ok', own.returncode == 0, own.stdout + own.stderr)
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('scope/nested-repairs', c.fw_state() == 'FW ok' and
            len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('scope/nested-logged',
            any('outside the managed chains' in l for l in c.pkg_fw_log()),
            str(c.pkg_fw_log()[-3:]))
    h = c.hook_call('platform_restart "$G"')
    c.check('scope/nested-restart-ok', h.returncode == 0, h.stdout + h.stderr)
    c.check('scope/nested-new-pid', int(c.xray_stat()['pid']) != pid)
    c.check('scope/nested-no-rule-write', not c.rule_writes(), c.rule_writes())

    # A nested chain that cannot be read fails the capture instead of being
    # recorded as absent.
    c.fw_variant('nested-broken')
    broken = c.root / 'broken.json'
    cap = c.baseline('capture', str(broken))
    c.check('scope/nested-read-fails-capture', cap.returncode != 0 and not broken.exists(),
            cap.stdout + cap.stderr)
    chk = c.baseline('--check-managed', str(ref))
    c.check('scope/nested-read-fails-check', chk.returncode == 2, chk.stdout + chk.stderr)
    own = c.baseline('--check-owned', str(ref))
    c.check('scope/nested-read-fails-owned', own.returncode == 2, own.stdout + own.stderr)
    c.fw_variant(None)



def test_guard_single_capture(c):
    """One tick reads the kernel once. `--check-owned` publishes the capture it
    judged (`--capture-out`) and the non-gating `--check-managed` diagnosis
    classifies those bytes (`--live`) instead of walking every chain again."""
    r = c.install()
    c.check('cap1/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('cap1/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    ref = c.plane_marker()
    # A change outside the plane is exactly what the diagnostic is for: it has
    # to be reported from the capture the gating verdict already took.
    c.fw_variant('extra')
    c.set_fw_state('FW ok')
    tool_log = c.root / 'ktool.log'
    g = c.guard(env_extra={'V11_TEST_TOOL_LOG': str(tool_log)})
    c.check('cap1/guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('cap1/one-capture', len(c.captures()) == 1, str(c.captures()))
    c.check('cap1/diag-logged',
            any('outside the managed chains' in line for line in c.pkg_fw_log()),
            str(c.pkg_fw_log()[-4:]))
    # The tool pair keeps taking the same verdicts from one capture.
    live = c.root / 'live.json'
    own = c.baseline('--check-owned', str(ref), '--capture-out', str(live))
    c.check('cap1/owned-ok', own.returncode == 0, own.stdout + own.stderr)
    c.check('cap1/capture-published',
            live.is_file() and json.loads(live.read_text()).get('schema') == 1)
    cls = c.baseline('--check-managed', str(ref), '--live', str(live))
    c.check('cap1/live-classifies-outside',
            cls.returncode == 1 and 'outside' in cls.stdout, cls.stdout + cls.stderr)
    # A capture that does not parse is "cannot read", never "no drift".
    bad = c.root / 'not-a-capture.json'
    bad.write_text('{}\n')
    cls = c.baseline('--check-managed', str(ref), '--live', str(bad))
    c.check('cap1/live-unreadable', cls.returncode == 2, cls.stdout + cls.stderr)
    # The flags belong to their own subcommand.
    wrong = c.baseline('--check-owned', str(ref), '--live', str(live))
    c.check('cap1/live-refused-for-owned', wrong.returncode == 2, wrong.stdout)
    c.fw_variant(None)


def test_guard_managed_sampled(c):
    """The non-gating diagnostic is sampled; the gating verdict and a repair are
    not. A non-sampled tick says so once per gap."""
    r = c.install()
    c.check('smp/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('smp/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()
    c.set_conf(GUARD_MANAGED_EVERY='3')
    c.fw_variant('extra')
    c.set_fw_state('FW ok')
    env = {'V11_TEST_TOOL_LOG': str(c.root / 'ktool.log')}

    def diag():
        return [line for line in c.pkg_fw_log() if 'outside the managed chains' in line]

    def not_sampled():
        return [line for line in c.pkg_fw_log() if 'drift: not sampled this tick' in line]

    g1 = c.guard(env_extra=env)
    c.check('smp/t1-exit', g1.returncode == 0, g1.stderr[-300:])
    c.check('smp/t1-sampled', len(diag()) == 1, str(c.pkg_fw_log()))
    c.check('smp/t1-one-capture', len(c.captures()) == 1, str(c.captures()))
    c.check('smp/t1-no-gap-line', not not_sampled(), str(c.pkg_fw_log()))

    g2 = c.guard(env_extra=env)
    c.check('smp/t2-exit', g2.returncode == 0, g2.stderr[-300:])
    c.check('smp/t2-not-sampled', len(diag()) == 1, str(c.pkg_fw_log()))
    c.check('smp/t2-gap-logged', len(not_sampled()) == 1, str(c.pkg_fw_log()))
    c.check('smp/t2-one-capture', len(c.captures()) == 2, str(c.captures()))

    # Tick 2 is a non-sampled tick; a real plane drift is still repaired there,
    # because only the diagnostic is sampled, never the gate or the repair.
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g3 = c.guard(env_extra=env)
    c.check('smp/t3-exit', g3.returncode == 0, g3.stderr[-300:])
    c.check('smp/t3-repaired',
            c.fw_state() == 'FW ok' and len(c.fw_calls('ensure')) == n + 1, c.fw_log())
    c.check('smp/t3-still-not-sampled', len(diag()) == 1, str(c.pkg_fw_log()))

    # Tick 4 samples again (and the repair reset the counter, so it samples on
    # the tick after the repair at the latest).
    g4 = c.guard(env_extra=env)
    c.check('smp/t4-exit', g4.returncode == 0, g4.stderr[-300:])
    c.check('smp/t4-sampled', len(diag()) >= 2, str(c.pkg_fw_log()))
    c.fw_variant(None)


def test_guard_owned_fail_closed(c):
    """Sampling never weakens `--check-owned`: a drift inside the objects this
    package builds is refused and noted immediately, on a non-sampled tick too,
    and no rule is touched."""
    r = c.install()
    c.check('ofc/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('ofc/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()
    c.set_conf(GUARD_MANAGED_EVERY='5')
    g0 = c.guard()          # tick 1: sampled, plane intact
    c.check('ofc/t1-exit', g0.returncode == 0, g0.stderr[-300:])
    c.check('ofc/t1-no-attention', not c.attention_keys(), str(c.attention_keys()))
    pid = int(c.xray_stat()['pid'])
    # An extra rule inside PH_BG_OUT is ours: refuse, note, change nothing.
    c.fw_variant('ownout')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()           # tick 2: not sampled
    c.check('ofc/t2-exit', g.returncode == 0, g.stderr[-300:])
    c.check('ofc/t2-owned-drift', 'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('ofc/t2-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('ofc/t2-plane-kept', c.fw_state() == 'FW drift:out-jump', c.fw_state())
    c.check('ofc/t2-no-rule-write', not c.rule_writes(), c.rule_writes())
    c.check('ofc/t2-no-restart', int(c.xray_stat()['pid']) == pid)
    c.fw_variant(None)



def test_config_sampling_defaults(c):
    """An older configuration (no sampling key) keeps working with the
    documented default, retired network-health keys are ignored, and a
    malformed value is still refused."""
    text = c.conf.read_text()
    old = c.root / 'old.conf'
    old.write_text('\n'.join(
        line for line in text.splitlines()
        if line.split('=', 1)[0] != 'GUARD_MANAGED_EVERY') + '\n')
    old.chmod(0o600)
    r = c.install(conf=old)
    c.check('cfg/old-install', r.returncode == 0, r.stderr[-500:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('cfg/old-apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()
    c.fw_variant('extra')
    c.set_fw_state('FW ok')
    curl_log = c.root / 'curl.log'
    env = {'V11_TEST_CURL_LOG': str(curl_log)}
    g1 = c.guard(env_extra=env)
    c.check('cfg/t1-exit', g1.returncode == 0, g1.stderr[-300:])
    c.check('cfg/t1-default-samples', any(
        'outside the managed chains' in line for line in c.pkg_fw_log()),
        str(c.pkg_fw_log()[-3:]))
    g2 = c.guard(env_extra=env)
    c.check('cfg/t2-exit', g2.returncode == 0, g2.stderr[-300:])
    c.check('cfg/default-every-10', any(
        'drift: not sampled this tick' in line for line in c.pkg_fw_log()),
        str(c.pkg_fw_log()[-3:]))
    # No network health probe runs on a guard tick any more.
    c.check('cfg/no-health-probe', c.curl_probes() == 0, str(c.curl_probes()))
    c.fw_variant(None)

    # Retired network-health keys from an older configuration are accepted
    # (ignored), not treated as unknown keys. A fresh device is used because
    # an installed package keeps its own configuration byte-for-byte.
    rc = Case('config-sampling-retired')
    try:
        retired = rc.root / 'retired.conf'
        retired.write_text(rc.conf.read_text() +
                           'HEALTH_TIMEOUT=60\nAPPLY_SETTLE_SECONDS=10\n'
                           'HEALTH_EXTERNAL_EVERY=300\n')
        retired.chmod(0o600)
        rr = rc.install(conf=retired)
        c.check('cfg/retired-keys-accepted', rr.returncode == 0, rr.stderr[-300:])
        src = rc.make_source()
        rc.publish(src)
        rr = rc.apply()
        c.check('cfg/retired-keys-apply', rr.returncode == 0,
                (rr.stdout + rr.stderr)[-300:])
    finally:
        rc.teardown()

    for bad in ('GUARD_MANAGED_EVERY=0',):
        path = c.root / ('bad-%s.conf' % bad.split('=')[0])
        key = bad.split('=')[0]
        path.write_text('\n'.join(
            (bad if line.split('=', 1)[0] == key else line)
            for line in text.splitlines()) + '\n')
        path.chmod(0o600)
        r = c.install(conf=path)
        c.check('cfg/reject-%s' % key, r.returncode != 0, r.stdout[-200:])


def test_guard_repair_no_bypass(c):
    """The repair path restarts through the same gate: drift the guard refused
    is not repaired by --guard-repair either."""
    r = c.install()
    c.check('bypass/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('bypass/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    c.plane_marker()
    pid = int(c.xray_stat()['pid'])

    c.fw_variant('managed')
    c.set_fw_state('FW drift:out-jump')
    n = len(c.fw_calls('ensure'))
    g = c.guard()
    c.check('bypass/guard-exit', g.returncode == 0, g.stderr[-300:])
    c.check('bypass/guard-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('bypass/guard-attention',
            'firewall-owned-drift' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('bypass/guard-no-rule-write', not c.rule_writes(), c.rule_writes())

    # The generation dies: the repair would like to restart it.
    os.kill(pid, 9)
    c.check('bypass/dead', c.wait_gone(pid), 'process did not exit')
    stat_before = (c.state / 'xray.stat').read_text()
    p = c.repair()
    c.check('bypass/repair-exit', p.returncode != 0, p.stdout + p.stderr)
    c.check('bypass/repair-no-ensure', len(c.fw_calls('ensure')) == n, c.fw_log())
    c.check('bypass/repair-no-restart',
            (c.state / 'xray.stat').read_text() == stat_before)
    c.check('bypass/repair-not-listening', not port_open(c.health_port))
    c.check('bypass/repair-attention',
            'guard-repair:restart-failed' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('bypass/repair-no-rule-write', not c.rule_writes(), c.rule_writes())

    # The same repair works once the plane matches again: the gate, not a
    # blanket stop, was what refused.
    c.fw_variant(None)
    p = c.repair()
    c.check('bypass/repair-ok', p.returncode == 0 and
            'guard-repair:repaired' in p.stdout, p.stdout + p.stderr)
    c.check('bypass/repair-running', port_open(c.health_port))
    c.check('bypass/repair-new-pid', int(c.xray_stat()['pid']) != pid)


def test_guard_repair_commit(c):
    """A repair only restarts the generation the commit record names, and only
    while that generation still matches its own meta."""
    r = c.install()
    c.check('grc/install', r.returncode == 0, r.stderr[-400:])
    c.publish(c.make_source())
    r = c.apply()
    c.check('grc/apply', r.returncode == 0, (r.stdout + r.stderr)[-600:])
    applied_path = c.state / 'applied.json'
    applied = json.loads(applied_path.read_text())
    gen = applied['gen']
    gen_dir = c.state / 'generations' / gen
    pid = int(c.xray_stat()['pid'])
    os.kill(pid, 9)
    c.check('grc/dead', c.wait_gone(pid), 'process did not exit')
    stat_before = (c.state / 'xray.stat').read_text()

    other = ('f' if gen[0] != 'f' else '0') + gen[1:]
    bad = dict(applied)
    bad['gen'] = other
    applied_path.write_text(json.dumps(bad) + '\n')
    p = c.repair()
    c.check('grc/mismatch-exit', p.returncode != 0, p.stdout + p.stderr)
    c.check('grc/mismatch-key', 'guard-repair:applied-mismatch' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('grc/mismatch-no-restart', (c.state / 'xray.stat').read_text() == stat_before)
    applied_path.write_text(json.dumps(applied) + '\n')

    cfg = gen_dir / 'config.json'
    body = cfg.read_bytes()
    cfg.chmod(0o600)
    cfg.write_bytes(body + b' ')
    p = c.repair()
    c.check('grc/corrupt-exit', p.returncode != 0, p.stdout + p.stderr)
    c.check('grc/corrupt-key',
            'guard-repair:generation-unverified' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('grc/corrupt-no-restart', (c.state / 'xray.stat').read_text() == stat_before)
    cfg.write_bytes(body)
    cfg.chmod(0o400)

    applied_path.rename(c.state / 'applied.saved')
    p = c.repair()
    c.check('grc/missing-exit', p.returncode != 0, p.stdout + p.stderr)
    c.check('grc/missing-key', 'guard-repair:applied-missing' in c.attention_keys(),
            str(c.attention_keys()))
    c.check('grc/missing-no-restart', (c.state / 'xray.stat').read_text() == stat_before)
    (c.state / 'applied.saved').rename(applied_path)

    p = c.repair()
    c.check('grc/repaired', p.returncode == 0 and 'guard-repair:repaired' in p.stdout,
            p.stdout + p.stderr)
    c.check('grc/restarted', int(c.xray_stat()['pid']) != pid and port_open(c.health_port))


def test_gray_isolation(c):
    """A gray tree never shares a path with the live installation, and an
    existing target is only adopted when it already is a gray tree."""
    r = c.install()
    c.check('giso/install', r.returncode == 0, r.stderr[-400:])
    live_id = (c.state / 'install-id').read_text()

    inside = c.prefix / 'gray'
    r = c.install(extra=['--gray', '--prefix', str(inside)])
    c.check('giso/inside-refused', r.returncode != 0 and 'gray-isolation' in r.stderr,
            r.stdout + r.stderr)
    c.check('giso/inside-not-created', not inside.exists())

    r = c.install(extra=['--gray', '--prefix', str(c.state)])
    c.check('giso/state-refused', r.returncode != 0 and
            'gray-isolation' in r.stderr, r.stdout + r.stderr)

    r = c.install(extra=['--gray', '--prefix', str(c.root)])
    c.check('giso/ancestor-refused', r.returncode != 0 and
            'gray-isolation' in r.stderr, r.stdout + r.stderr)

    plain = c.root / 'plain'
    plain.mkdir()
    (plain / 'keep').write_text('keep\n')
    r = c.install(extra=['--gray', '--prefix', str(plain)])
    c.check('giso/plain-refused', r.returncode != 0 and
            'gray marker' in r.stderr, r.stdout + r.stderr)
    c.check('giso/plain-untouched', (plain / 'keep').read_text() == 'keep\n')

    target = c.root / 'gray2'
    r = c.install(extra=['--gray', '--no-base', '--prefix', str(target)])
    c.check('giso/no-base-refused', r.returncode != 0 and 'no-base' in r.stderr,
            r.stdout + r.stderr)
    c.check('giso/no-base-not-created', not target.exists())

    r = c.install(extra=['--gray', '--prefix', str(target)])
    c.check('giso/gray-ok', r.returncode == 0, r.stderr[-600:])
    c.check('giso/marker', (target / 'state' / 'gray').is_file())
    c.check('giso/live-untouched', (c.state / 'install-id').read_text() == live_id)

    u = subprocess.run(['sh', str(target / 'bin' / 'uninstall.sh')],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       env=c.env(), text=True)
    c.check('giso/uninstall', u.returncode == 0, (u.stdout + u.stderr)[-400:])
    r = c.install(extra=['--gray', '--prefix', str(target)])
    c.check('giso/reinstall-marker', r.returncode == 0, r.stderr[-600:])


def test_sync_probe_scratch(c):
    """The install-time flush probe only ever writes inside a private scratch
    directory: never at PHONE_ROOT, never under a predictable name, and nothing
    survives a failure, a read-only root or a parallel run (gray audit)."""
    state_sh = ANDROID / 'contract' / 'state.sh'

    def probe(body, env_extra=None, root=None, shell='sh'):
        env = c.env(env_extra)
        return subprocess.run([shell, '-c', '. %s; %s' % (state_sh, body)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              cwd=str(root or c.root), env=env, text=True,
                              timeout=60)

    def leftovers(base):
        return sorted(p.name for p in Path(base).iterdir()
                      if p.name.startswith('.sync-probe'))

    scratch = c.root / 'scratch'
    scratch.mkdir()

    # 1. explicit directory: the probe uses it and removes its private subdir.
    r = probe('pm_sync_probe "$S"; echo "rc=$?"', {'S': scratch})
    c.check('sps/explicit-file', r.stdout.strip().endswith('file\nrc=0'),
            r.stdout + r.stderr)
    c.check('sps/explicit-clean', leftovers(scratch) == [], str(leftovers(scratch)))

    # 2. no argument, $TMPDIR is the root.
    r = probe('pm_sync_probe; echo "rc=$?"', {'TMPDIR': scratch})
    c.check('sps/tmpdir-file', r.stdout.strip().endswith('file\nrc=0'),
            r.stdout + r.stderr)
    c.check('sps/tmpdir-clean', leftovers(scratch) == [], str(leftovers(scratch)))

    # 3. $PM_TMPROOT beats $TMPDIR, and an explicit argument beats both. A
    #    recording sync shim shows which root the probe actually wrote under.
    pmroot = c.root / 'pmroot'
    tmpdir = c.root / 'tmpdir'
    pmroot.mkdir()
    tmpdir.mkdir()
    shim = c.root / 'shim'
    shim.mkdir()
    (shim / 'sync').write_text(
        '#!/bin/sh\nprintf \'%%s\\n\' "$*" >> %s\nexec /bin/sync "$@"\n'
        % (c.root / 'sync.log'))
    (shim / 'sync').chmod(0o755)
    log = c.root / 'sync.log'
    r = probe('pm_sync_probe; echo "rc=$?"',
              {'PM_TMPROOT': pmroot, 'TMPDIR': tmpdir,
               'PATH': str(shim) + ':' + os.environ['PATH']})
    calls = log.read_text().splitlines() if log.exists() else []
    c.check('sps/pmtmproot-file', r.stdout.strip().endswith('file\nrc=0'),
            r.stdout + r.stderr)
    c.check('sps/pmtmproot-first', calls and str(pmroot) in calls[-1], str(calls))
    c.check('sps/pmtmproot-clean', leftovers(pmroot) == [], str(leftovers(pmroot)))
    r = probe('pm_sync_probe "$S"; echo "rc=$?"',
              {'S': tmpdir, 'PM_TMPROOT': pmroot,
               'PATH': str(shim) + ':' + os.environ['PATH']})
    calls = log.read_text().splitlines() if log.exists() else []
    c.check('sps/arg-beats-env',
            r.stdout.strip().endswith('file\nrc=0') and calls and
            str(tmpdir) in calls[-1], str(calls))

    # 4. no scratch root at all: refuse instead of falling back to the cwd or
    #    the install root; nothing is created.
    empty = c.root / 'empty-cwd'
    empty.mkdir()
    r = probe('pm_sync_probe; echo "rc=$?"',
              {'TMPDIR': '', 'PM_TMPROOT': ''}, root=empty)
    c.check('sps/no-root-refused', r.stdout.strip().endswith('rc=1'),
            r.stdout + r.stderr)
    c.check('sps/no-root-clean', list(empty.iterdir()) == [], str(list(empty.iterdir())))

    # 5. a read-only install root is refused cleanly (probed as an unprivileged
    #    user, so the mode really applies; root itself would ignore it).
    if os.geteuid() == 0 and shutil.which('setpriv'):
        ro = c.root / 'phone-ro'
        ro.mkdir()
        ro.chmod(0o555)
        state_copy = c.root / 'state-copy.sh'
        shutil.copyfile(state_sh, state_copy)
        state_copy.chmod(0o644)
        r = subprocess.run(
            ['setpriv', '--reuid=65534', '--regid=65534', '--clear-groups',
             'sh', '-c', '. "$SH"; pm_sync_probe "$RO"; echo "rc=$?"'],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60,
            env={'PATH': os.environ['PATH'], 'SH': str(state_copy), 'RO': str(ro)})
        c.check('sps/readonly-refused', r.stdout.strip().endswith('rc=1'),
                r.stdout + r.stderr)
        c.check('sps/readonly-clean', list(ro.iterdir()) == [], str(list(ro.iterdir())))
        ro.chmod(0o755)

    # 6. failure cleanup: a real I/O error decides nothing and leaves no probe.
    bad = c.root / 'badsync'
    bad.mkdir()
    (bad / 'sync').write_text(
        '#!/bin/sh\n'
        'if [ "$#" -gt 0 ]; then printf \'%s\\n\' "sync: Input/output error" >&2; exit 1; fi\n'
        'exit 0\n')
    (bad / 'sync').chmod(0o755)
    r = probe('pm_sync_probe "$S"; echo "rc=$?"',
              {'S': scratch, 'PATH': str(bad) + ':' + os.environ['PATH']})
    c.check('sps/io-error-refused', r.stdout.strip().endswith('rc=1'),
            r.stdout + r.stderr)
    c.check('sps/io-error-clean', leftovers(scratch) == [], str(leftovers(scratch)))
    # A rejected path form with a failing global sync is also a failure.
    rejected = c.root / 'rejectsync'
    rejected.mkdir()
    (rejected / 'sync').write_text(
        '#!/bin/sh\n'
        'if [ "$#" -gt 0 ]; then printf \'%s\\n\' "sync: unrecognized option \'--\'" >&2; exit 1; fi\n'
        'exit 2\n')
    (rejected / 'sync').chmod(0o755)
    r = probe('pm_sync_probe "$S"; echo "rc=$?"',
              {'S': scratch, 'PATH': str(rejected) + ':' + os.environ['PATH']})
    c.check('sps/global-fail-refused', r.stdout.strip().endswith('rc=1'),
            r.stdout + r.stderr)
    c.check('sps/global-fail-clean', leftovers(scratch) == [], str(leftovers(scratch)))

    # 7. two probes at once never share a name and leave nothing behind.
    outs = []
    procs = []
    for i in range(4):
        out = c.root / ('par-%d.out' % i)
        outs.append(out)
        procs.append(subprocess.Popen(
            [LOCK_SH, '-c',
             '. %s; pm_sync_probe "$S" > %s; echo $? >> %s' % (state_sh, out, out)],
            env=c.env({'S': scratch}), stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE, text=True))
    for p in procs:
        p.communicate(timeout=60)
    c.check('sps/parallel-ok', all(p.returncode == 0 for p in procs) and
            all(o.read_text().strip() == 'file\n0' for o in outs),
            str([o.read_text() if o.exists() else None for o in outs]))
    c.check('sps/parallel-clean', leftovers(scratch) == [], str(leftovers(scratch)))

    # 8. the installer itself: a `sync` shim in the configured BusyBox
    #    directory (first on PATH) fails every path flush whose parent is
    #    PHONE_ROOT, so an install can only succeed when the probe wrote under
    #    the state root instead. Predictable root-level names stay untouched.
    bbbin = c.root / 'bbbin'
    bbbin.mkdir()
    (bbbin / 'busybox').symlink_to(REAL_BUSYBOX)
    guard_log = c.root / 'sync-calls.log'
    (bbbin / 'sync').write_text(
        '#!/bin/sh\n'
        'printf \'%%s\\n\' "$*" >> %s\n'
        'for a in "$@"; do\n'
        '  case $a in\n'
        '    %s/.sync-probe*) printf \'%s\\n\' "sync: Input/output error" >&2; exit 1 ;;\n'
        '  esac\n'
        'done\n'
        'exec /bin/sync "$@"\n'
        % (guard_log, c.root, 'sync: Input/output error'))
    (bbbin / 'sync').chmod(0o755)
    conf = c.root / 'guard.conf'
    conf.write_text(c.conf.read_text().replace(
        'BUSYBOX_BIN=%s\n' % REAL_BUSYBOX,
        'BUSYBOX_BIN=%s\n' % (bbbin / 'busybox')))
    conf.chmod(0o600)

    sentinel = c.root / '.sync-probe-4242'
    sentinel.write_text('operator object\n')
    sentinel_dir = c.root / '.sync-probe-dir'
    sentinel_dir.mkdir()
    (sentinel_dir / 'keep').write_text('keep\n')

    r = c.install(conf=conf)
    c.check('sps/install-guarded', r.returncode == 0, (r.stdout + r.stderr)[-700:])
    c.check('sps/install-sync-mode',
            (c.state / 'sync-mode').read_text().strip() == 'file',
            (c.state / 'sync-mode').read_text() if (c.state / 'sync-mode').exists() else '')
    calls = guard_log.read_text().splitlines() if guard_log.exists() else []
    c.check('sps/install-probe-under-state',
            any(str(c.state / '.tmp-sync') in line for line in calls), str(calls[-6:]))
    c.check('sps/install-no-root-flush',
            not any(line.split(' ')[-1].startswith(str(c.root) + '/.sync-probe')
                    for line in calls if line), str(calls[-6:]))
    c.check('sps/sentinel-kept', sentinel.read_text() == 'operator object\n' and
            (sentinel_dir / 'keep').read_text() == 'keep\n')
    found = [str(p) for p in c.root.rglob('.sync-probe*')
             if p not in (sentinel, sentinel_dir)]
    found += [str(p) for p in c.state.glob('.tmp-sync*')]
    c.check('sps/install-no-leftover', found == [], str(found[:6]))

    # 9. a gray tree stages its probe under the caller's TMPDIR, never under
    #    its own state directory.
    gray = c.root / 'graytree'
    before = len(calls)
    r = c.install(extra=['--gray', '--prefix', str(gray)], conf=conf)
    c.check('sps/gray-install', r.returncode == 0, (r.stdout + r.stderr)[-700:])
    gray_calls = []
    if guard_log.exists():
        gray_calls = guard_log.read_text().splitlines()[before:]
    c.check('sps/gray-probe-tmpdir',
            any(str(c.tmp / '.tmp-sync') in line for line in gray_calls), str(gray_calls[-6:]))
    c.check('sps/gray-no-state-probe',
            not any(str(gray / 'state' / '.tmp-sync') in line for line in gray_calls),
            str(gray_calls[-6:]))

    sentinel.unlink()
    sentinel_dir.joinpath('keep').unlink()
    sentinel_dir.rmdir()


def test_sync_probe_log(c):
    """Gray audit: ``PM_SYNC_PROBE_LOG`` is the runtime probe's own breadcrumb.
    Each decided probe appends exactly one line naming the root the file was
    really staged under and the verdict, so the claim can be checked against the
    filesystem afterwards. Unset means no file and unchanged behaviour; a log
    that cannot be written is a warning on stderr and never changes the verdict.
    """
    state_sh = ANDROID / 'contract' / 'state.sh'
    mksh = os.environ.get('V11_MKSH') or shutil.which('mksh')

    def probe(body, extra=None, shell='sh'):
        env = c.env(extra)
        if 'PM_SYNC_PROBE_LOG' not in (extra or {}):
            env.pop('PM_SYNC_PROBE_LOG', None)
        return subprocess.run([shell, '-c', '. %s; %s' % (state_sh, body)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              cwd=str(c.root), env=env, text=True, timeout=60)

    def rows(path):
        out = []
        p = Path(path)
        if not p.exists():
            return out
        for line in p.read_text().splitlines():
            head, sep, rest = line.partition(' root=')
            if not sep or ' mode=' not in rest:
                out.append(('malformed', line))
                continue
            root, mode = rest.rsplit(' mode=', 1)
            out.append((head, root, mode))
        return out

    def leftovers(base):
        return sorted(p.name for p in Path(base).iterdir()
                      if p.name.startswith('.sync-probe'))

    # A recording sync shim shows the directory the probe really flushed in, so
    # "the line says root=X" is compared with "the write happened in X".
    shim = c.root / 'shim'
    shim.mkdir()
    calls = c.root / 'sync-calls.log'
    (shim / 'sync').write_text(
        '#!/bin/sh\nprintf \'%%s\\n\' "$*" >> %s\nexec /bin/sync "$@"\n' % calls)
    (shim / 'sync').chmod(0o755)
    sh_path = {'PATH': str(shim) + ':' + os.environ['PATH']}

    explicit = c.root / 'p-explicit'
    pmroot = c.root / 'p-pm'
    tmpdir = c.root / 'p-tmp'
    for d in (explicit, pmroot, tmpdir):
        d.mkdir()
    # 1. the three ways a root is selected: argument, $PM_TMPROOT, $TMPDIR.
    selections = [
        ('explicit', 'pm_sync_probe "$R"', {'R': str(explicit)}, explicit),
        ('pmtmproot', 'pm_sync_probe', {'PM_TMPROOT': str(pmroot), 'TMPDIR': str(tmpdir)},
         pmroot),
        ('tmpdir', 'pm_sync_probe', {'PM_TMPROOT': '', 'TMPDIR': str(tmpdir)}, tmpdir),
    ]
    for label, body, extra, want in selections:
        log = c.root / ('log-%s' % label)
        e = dict(extra)
        e['PM_SYNC_PROBE_LOG'] = str(log)
        e.update(sh_path)
        r = probe(body + '; echo "rc=$?"', e)
        got = rows(log)
        c.check('splog/%s-ok' % label, r.stdout.strip().endswith('file\nrc=0') and
                r.stderr == '', r.stdout + r.stderr)
        c.check('splog/%s-one-line' % label, len(got) == 1, str(got))
        row = got[0] if got else ('', '', '')
        c.check('splog/%s-root' % label, row[1] == str(want), str(got))
        c.check('splog/%s-mode' % label, row[2] == 'file', str(got))
        ts = row[0]
        c.check('splog/%s-utc' % label,
                len(ts) == 20 and ts[10] == 'T' and ts.endswith('Z') and
                ts.replace('-', '').replace(':', '').replace('T', '')
                .replace('Z', '').isdigit(), ts)
        # Only the three fields are recorded: nothing that could be a credential.
        c.check('splog/%s-fields' % label,
                all(line.count('=') == 2 for line in log.read_text().splitlines()),
                log.read_text())
        seen = [ln for ln in calls.read_text().splitlines() if ln] if calls.exists() else []
        c.check('splog/%s-actual-root' % label,
                bool(seen) and Path(seen[-1].split()[-1]).parent.parent == want,
                str(seen[-3:]))
        c.check('splog/%s-clean' % label, leftovers(want) == [], str(leftovers(want)))

    # 2. every decided probe appends one more line; nothing is truncated.
    log = c.root / 'log-append'
    for i in range(3):
        r = probe('pm_sync_probe "$R"; echo "rc=$?"',
                  {'R': str(explicit), 'PM_SYNC_PROBE_LOG': str(log)})
        c.check('splog/append-run%d' % i, r.stdout.strip().endswith('file\nrc=0'),
                r.stdout + r.stderr)
    got = rows(log)
    c.check('splog/append-three', len(got) == 3 and all(g[1] == str(explicit) for g in got),
            str(got))

    # 3. unset (the default): no file anywhere, no output, unchanged result.
    base = c.root / 'unset'
    for name in ('a', 'b', 'c'):
        (base / name).mkdir(parents=True)
    before = tree_snapshot(base)
    for label, body, extra in (
            ('arg', 'pm_sync_probe "$R"', {'R': str(base / 'a')}),
            ('pmtmproot', 'pm_sync_probe',
             {'PM_TMPROOT': str(base / 'b'), 'TMPDIR': str(base / 'c')}),
            ('tmpdir', 'pm_sync_probe', {'PM_TMPROOT': '', 'TMPDIR': str(base / 'c')})):
        r = probe(body + '; echo "rc=$?"', extra)
        c.check('splog/unset-%s-ok' % label, r.stdout.strip().endswith('file\nrc=0'),
                r.stdout + r.stderr)
        c.check('splog/unset-%s-silent' % label, r.stderr == '', r.stderr)
    c.check('splog/unset-no-file', tree_snapshot(base) == before,
            str(sorted(set(tree_snapshot(base)) ^ set(before))))

    # 4. a breadcrumb that cannot be written warns and changes nothing else.
    unwritable = [
        ('missing-dir', str(c.root / 'absent' / 'probe.log'), 'cannot append'),
        ('is-dir', str(c.root / 'log-as-dir'), 'not a regular file'),
        ('relative', 'relative-probe.log', 'not absolute'),
    ]
    (c.root / 'log-as-dir').mkdir()
    for label, value, want in unwritable:
        r = probe('pm_sync_probe "$R"; echo "rc=$?"',
                  {'R': str(explicit), 'PM_SYNC_PROBE_LOG': value})
        c.check('splog/%s-verdict' % label, r.stdout.strip().endswith('file\nrc=0'),
                r.stdout + r.stderr)
        c.check('splog/%s-warn' % label, want in r.stderr, r.stderr)
        c.check('splog/%s-clean' % label, leftovers(explicit) == [],
                str(leftovers(explicit)))
    c.check('splog/relative-not-created', not (c.root / 'relative-probe.log').exists())
    # A symlink to a log is not followed either: the caller's object stays out.
    target = c.root / 'link-target'
    target.write_text('operator\n')
    (c.root / 'log-link').symlink_to(target)
    r = probe('pm_sync_probe "$R"; echo "rc=$?"',
              {'R': str(explicit), 'PM_SYNC_PROBE_LOG': str(c.root / 'log-link')})
    c.check('splog/symlink-verdict', r.stdout.strip().endswith('file\nrc=0'),
            r.stdout + r.stderr)
    c.check('splog/symlink-untouched', target.read_text() == 'operator\n', target.read_text())
    c.check('splog/symlink-warn', 'not a regular file' in r.stderr, r.stderr)

    # 5. the verdict field reports the *global* fallback too, with the same root.
    rejected = c.root / 'rejectsync'
    rejected.mkdir()
    (rejected / 'sync').write_text(
        '#!/bin/sh\n'
        'if [ "$#" -gt 0 ]; then printf \'%s\\n\' "sync: unrecognized option \'--\'" >&2; exit 1; fi\n'
        'exit 0\n')
    (rejected / 'sync').chmod(0o755)
    log = c.root / 'log-global'
    r = probe('pm_sync_probe "$R"; echo "rc=$?"',
              {'R': str(explicit), 'PM_SYNC_PROBE_LOG': str(log),
               'PATH': str(rejected) + ':' + os.environ['PATH']})
    got = rows(log)
    c.check('splog/global-ok', r.stdout.strip().endswith('global\nrc=0'), r.stdout + r.stderr)
    c.check('splog/global-line', len(got) == 1 and got[0][1:] == (str(explicit), 'global'),
            str(got))

    # 6. the phone's shell: same line, same root, same warning behaviour.
    if mksh and os.access(str(mksh), os.X_OK):
        log = c.root / 'log-mksh'
        r = probe('pm_sync_probe "$R"; echo "rc=$?"',
                  {'R': str(explicit), 'PM_SYNC_PROBE_LOG': str(log)}, shell=str(mksh))
        got = rows(log)
        c.check('splog/mksh-ok', r.stdout.strip().endswith('file\nrc=0'), r.stdout + r.stderr)
        c.check('splog/mksh-line', len(got) == 1 and got[0][1:] == (str(explicit), 'file'),
                str(got))
        r = probe('pm_sync_probe "$R"; echo "rc=$?"',
                  {'R': str(explicit),
                   'PM_SYNC_PROBE_LOG': str(c.root / 'absent' / 'probe.log')},
                  shell=str(mksh))
        c.check('splog/mksh-warn', r.stdout.strip().endswith('file\nrc=0') and
                'cannot append' in r.stderr, r.stdout + r.stderr)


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
    jq_program = ANDROID / 'core' / 'build.jq'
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
    """The install root is judged by its own contents, not by any tree that
    happens to exist elsewhere: a lookalike directory outside PREFIX is neither
    read nor touched, and a genuinely occupied path, a symlink or a plain file
    is still refused before the first write."""
    decoy = c.root / 'offroot' / 'service-tree'
    (decoy / 'package').mkdir(parents=True)
    (decoy / 'package' / 'state').write_text('stale\n')
    (decoy / 'marker').write_text('keep\n')
    before = tree_snapshot(decoy)
    r = c.install()
    c.check('target/decoy-install', r.returncode == 0, r.stderr[-400:])
    c.check('target/decoy-untouched', tree_snapshot(decoy) == before)
    # A root that carries this installation's record stays installable.
    r = c.install()
    c.check('target/recorded-reinstall', r.returncode == 0, r.stderr[-400:])

    # A non-empty root owned by something else is refused with zero writes.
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


def test_sshd_keys_retained(c):
    """Every retained SSHD_* key still parses through install/upgrade/status,
    and nothing in the package claims to supervise or start sshd."""
    r = c.install()
    c.check('sshd/install', r.returncode == 0, r.stderr[-400:])
    (c.bundle / 'VERSION').write_text('1.2.0\n')
    regen_manifest(c.bundle)
    r = c.upgrade()
    c.check('sshd/upgrade', r.returncode == 0, r.stderr[-400:])
    r = c.status()
    c.check('sshd/status', r.returncode == 0, (r.stdout + r.stderr)[-400:])
    installed = dict(line.split('=', 1) for line in
                     (c.prefix / 'config' / 'android.conf').read_text().splitlines()
                     if '=' in line and not line.startswith('#'))
    for key in ('SSHD_BIN', 'SSHD_CONFIG', 'SSHD_LIB', 'SSHD_PORT',
                'SSHD_RETRY_SECONDS'):
        c.check('sshd/key-%s' % key.lower(), key in installed, sorted(installed))
    c.check('sshd/lib-removed', not (ANDROID / 'lib' / 'sshd.sh').exists())
    manifest = (ANDROID / 'MANIFEST.sha256').read_text().splitlines()
    c.check('sshd/unlisted', all('lib/sshd.sh' not in line for line in manifest))
    paths = (ANDROID / 'lib' / 'paths.sh').read_text()
    for token in ('SSHD_PIDFILE', 'SSHD_STARTTIME', 'SSHD_RETRY_FILE',
                  'sshd_port', 'sshd_ensure', 'sshd_healthy'):
        c.check('sshd/no-%s' % token.lower(), token not in paths)
    schema = json.loads((ANDROID / 'config' / 'android.conf.schema.json').read_text())
    for key in ('SSHD_BIN', 'SSHD_CONFIG', 'SSHD_LIB', 'SSHD_PORT',
                'SSHD_RETRY_SECONDS'):
        c.check('sshd/schema-%s' % key.lower(), key in schema['properties'])
    c.check('sshd/port-retained-note',
            'neither supervises' in schema['properties']['SSHD_PORT']['description'])


CASES = [
    ('contract-parity', test_contract_parity),
    ('sample-node-budget', test_sample_node_budget),
    ('sync-probe-scratch', test_sync_probe_scratch),
    ('sync-probe-log', test_sync_probe_log),
    ('lock-shell-capability', test_lock_shell_capability),
    ('lock-shell-refusal-76', test_lock_shell_refusal_76),
    ('lock-capability-prewrite', test_lock_capability_prewrite),
    ('lock-shell-mksh', test_lock_shell_mksh),
    ('default-config-preflight', test_default_config_preflight),
    ('install-basic', test_install_basic),
    ('install-bundled', test_install_bundled),
    ('apply-flow', test_apply_flow),
    ('dry-run', test_dry_run),
    ('device-measurement', test_device_measurement),
    ('measure-sharded', test_measure_sharded),
    ('verify-failure', test_verify_failure),
    ('firewall-restart-gate', test_firewall_restart_gate),
    ('firewall-guard-repair', test_firewall_guard_repair),
    ('firewall-guard-attention', test_firewall_guard_attention),
    ('firewall-readonly', test_firewall_readonly),
    ('firewall-idempotent', test_firewall_idempotent),
    ('firewall-baseline', test_firewall_baseline),
    ('firewall-status-processes', test_firewall_status_processes),
    ('firewall-v6-state-tristate', test_firewall_v6_state_tristate),
    ('firewall-cache-integrity', test_firewall_cache_integrity),
    ('firewall-baseline-table-read', test_firewall_baseline_table_read),
    ('firewall-owned-check', test_firewall_owned_check),
    ('firewall-owned-hotpath', test_firewall_owned_hotpath),
    ('firewall-baseline-gate', test_firewall_baseline_gate),
    ('firewall-ensure-gate', test_firewall_ensure_gate),
    ('firewall-baseline-probe-failure', test_firewall_baseline_probe_failure),
    ('firewall-baseline-jump-parse', test_firewall_baseline_jump_parse),
    ('firewall-baseline-jump-quoting', test_firewall_baseline_jump_quoting),
    ('firewall-baseline-coverage', test_firewall_baseline_coverage),
    ('firewall-plane-marker', test_firewall_plane_marker),
    ('firewall-scene-ownership', test_firewall_scene_ownership),
    ('firewall-marker-contract', test_firewall_marker_contract),
    ('firewall-drift-scope', test_firewall_drift_scope),
    ('guard-single-capture', test_guard_single_capture),
    ('guard-managed-sampled', test_guard_managed_sampled),
    ('guard-owned-fail-closed', test_guard_owned_fail_closed),
    ('config-sampling-defaults', test_config_sampling_defaults),
    ('guard-repair-no-bypass', test_guard_repair_no_bypass),
    ('guard-repair', test_guard_repair),
    ('guard-repair-guards', test_guard_repair_guards),
    ('guard-repair-commit', test_guard_repair_commit),
    ('guard-inbox', test_guard_inbox),
    ('gray-install', test_gray_install),
    ('gray-install-bundled', test_gray_install_bundled),
    ('gray-isolation', test_gray_isolation),
    ('lock-concurrency', test_lock_concurrency),
    ('uninstall-identity', test_uninstall_identity),
    ('uninstall-modified', test_uninstall_modified),
    ('adopt-base', test_adopt_base),
    ('no-base', test_no_base),
    ('reinstall-idempotent', test_reinstall_idempotent),
    ('upgrade', test_upgrade),
    ('upgrade-remove-drift', test_upgrade_remove_drift),
    ('upgrade-legacy-baseline', test_upgrade_legacy_baseline),
    ('upgrade-keeps-changed-obsolete', test_upgrade_keeps_changed_obsolete),
    ('upgrade-rollback-obsolete', test_upgrade_rollback_obsolete),
    ('upgrade-rollback-unconfirmed', test_upgrade_rollback_unconfirmed),
    ('upgrade-replace-race', test_upgrade_replace_race),
    ('upgrade-unrecorded-refused', test_upgrade_unrecorded_refused),
    ('build-conventional-outbounds', test_build_conventional_outbounds),
    ('target-path-safety', test_target_path_safety),
    ('sshd-keys-retained', test_sshd_keys_retained),
]


def main():
    global SUITE
    ap = argparse.ArgumentParser()
    ap.add_argument('--only', default=None)
    args = ap.parse_args()
    if BASE.exists():
        shutil.rmtree(BASE)
    BASE.mkdir(parents=True)
    compile_fake_xray()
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
