#!/bin/sh
# Build the six delivery artifacts from src/ into out/.
#
# One version string drives everything: VERSION below is checked against each
# src/<pkg>/VERSION, written into every package root and into the Windows
# MANIFEST.json, and verified in the unpacked archives. Each artifact is
# self-contained: the distributor bundles the engine core it executes and the
# Xray/jq/curl binaries it samples with; Linux/Android already ship
# core+schema; Windows ships lib/jq.
#
# All three device packages and the distributor carry pre-built binaries and
# geo data under vendor/ (Xray-core, jq, curl, WinSW). They are shipped
# verbatim so an install needs no network and no operator-supplied
# -BinarySource. Every package carries a licenses/ directory with the full
# upstream license texts plus licenses/BOM.md, generated from
# vendor/SOURCES.json (component, version, source URL, sha256).
#
# The build sanitises the staged trees (no __pycache__, *.pyc, *.bak,
# .DS_Store, empty directories, no runtime state/logs), scans the staged trees
# by path for forbidden legacy artifacts, then regenerates the per-package
# manifests, packs, and scans the six *unpacked archives* by path and by text
# content (the explicit allow list is the only tolerance) before verifying every
# file, its mode and the exact file set against the manifests and signing
# out/SHA256SUMS.
set -eu
here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
src=$here/src
out=$here/out
build=$here/.build
vendor=$here/vendor
# Single source of truth for the package version.
VERSION=1.2.1
version=$VERSION

# The version is single-sourced here, but each source tree also carries a
# VERSION file for unpacked installs. A mismatch means a half-finished bump;
# refuse to build rather than silently rewrite it into the archives.
for pkg in distributor linux android windows relay egress; do
    pkg_version=$(tr -d '\r\n' < "$src/$pkg/VERSION")
    if [ "$pkg_version" != "$version" ]; then
        echo "build: src/$pkg/VERSION is $pkg_version, expected $version" >&2
        exit 1
    fi
done

rm -rf "$build" "$out"
mkdir -p "$build" "$out"

copy_tree() { # SRC DST
    mkdir -p "$2"
    (cd "$1" && find . -mindepth 1 -maxdepth 1 -exec cp -a {} "$2/" \;)
}

# Drop build junk and runtime directories. Empty directories are removed
# depth-first so a directory emptied by the prune disappears too.
prune_tree() { # DIR
    find "$1" -name '__pycache__' -type d -prune -exec rm -rf {} +
    find "$1" \( -name '*.pyc' -o -name '*.bak' -o -name '.DS_Store' \) -type f -delete
    for runtime in state logs; do
        [ -d "$1/$runtime" ] && rm -rf "$1/$runtime"
    done
    find "$1" -mindepth 1 -type d -empty -delete
}

# Full upstream license texts travel in every package so the artifact is
# self-describing offline. BOM.md is generated per package below.
stage_licenses() { # PKG
    mkdir -p "$1/licenses"
    cp -p "$vendor"/licenses/LICENSE-*.txt "$1/licenses/"
    chmod 0644 "$1"/licenses/*.txt
}

# BOM.md: component table plus every vendored file with its sha256 and the
# upstream release archive it came from. Built from vendor/SOURCES.json so the
# provenance has exactly one source.
write_bom() { # PKG KIND
    python3 - "$1" "$vendor/SOURCES.json" "$2" "$version" <<'PY'
import hashlib, json, sys
from pathlib import Path

pkg, sources, kind, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
doc = json.loads(sources.read_text())
vendor_root = pkg / 'vendor'

def stage_rel(rel):
    """Map a SOURCES.json path to this package's staged vendor path."""
    candidates = [rel]
    if rel.startswith('distributor/'):
        candidates.append(rel[len('distributor/'):])
    if kind == 'relay' and rel.startswith('linux/') and rel.endswith('/xray'):
        candidates.insert(0, 'relay/' + rel[len('linux/'):])
    if kind == 'egress' and rel.startswith('linux/') and rel.endswith('/xray'):
        candidates.insert(0, 'egress/' + rel[len('linux/'):])
    for candidate in candidates:
        p = vendor_root / candidate
        if p.is_file():
            return candidate, p
    return None, None

rows, files_table = [], []
for component, info in doc['components'].items():
    shipped = []
    for asset in info['assets']:
        for rel, recorded in asset['files'].items():
            staged, path = stage_rel(rel)
            if path is None:
                continue
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            shipped.append((staged, digest, asset['archive_url'], asset['archive_sha256']))
    if not shipped:
        continue
    versions = []
    for asset in info['assets']:
        if any(stage_rel(rel)[1] is not None for rel in asset['files']):
            versions.append(asset.get('version', info['version']))
    version_text = ' / '.join(sorted(set(versions)))
    rows.append((component, version_text, info['license'], info['upstream']))
    for staged, digest, url, asha in shipped:
        files_table.append((component, staged, digest, url, asha))

out = ['# Bill of materials — %s' % pkg.name, '']
out.append('Generated at build time from `vendor/SOURCES.json`. Every file listed')
out.append('below is shipped inside this package; the full license texts are in')
out.append('`licenses/`.')
out.append('')
out.append('| Component | Version | License | Upstream |')
out.append('|-----------|---------|---------|----------|')
for component, ver, lic, upstream in rows:
    out.append('| %s | %s | %s | %s |' % (component, ver, lic, upstream))
out.append('')
out.append('## Vendored files')
out.append('')
out.append('| File | SHA-256 | Source archive | Archive SHA-256 |')
out.append('|------|---------|----------------|-----------------|')
for component, staged, digest, url, asha in files_table:
    out.append('| `%s` | `%s` | %s | `%s` |' % (staged, digest, url, asha))
out.append('')
(pkg / 'licenses' / 'BOM.md').write_text('\n'.join(out))
PY
}

# Forbidden legacy artifacts. The staged trees are scanned by *path* only; the
# produced archives are scanned by path *and* by text content (see the
# archive-scan block below). What must never ship is an old-architecture name, a
# leftover state marker or a secrets path.
FORBIDDEN='next/ proxy-central ansible lockutil handoff guardian watchdog phone-handoff migration.json PLATFORM_MIGRATION /var/lib/proxy-distributor /var/lib/proxy-manager/secrets pool/state .ready .attempted'

scan_paths() { # LABEL ROOT
    python3 - "$1" "$2" <<'PY'
import sys
from pathlib import Path

label, root = sys.argv[1], Path(sys.argv[2])
tokens = [t.lower() for t in '''next/ proxy-central ansible lockutil handoff guardian
    watchdog phone-handoff migration.json PLATFORM_MIGRATION
    /var/lib/proxy-distributor /var/lib/proxy-manager/secrets pool/state .ready
    .attempted'''.split()]
bad = []
for p in sorted(root.rglob('*')):
    rel = p.relative_to(root).as_posix().lower()
    for token in tokens:
        if token in rel:
            bad.append('%s: forbidden path token %r in %s' % (label, token, rel))
if bad:
    print('\n'.join(bad), file=sys.stderr)
    raise SystemExit(1)
print('forbidden-path scan: %s clean' % label)
PY
}

# ---------- distributor ----------
d=$build/proxy-distributor-$version
copy_tree "$src/distributor" "$d"
mkdir -p "$d/core" "$d/schema" "$d/vendor"
# The distributor injects only the engine files it actually executes:
# validate.sh (+ validate-input.jq, canonical-json.jq, schema/), sample.sh,
# compare.jq, score.jq and build.jq, plus the shipped-sample example. Device-side
# files (apply.sh) are not part of this package.
# Anything a distributor module passes to jq/sh must be listed below; grep the
# distributor tree for "$BASE / '<file>'" before adding one.
for engine in validate.sh validate-input.jq canonical-json.jq sample.sh \
              compare.jq score.jq build.jq sample-example.json; do
    cp -p "$src/common/core/$engine" "$d/core/$engine"
done
copy_tree "$src/common/schema" "$d/schema"
# Sampling runs from the packaged Xray; jq/curl back the doctor/PATH lookup.
for f in xray-amd64 xray-arm64 jq curl geoip.dat geosite.dat; do
    cp -p "$vendor/distributor/$f" "$d/vendor/$f"
done
chmod 0755 "$d/vendor/xray-amd64" "$d/vendor/xray-arm64" "$d/vendor/jq" "$d/vendor/curl"
printf '%s\n' "$version" > "$d/VERSION"
stage_licenses "$d"
write_bom "$d" distributor
prune_tree "$d"

# ---------- linux ----------
l=$build/proxy-agent-linux-$version
copy_tree "$src/linux" "$l"
# vendor/linux/{amd64,arm64}/ is kept byte-for-byte; bin/install.sh picks the
# directory that matches uname -m.
copy_tree "$vendor/linux" "$l/vendor/linux"
printf '%s\n' "$version" > "$l/VERSION"
stage_licenses "$l"
write_bom "$l" linux
prune_tree "$l"

# ---------- android ----------
a=$build/proxy-agent-android-$version
copy_tree "$src/android" "$a"
copy_tree "$vendor/android/arm64" "$a/vendor/android/arm64"
printf '%s\n' "$version" > "$a/VERSION"
stage_licenses "$a"
write_bom "$a" android
prune_tree "$a"

# ---------- windows ----------
w=$build/proxy-agent-windows-$version
copy_tree "$src/windows" "$w"
copy_tree "$vendor/windows" "$w/vendor/windows"
printf '%s\n' "$version" > "$w/VERSION"
stage_licenses "$w"
write_bom "$w" windows
prune_tree "$w"

# ---------- relay ----------
# Server-side landing package. Same layout as the device packages (scripts at
# the root, VERSION, three-field manifest), but its only binary is Xray: it is
# copied from vendor/linux/<arch>/xray into vendor/relay/<arch>/xray.
r=$build/proxy-relay-$version
copy_tree "$src/relay" "$r"
mkdir -p "$r/vendor/relay/amd64" "$r/vendor/relay/arm64"
cp -p "$vendor/linux/amd64/xray" "$r/vendor/relay/amd64/xray"
cp -p "$vendor/linux/arm64/xray" "$r/vendor/relay/arm64/xray"
chmod 0755 "$r/vendor/relay/amd64/xray" "$r/vendor/relay/arm64/xray"
printf '%s\n' "$version" > "$r/VERSION"
stage_licenses "$r"
# Only Xray ships in this package; drop the licenses of components it lacks.
rm -f "$r/licenses/LICENSE-curl.txt" "$r/licenses/LICENSE-jq-MIT.txt" \
      "$r/licenses/LICENSE-WinSW-MIT.txt"
write_bom "$r" relay
prune_tree "$r"

# ---------- egress ----------
# Controller-side loopback exit for subscription fetches. Same shape as relay:
# scripts at the root, VERSION, three-field manifest, and Xray as the only
# vendored binary (copied from vendor/linux/<arch>/xray).
e=$build/proxy-egress-$version
copy_tree "$src/egress" "$e"
mkdir -p "$e/vendor/egress/amd64" "$e/vendor/egress/arm64"
cp -p "$vendor/linux/amd64/xray" "$e/vendor/egress/amd64/xray"
cp -p "$vendor/linux/arm64/xray" "$e/vendor/egress/arm64/xray"
chmod 0755 "$e/vendor/egress/amd64/xray" "$e/vendor/egress/arm64/xray"
printf '%s\n' "$version" > "$e/VERSION"
stage_licenses "$e"
# Only Xray ships in this package; drop the licenses of components it lacks.
rm -f "$e/licenses/LICENSE-curl.txt" "$e/licenses/LICENSE-jq-MIT.txt" \
      "$e/licenses/LICENSE-WinSW-MIT.txt"
write_bom "$e" egress
prune_tree "$e"

# Forbidden artifacts and orphan files, per staged tree.
for pkg in "$d" "$l" "$a" "$w" "$r" "$e"; do
    scan_paths "$(basename "$pkg")" "$pkg"
done

# Regenerate manifests so the injected engine, vendor, licenses and version
# bumps are covered. Nested manifests (e.g. lib/jq/MANIFEST.sha256) are
# skipped here and are verified on their own after packing.
python3 - "$build" "$version" <<'PY'
import hashlib, json, os, stat, sys
from pathlib import Path

build = Path(sys.argv[1])
version = sys.argv[2]

def sha(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()

def files(root: Path):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in ('.git', '__pycache__'))
        for name in sorted(filenames):
            # 只跳过根级清单；嵌套清单（如 lib/jq/MANIFEST.sha256）是 payload，
            # 必须进 MANIFEST.json，否则 Windows 安装器的未登记文件检查会拒绝。
            if (name == 'MANIFEST.sha256' or name == 'MANIFEST.json') and Path(dirpath) == root:
                continue
            p = Path(dirpath) / name
            yield p.relative_to(root).as_posix(), p

# distributor: "sha256  rel"
d = build / f'proxy-distributor-{version}'
lines = [f'{sha(p)}  {rel}' for rel, p in files(d)]
(d / 'MANIFEST.sha256').write_text('\n'.join(lines) + '\n')

# linux / android / relay: "sha256 mode rel"
for name in (f'proxy-agent-linux-{version}', f'proxy-agent-android-{version}',
             f'proxy-relay-{version}', f'proxy-egress-{version}'):
    root = build / name
    lines = [f'{sha(p)} {stat.S_IMODE(p.stat().st_mode):o} {rel}' for rel, p in files(root)]
    (root / 'MANIFEST.sha256').write_text('\n'.join(lines) + '\n')

# windows: JSON {version, files:[{path,sha256}], binaries:[...]}
root = build / f'proxy-agent-windows-{version}'
old = json.loads((root / 'MANIFEST.json').read_text())
files_json = [{'path': rel, 'sha256': sha(p)} for rel, p in files(root)]
payload = {'version': version, 'files': files_json, 'binaries': old.get('binaries', [])}
(root / 'MANIFEST.json').write_text(json.dumps(payload, indent=2, sort_keys=True) + '\n')
PY

# Self-check every manifest in the staged tree before packing.
(cd "$d" && sha256sum -c --quiet MANIFEST.sha256)
(cd "$l" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --strict --quiet)
(cd "$a" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --strict --quiet)
(cd "$r" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --strict --quiet)
(cd "$e" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --strict --quiet)
python3 - "$w" <<'PY'
import hashlib, json, sys
from pathlib import Path
root = Path(sys.argv[1])
doc = json.loads((root / 'MANIFEST.json').read_text())
if doc.get('version') != (root / 'VERSION').read_text().strip():
    raise SystemExit('windows manifest version does not match VERSION')
for item in doc['files']:
    p = root / item['path']
    h = hashlib.sha256(p.read_bytes()).hexdigest()
    if h != item['sha256']:
        raise SystemExit(f'manifest mismatch: {item["path"]}')
PY

tar -C "$build" -czf "$out/proxy-distributor-$version.tar.gz" "proxy-distributor-$version"
tar -C "$build" -czf "$out/proxy-agent-linux-$version.tar.gz" "proxy-agent-linux-$version"
tar -C "$build" -czf "$out/proxy-agent-android-$version.tar.gz" "proxy-agent-android-$version"
tar -C "$build" -czf "$out/proxy-relay-$version.tar.gz" "proxy-relay-$version"
tar -C "$build" -czf "$out/proxy-egress-$version.tar.gz" "proxy-egress-$version"
(cd "$build" && zip -qr "$out/proxy-agent-windows-$version.zip" "proxy-agent-windows-$version")

# ---------- verify the archives themselves ----------
# Extract into a scratch tree and prove, per package: file set equals the
# staged tree, every manifest entry matches in content and mode, no file is
# unlisted, no forbidden legacy path or junk/runtime directory slipped in.
# Nested manifests are verified on their own inside the extracted tree.
verify=$build/.verify
rm -rf "$verify"
mkdir -p "$verify"
tar -xzf "$out/proxy-distributor-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-agent-linux-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-agent-android-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-relay-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-egress-$version.tar.gz" -C "$verify"
(cd "$verify" && unzip -q "$out/proxy-agent-windows-$version.zip")

# ---------- scan the six actual archives ----------
# The six unpacked archives - the exact bytes that ship - are scanned by path
# and by text content. Every hit prints package:file:line and fails the build.
# Binary files (vendored executables, geo data, archives) are not scanned for
# content; their *paths* are. The only tolerated hits are the explicit ALLOW
# entries below: comments and negative test data that mention a removed name on
# purpose, plus two dead vocabulary constants that no runtime path reads. Each
# entry pins package + file + the *complete* line + the token set that line is
# allowed to carry; a line is tolerated only when it matches in full and carries
# exactly that token set, so one other forbidden token on it (even a substring
# or a spliced name) still fails. An entry that no longer matches its line -
# including a line that lost the token - fails the build instead of widening
# the tolerance silently.
python3 - "$verify" "$version" <<'PY'
import os
import sys
from pathlib import Path

# (name, what it belongs to) - printed with every hit.
FORBIDDEN = (
    ('next/', 'retired vc-next controller tree'),
    ('proxy-central', 'retired central units'),
    ('ansible', 'retired configuration-management transport'),
    ('lockutil', 'retired lock helper'),
    ('handoff', 'retired handoff/recovery protocol'),
    ('guardian', 'retired supervision daemons'),
    ('watchdog', 'retired supervision daemons'),
    ('phone-handoff', 'retired phone handoff script'),
    ('migration.json', 'retired migration marker'),
    ('PLATFORM_MIGRATION', 'retired migration protocol'),
    ('/var/lib/proxy-distributor', 'retired controller state root'),
    ('/var/lib/proxy-manager/secrets', 'retired private source directory'),
    ('pool/state', 'retired pool/state tree'),
)
# The v1.0 inbox claim protocol. A *runtime consumer* must not ship at all;
# comments and negative test data may name the markers only when allow-listed.
MARKERS = ('.ready', '.attempted')

# (package, relative file, complete line, allowed tokens, reason)
#
# The line is compared in full: only the line ending is dropped, never any other
# trailing or leading whitespace. A line with a trailing space or tab is a
# different line and is refused. Each entry must be unique, must carry its
# tokens exactly, and must match exactly one line (0 or 2+ matches fail).
ALLOW = (
    ('agent-linux', 'core/apply.sh',
     """# migration marker, the external rollback hook and the .ready/.attempted inbox""",
     ('.ready', '.attempted'),
     'comment: deprecation stub text of the removed v1.0 consumer'),
    ('agent-linux', 'bin/upgrade.sh',
     """# --locked is only an internal handoff: the inherited lock descriptor must be""",
     ('handoff',), 'comment: inherited file-descriptor handoff, not the retired protocol'),
    ('agent-linux', 'bin/upgrade.sh',
     """pm_fd_is_open "$PM_LOCK_FD" || die 'internal lock handoff missing; refusing to run unlocked'""",
     ('handoff',), 'message: inherited file-descriptor handoff, not the retired protocol'),
    ('agent-windows', 'tests/run_windows_v11_tests.py',
     """    for removed in ('inbox.ready_marker', 'inbox.attempted_marker', 'inbox.files',""",
     ('.ready', '.attempted'),
     'test data: negative assertion that the v1.0 markers are gone'),
    ('agent-windows', 'tests/run_windows_v11_tests.py',
     """        '.ready', 'ready_marker', 'attempted_marker', '.attempted',""",
     ('.ready', '.attempted'),
     'test data: negative assertion that the v1.0 markers are gone'),
    ('agent-android', 'tests/run_android_tests.py',
     """    ('transaction', '-dir'), ('pool/state/', 'handoff'), ('proxy', '-paused'),""",
     ('pool/state', 'handoff'),
     'test data: negative assertion that the retired markers are gone'),
    ('distributor', 'docs/CONTRACT.md',
     """设备包拥有 `<package>/inbox` 与 `<package>/state`。控制器写，agent 消费；两边都不再使用 `.ready` / `.attempted`。""",
     ('.ready', '.attempted'),
     'documentation: states the v1.0 markers are not used'),
    ('distributor', 'lib/contract.py',
     """#: clears ``inbox/.attempted`` only for these, and exits busy otherwise, so a""",
     ('.attempted',), 'comment: explains the retired vocabulary below it'),
    ('distributor', 'lib/contract.py',
     """INBOX_READY = '.ready'""",
     ('.ready',), 'definition only: dead v1.0 constant, no runtime consumer'),
    ('distributor', 'lib/contract.py',
     """INBOX_ATTEMPTED = '.attempted'""",
     ('.attempted',), 'definition only: dead v1.0 constant, no runtime consumer'),
)

PACKAGES = ('distributor', 'agent-linux', 'agent-android', 'agent-windows', 'relay',
            'egress')


def allow_entry_problems(allow):
    """Structural problems in the allow list itself (no tree needed).

    An entry that is not a 5-tuple, names an unknown package, allows no token,
    repeats a token, names a token the scanner does not know, or repeats
    another entry's (package, file, line) triple fails the build: a duplicated
    entry would otherwise silently widen or mask the tolerance.
    """
    hits = []
    known = set(token for token, _owner in FORBIDDEN) | set(MARKERS)
    seen_line = {}
    for position, entry in enumerate(allow):
        if not isinstance(entry, tuple) or len(entry) != 5:
            hits.append('allow-list entry %d is not (package, file, line, tokens, reason)'
                        % position)
            continue
        package, rel, line_text, tokens, _reason = entry
        if package not in PACKAGES:
            hits.append('%s:%s: allow-list entry names unknown package %r'
                        % (package, rel, package))
        key = (package, rel, line_text)
        if key in seen_line:
            hits.append('%s:%s: duplicate allow-list entry %r (first at entry %d)'
                        % (package, rel, str(line_text).strip()[:60], seen_line[key]))
        else:
            seen_line[key] = position
        if not tokens:
            hits.append('%s:%s: allow-list entry for %r allows no token'
                        % (package, rel, str(line_text).strip()[:60]))
        seen_token = set()
        for token in tokens:
            if token in seen_token:
                hits.append('%s:%s: allow-list entry for %r repeats token %r'
                            % (package, rel, str(line_text).strip()[:60], token))
            seen_token.add(token)
            if token not in known:
                hits.append('%s:%s: allow-list entry for %r names unknown token %r'
                            % (package, rel, str(line_text).strip()[:60], token))
    return hits


def is_text(data):
    if b'\x00' in data[:8192]:
        return False
    try:
        data.decode('utf-8')
    except UnicodeDecodeError:
        return False
    return True


def scan(verify, version, allow=ALLOW):
    """Scan the six unpacked archives. Returns (hits, allowed, scanned, binaries)."""
    verify = Path(verify)
    allowed = []
    hits = allow_entry_problems(allow)
    used = [0] * len(allow)
    scanned = 0
    binaries = 0
    by_line = {}
    for position, entry in enumerate(allow):
        if isinstance(entry, tuple) and len(entry) == 5:
            by_line.setdefault((entry[0], entry[1], entry[2]), []).append(position)

    def find_allowance(label, rel, line):
        """(index, entry) for the allow entry covering this exact line, else None."""
        positions = by_line.get((label, rel, line))
        if not positions:
            return None, None
        if len(positions) > 1:
            return 'ambiguous', None
        return positions[0], allow[positions[0]]

    def check_line(label, rel, lineno, line, low, comment):
        reported = set(token for token, _owner in FORBIDDEN if token.lower() in low)
        for marker in MARKERS:
            if marker in low:
                reported.add(marker)
        if not reported:
            return
        position, entry = find_allowance(label, rel, line)
        if position == 'ambiguous':
            hits.append('%s:%s:%d: line matches more than one allow-list entry: %s'
                        % (label, rel, lineno, line.strip()[:160]))
            return
        if entry is None:
            owners = dict(FORBIDDEN)
            for token in sorted(reported):
                if token in MARKERS:
                    if comment:
                        hits.append('%s:%s:%d: unlisted comment naming %r: %s'
                                    % (label, rel, lineno, token, line.strip()[:160]))
                    else:
                        hits.append('%s:%s:%d: RUNTIME CONSUMER of the v1.0 inbox marker '
                                    '%r: %s' % (label, rel, lineno, token, line.strip()[:160]))
                else:
                    hits.append('%s:%s:%d: forbidden text %r (%s): %s'
                                % (label, rel, lineno, token, owners[token],
                                   line.strip()[:160]))
            return
        used[position] += 1
        permitted = set(entry[3])
        extra = sorted(reported - permitted)
        missing = sorted(permitted - reported)
        if extra:
            hits.append('%s:%s:%d: allow-listed line carries %r outside its allow set %r: %s'
                        % (label, rel, lineno, ','.join(extra), ','.join(sorted(permitted)),
                           line.strip()[:160]))
        if missing:
            hits.append('%s:%s:%d: allow-list entry expects %r but the line does not carry them: %s'
                        % (label, rel, lineno, ','.join(missing), line.strip()[:160]))
        if not extra and not missing:
            allowed.append('%s:%s:%d: %s -- %s'
                           % (label, rel, lineno, ','.join(sorted(reported)), entry[4]))

    for label in PACKAGES:
        pkg = 'proxy-%s-%s' % (label, version)
        root = verify / pkg
        if not root.is_dir():
            hits.append('%s: package missing from the extraction' % label)
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames.sort()
            for name in sorted(filenames):
                path = Path(dirpath) / name
                rel = path.relative_to(root).as_posix()
                low_rel = rel.lower()
                for token, owner in FORBIDDEN:
                    if token.lower() in low_rel:
                        hits.append('%s:%s: forbidden path token %r (%s)'
                                    % (label, rel, token, owner))
                for marker in MARKERS:
                    if marker in low_rel:
                        hits.append('%s:%s: shipped v1.0 inbox marker file'
                                    % (label, rel))
                try:
                    data = path.read_bytes()
                except OSError:
                    continue
                if not is_text(data):
                    binaries += 1
                    continue
                scanned += 1
                text = data.decode('utf-8')
                # Split on "\n" only and drop one trailing "\r": the compared
                # unit is the complete line, so a trailing space, tab or any
                # other whitespace makes it a different line.
                for lineno, line in enumerate(text.split('\n'), 1):
                    if line.endswith('\r'):
                        line = line[:-1]
                    check_line(label, rel, lineno, line, line.lower(),
                               line.lstrip().startswith(('#', '//', '*', '<!--', ';')))

    # The retired v1.0 inbox consumer is gone from every package. Assert it on
    # the one path it used to live at instead of trusting the generic marker
    # scan: no archived core/apply.sh may claim, rename or test an inbox marker.
    for label in PACKAGES:
        stub = verify / ('proxy-%s-%s' % (label, version)) / 'core' / 'apply.sh'
        if not stub.is_file():
            continue
        body = stub.read_text(errors='replace')
        for needle in ('$inbox/.ready', 'inbox/.attempted', 'mv -nT'):
            if needle in body:
                hits.append('%s:core/apply.sh: still consumes the v1.0 inbox (%r)'
                            % (label, needle))

    for index, (pkg, rel, line_text, _tokens, _reason) in enumerate(allow):
        if used[index] != 1:
            hits.append('%s:%s: allow-list entry %r matched %d line(s), expected 1'
                        % (pkg, rel, str(line_text).strip()[:80], used[index]))
    return hits, allowed, scanned, binaries


def main(argv):
    hits, allowed, scanned, binaries = scan(argv[1], argv[2])
    print('archive-content scan: %d text files scanned, %d binaries skipped'
          % (scanned, binaries))
    print('archive-content scan: %d allow-listed line(s):' % len(allowed))
    for line in allowed:
        print('  allowed %s' % line)
    if hits:
        print('archive-content scan: %d hit(s)' % len(hits), file=sys.stderr)
        for line in hits:
            print('HIT: ' + line, file=sys.stderr)
        return 1
    print('archive-content scan: 6 packages clean (0 hits, no v1.0 inbox consumer)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
PY

python3 - "$build" "$verify" "$version" <<'PY'
import hashlib, json, os, stat, subprocess, sys
from pathlib import Path

build = Path(sys.argv[1])
verify = Path(sys.argv[2])
version = sys.argv[3]
ROOT_MANIFESTS = {'MANIFEST.sha256', 'MANIFEST.json'}
FORBIDDEN = ['next/', 'ansible', 'proxy-central', 'lockutil', 'handoff', 'guardian',
             'watchdog', 'phone-handoff', 'migration.json', 'PLATFORM_MIGRATION',
             '/var/lib/proxy-distributor', '/var/lib/proxy-manager/secrets',
             'pool/state', '.ready', '.attempted']
fail = []

def sha(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()

def tree(root: Path):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in filenames:
            p = Path(dirpath) / name
            out[p.relative_to(root).as_posix()] = p
    return out

def parse(root: Path):
    entries = {}
    if (root / 'MANIFEST.sha256').exists():
        for line in (root / 'MANIFEST.sha256').read_text().splitlines():
            parts = line.split()
            if len(parts) == 3:
                entries[parts[2]] = (parts[0], int(parts[1], 8))
            elif len(parts) == 2:
                entries[parts[1]] = (parts[0], None)
            elif parts:
                fail.append(f'{root.name}: bad manifest line: {line!r}')
        return entries
    doc = json.loads((root / 'MANIFEST.json').read_text())
    return {i['path']: (i['sha256'], None) for i in doc['files']}

names = [f'proxy-{kind}-{version}' for kind in
         ('distributor', 'agent-linux', 'agent-android', 'agent-windows', 'relay',
          'egress')]

for name in names:
    staged = build / name
    archived = verify / name
    if not archived.is_dir():
        fail.append(f'{name}: not present after extraction')
        continue
    entries = parse(staged)
    want = tree(staged)
    got = tree(archived)

    # 1. archive content == staged tree (both directions, bytes and mode)
    for rel, p in got.items():
        if rel not in want:
            fail.append(f'{name}: file not in staged tree: {rel}')
            continue
        if sha(p) != sha(want[rel]):
            fail.append(f'{name}: content differs from staged tree: {rel}')
        if stat.S_IMODE(p.stat().st_mode) != stat.S_IMODE(want[rel].stat().st_mode):
            fail.append(f'{name}: mode differs from staged tree: {rel}')
    for rel in want:
        if rel not in got:
            fail.append(f'{name}: missing from archive: {rel}')

    # 2. manifest entries: present, right bytes, right mode
    for rel, (digest, mode) in entries.items():
        p = archived / rel
        if not p.is_file():
            fail.append(f'{name}: manifest names a missing file: {rel}')
            continue
        if sha(p) != digest:
            fail.append(f'{name}: manifest sha256 mismatch: {rel}')
        if mode is not None and stat.S_IMODE(p.stat().st_mode) != mode:
            fail.append(f'{name}: manifest mode mismatch: {rel}')

    # 2b. VERSION metadata inside the archive must equal the build version.
    version_file = archived / 'VERSION'
    if not version_file.is_file():
        fail.append(f'{name}: VERSION missing from archive')
    elif version_file.read_text().strip() != version:
        fail.append(f'{name}: VERSION is {version_file.read_text().strip()!r}, expected {version!r}')

    # 3. no unlisted file in the archive (nested manifests excluded)
    nested = set()
    for dp, _, fn in os.walk(archived):
        for f in fn:
            if f == 'MANIFEST.sha256' and Path(dp) != archived:
                nested.add((Path(dp) / f).relative_to(archived).as_posix())
    for rel in got:
        if rel in ROOT_MANIFESTS or rel in nested:
            continue
        if rel not in entries:
            fail.append(f'{name}: unlisted file in archive: {rel}')

    # 4. junk, runtime directories, empty directories, forbidden legacy paths
    for rel in got:
        parts = rel.split('/')
        if '__pycache__' in parts or rel.endswith(('.pyc', '.bak')) or parts[-1] == '.DS_Store':
            fail.append(f'{name}: junk file in archive: {rel}')
        if parts[0] in ('state', 'logs') or any(p in ('state', 'logs') for p in parts[:-1]):
            fail.append(f'{name}: runtime directory in archive: {rel}')
        low = rel.lower()
        for token in FORBIDDEN:
            if token in low:
                fail.append(f'{name}: forbidden path token {token!r} in {rel}')
    for dp, dn, fn in os.walk(archived):
        if not dn and not fn:
            fail.append(f'{name}: empty directory in archive: {Path(dp).relative_to(archived)}')

    # 5. nested manifests verified on their own
    for rel in sorted(nested):
        d = (archived / rel).parent
        r = subprocess.run(['sha256sum', '-c', '--quiet', 'MANIFEST.sha256'], cwd=d)
        if r.returncode != 0:
            fail.append(f'{name}: nested manifest check failed: {rel}')

if fail:
    for line in fail:
        print('FAIL: ' + line, file=sys.stderr)
    raise SystemExit(1)
print('archive verification: 6 packages OK; forbidden-path scan: 0')
PY

rm -rf "$verify"

(cd "$out" && sha256sum *.tar.gz *.zip > SHA256SUMS)
(cd "$out" && sha256sum -c SHA256SUMS)

# Size budget: the distributor archive must stay under 120 MiB.
dist_archive=$(ls "$out"/proxy-distributor-*.tar.gz)
dist_bytes=$(wc -c < "$dist_archive")
dist_limit=$((120 * 1024 * 1024))
if [ "$dist_bytes" -gt "$dist_limit" ]; then
    echo "build: distributor archive exceeds 120 MiB ($dist_bytes bytes)" >&2
    exit 1
fi

# Print each artifact's archive and unpacked size so the vendored-binary cost
# is visible per build.
printf 'proxy-package: artifact sizes (archive / unpacked)\n'
for artifact in "$out"/proxy-distributor-*.tar.gz "$out"/proxy-agent-linux-*.tar.gz \
    "$out"/proxy-agent-android-*.tar.gz "$out"/proxy-relay-*.tar.gz \
    "$out"/proxy-egress-*.tar.gz "$out"/proxy-agent-windows-*.zip; do
    bytes=$(wc -c < "$artifact")
    case $artifact in
        *.tar.gz) unpacked=$(gzip -dc "$artifact" | wc -c) ;;
        *.zip) unpacked=$(unzip -l "$artifact" | awk '/files$/ {print $1}') ;;
    esac
    printf '  %-44s %6s MiB archive  %6s MiB unpacked\n' "$(basename "$artifact")" \
        "$(awk -v b="$bytes" 'BEGIN{printf "%.1f", b/1048576}')" \
        "$(awk -v b="$unpacked" 'BEGIN{printf "%.1f", b/1048576}')"
done
ls -l "$out"
