#!/bin/sh
# Build the four delivery artifacts from deliver/src into deliver/out.
# Each artifact is self-contained: distributor bundles the engine core it
# executes; Linux/Android already ship core+schema; Windows ships lib/jq.
#
# The three device packages also carry the pre-built binaries and geo data under
# vendor/ (Xray-core, jq, curl, WinSW). They are shipped verbatim so a device
# install needs no network and no operator-supplied -BinarySource. Size on disk
# grows by roughly the vendored bytes: linux ~126 MB (both arches), android
# ~66 MB, windows ~81 MB before compression; the gzip/zip archives land at about
# 41 MB, 21 MB and 29 MB. Every package carries THIRD-PARTY-LICENSES.md in its
# root.
#
# The build sanitises the staged trees (no __pycache__, *.pyc, *.bak,
# .DS_Store, empty directories, no runtime state/logs), regenerates the
# per-package manifests, then verifies the produced archives by extracting
# them into a scratch directory and checking every file, its mode and the
# exact file set against the manifests before signing out/SHA256SUMS.
set -eu
here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
src=$here/src
out=$here/out
build=$here/.build
version=1.0.0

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

# ---------- distributor ----------
d=$build/proxy-distributor-$version
copy_tree "$src/distributor" "$d"
mkdir -p "$d/core" "$d/schema"
# The distributor injects only the engine files it actually executes:
# validate.sh (+ validate-input.jq, canonical-json.jq, schema/), sample.sh,
# score.jq and build.jq, plus the shipped-sample example. Device-side files
# (apply.sh, check-pools.sh) are not part of this package.
# Anything a distributor module passes to jq/sh must be listed below; grep the
# distributor tree for "$BASE / '<file>'" before adding one. lib/v2/refresh.py
# is a vendored device-local module that no bin/ entry imports, so its
# check-pools.sh reference is not shipped here.
for engine in validate.sh validate-input.jq canonical-json.jq sample.sh \
              score.jq build.jq sample-example.json; do
    cp -p "$src/common/core/$engine" "$d/core/$engine"
done
copy_tree "$src/common/schema" "$d/schema"
printf '%s\n' "$version" > "$d/VERSION"
prune_tree "$d"

# ---------- linux ----------
l=$build/proxy-agent-linux-$version
copy_tree "$src/linux" "$l"
# vendor/linux/{amd64,arm64}/ is kept byte-for-byte; bin/install.sh picks the
# directory that matches uname -m.
copy_tree "$here/vendor/linux" "$l/vendor/linux"
printf '%s\n' "$version" > "$l/VERSION"
prune_tree "$l"

# ---------- android ----------
a=$build/proxy-agent-android-$version
copy_tree "$src/android" "$a"
copy_tree "$here/vendor/android/arm64" "$a/vendor/android/arm64"
printf '%s\n' "$version" > "$a/VERSION"
prune_tree "$a"

# ---------- windows ----------
w=$build/proxy-agent-windows-$version
copy_tree "$src/windows" "$w"
copy_tree "$here/vendor/windows" "$w/vendor/windows"
printf '%s\n' "$version" > "$w/VERSION"
prune_tree "$w"

# ---------- third-party notices ----------
# Names, versions and licenses only; no license text is copied. Identical in
# every package so the notice travels with whichever artifact is shipped.
licenses=$(mktemp) || { echo 'build: cannot stage licenses' >&2; exit 1; }
cat > "$licenses" <<'EOF'
# Third-party licenses

This bundle redistributes the third-party programs listed below. Only the
component name, the version shipped under vendor/, its license and the upstream
project are recorded here; the full license texts are not reproduced. Obtain the
complete texts from the upstream projects.

| Component  | Version | License                | Upstream |
|------------|---------|------------------------|----------|
| Xray-core  | 26.3.27 | MPL-2.0                | https://github.com/XTLS/Xray-core |
| jq         | 1.7     | MIT                    | https://github.com/jqlang/jq |
| curl       | 8.5.0   | MIT (curl license)     | https://curl.se/ |
| WinSW      | 2.12.0  | MIT                    | https://github.com/winsw/winsw |

The geoip.dat and geosite.dat data files are redistributed with Xray-core for use
as its geo assets; see the Xray-core project above for their upstream source.
EOF
for pkg in "$d" "$l" "$a" "$w"; do
    cp -p "$licenses" "$pkg/THIRD-PARTY-LICENSES.md"
    chmod 0644 "$pkg/THIRD-PARTY-LICENSES.md"
done
rm -f -- "$licenses"

# Regenerate manifests so the injected engine and version bumps are covered.
# Nested manifests (e.g. lib/jq/MANIFEST.sha256) are skipped here and are
# verified on their own after packing.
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
            if name == 'MANIFEST.sha256' or name == 'MANIFEST.json':
                continue
            p = Path(dirpath) / name
            yield p.relative_to(root).as_posix(), p

# distributor: "sha256  rel"
d = build / f'proxy-distributor-{version}'
lines = [f'{sha(p)}  {rel}' for rel, p in files(d)]
(d / 'MANIFEST.sha256').write_text('\n'.join(lines) + '\n')

# linux / android: "sha256 mode rel"
for name in (f'proxy-agent-linux-{version}', f'proxy-agent-android-{version}'):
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
(cd "$l" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --quiet)
(cd "$a" && awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --quiet)
python3 - "$w" <<'PY'
import hashlib, json, sys
from pathlib import Path
root = Path(sys.argv[1])
doc = json.loads((root / 'MANIFEST.json').read_text())
for item in doc['files']:
    p = root / item['path']
    h = hashlib.sha256(p.read_bytes()).hexdigest()
    if h != item['sha256']:
        raise SystemExit(f'manifest mismatch: {item["path"]}')
PY

tar -C "$build" -czf "$out/proxy-distributor-$version.tar.gz" "proxy-distributor-$version"
tar -C "$build" -czf "$out/proxy-agent-linux-$version.tar.gz" "proxy-agent-linux-$version"
tar -C "$build" -czf "$out/proxy-agent-android-$version.tar.gz" "proxy-agent-android-$version"
(cd "$build" && zip -qr "$out/proxy-agent-windows-$version.zip" "proxy-agent-windows-$version")

# ---------- verify the archives themselves ----------
# Extract into a scratch tree and prove, per package: file set equals the
# staged tree, every manifest entry matches in content and mode, no file is
# unlisted, and no junk/runtime directory slipped in. Nested manifests are
# verified on their own inside the extracted tree.
verify=$build/.verify
rm -rf "$verify"
mkdir -p "$verify"
tar -xzf "$out/proxy-distributor-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-agent-linux-$version.tar.gz" -C "$verify"
tar -xzf "$out/proxy-agent-android-$version.tar.gz" -C "$verify"
(cd "$verify" && unzip -q "$out/proxy-agent-windows-$version.zip")

python3 - "$build" "$verify" "$version" <<'PY'
import hashlib, json, os, stat, subprocess, sys
from pathlib import Path

build = Path(sys.argv[1])
verify = Path(sys.argv[2])
version = sys.argv[3]
ROOT_MANIFESTS = {'MANIFEST.sha256', 'MANIFEST.json'}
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
         ('distributor', 'agent-linux', 'agent-android', 'agent-windows')]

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

    # 4. junk, runtime directories, empty directories
    for rel in got:
        parts = rel.split('/')
        if '__pycache__' in parts or rel.endswith(('.pyc', '.bak')) or parts[-1] == '.DS_Store':
            fail.append(f'{name}: junk file in archive: {rel}')
        if parts[0] in ('state', 'logs') or any(p in ('state', 'logs') for p in parts[:-1]):
            fail.append(f'{name}: runtime directory in archive: {rel}')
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
print('archive verification: 4 packages OK')
PY

rm -rf "$verify"

(cd "$out" && sha256sum *.tar.gz *.zip > SHA256SUMS)
(cd "$out" && sha256sum -c SHA256SUMS)
# Print each artifact's size so the vendored-binary cost is visible per build.
printf 'proxy-package: artifact sizes\n'
for artifact in "$out"/proxy-distributor-*.tar.gz "$out"/proxy-agent-linux-*.tar.gz \
    "$out"/proxy-agent-android-*.tar.gz "$out"/proxy-agent-windows-*.zip; do
    bytes=$(wc -c < "$artifact")
    printf '  %-44s %8s KiB (%s bytes)\n' "$(basename "$artifact")" \
        "$((bytes / 1024))" "$bytes"
done
ls -l "$out"
