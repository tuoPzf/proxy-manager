#!/bin/sh
# Install the distributor package and initialize a fresh installation.
#
# One command does three things: it installs the package, it generates the
# host configuration, and it writes the small set of operator inputs a new
# installation needs (one subscription URL, its device inventory and the rules
# document). After it returns, ``bin/doctor`` can check the installation; no
# timer is enabled or started.
#
# The script is transactional:
#
#   1. validate - configuration, operator inputs, interpreter, dependencies,
#                  manifest, engine assets and the target (nothing is written
#                  outside the private temp files).
#   2. stage     - copy the package, generate lib/generated and render the units
#                  into a private 0700 staging directory inside the root, then
#                  verify the staged tree against MANIFEST.sha256.
#   3. commit    - move every staged file into place with one mv per file.
#   4. init      - create the state tree (refusing an existing one) and write
#                  config.json, devices.json, rules.json and the sources tree.
#   5. record    - write <root>/state/installed.json.
#
# A failure before step 3 leaves the root as it was. A failure during or after
# step 3 removes everything this run committed (exit 3), or reports the exact
# paths that could not be removed (exit 4).
set -eu
umask 022
export PYTHONDONTWRITEBYTECODE=1

here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
version=$(cat "$here/VERSION")

usage() {
    cat <<'EOF'
Usage: install.sh [--root DIR] [--state DIR] [--config FILE] [--units DIR]
                  [--python BIN] [--subscription-file FILE|-]
                  [--device SPEC ...] [--rules-file FILE] [--dry-run]

The subscription URL is read from --subscription-file or, when that is omitted
or "-", from stdin. A URL is never accepted as a bare argument.

--device may be repeated. Each SPEC is a comma-separated set of:
  id=..,platform=linux|android|windows,host=..,port=..,user=..,key=..,
  sudo=yes|su=yes|admin=yes[,enabled=no][,health_port=N][,proxy_command=..]

Without --rules-file the packaged default rules are installed. A state
directory that already exists is refused; remove it deliberately before
re-initializing.

Exit codes: 0 installed, 1 precondition or verification failure (nothing
committed), 2 usage error, 3 commit failed and rolled back, 4 commit failed and
the rollback is incomplete (the printed paths must be removed by hand).
EOF
}

PY=$(command -v python3 || true)
if [ -z "$PY" ]; then
    echo 'python3 is required' >&2
    exit 1
fi

# The example configuration is the only source of defaults.
default() {
    "$PY" "$here/lib/config.py" --defaults --key "$1"
}

root= state= config= units= python_bin= sub_file= rules_file= dry=0
devices=

while [ "$#" -gt 0 ]; do
    case $1 in
        --root) root=$2; shift 2 ;;
        --state) state=$2; shift 2 ;;
        --config) config=$2; shift 2 ;;
        --units) units=$2; shift 2 ;;
        --python) python_bin=$2; shift 2 ;;
        --subscription-file) sub_file=$2; shift 2 ;;
        --device) devices="$devices$2
"; shift 2 ;;
        --rules-file) rules_file=$2; shift 2 ;;
        --dry-run) dry=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
        *)
            case $1 in
                http://*|https://*)
                    echo 'a subscription URL is not accepted as an argument; use --subscription-file or stdin' >&2 ;;
                *) echo "Unexpected argument: $1" >&2 ;;
            esac
            usage >&2
            exit 2 ;;
    esac
done

[ -n "$root" ] || root=$(default install.root)
[ -n "$state" ] || state=$(default install.state)
[ -n "$config" ] || config=$(default install.config)
[ -n "$units" ] || units=$(default install.units)
[ -n "$python_bin" ] || python_bin=$(default python)
example_units=$(default install.units)

# ---- rollback state -------------------------------------------------------
stage= temp_config= temp_sub= device_file= tmpdir= committed_paths= made_dirs= record_files= record_units=
created_config=0 created_root=0 created_state=0 phase=validate

rollback() {
    complete=1
    if [ -n "$committed_paths" ]; then
        reversed=$(printf '%s\n' "$committed_paths" | sed '/^$/d;1!G;h;$!d') || reversed=
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            [ -e "$path" ] || [ -L "$path" ] || continue
            rm -f -- "$path" 2>/dev/null || :
            [ ! -e "$path" ] && [ ! -L "$path" ] || complete=0
        done <<EOF
$reversed
EOF
    fi
    if [ "$created_state" = 1 ] && [ -n "$state" ] && [ -d "$state" ]; then
        rm -rf -- "$state" 2>/dev/null || complete=0
    fi
    if [ "$created_config" = 1 ] && [ -n "$config" ] && [ -f "$config" ]; then
        rm -f -- "$config" 2>/dev/null || complete=0
    fi
    if [ -n "$made_dirs" ]; then
        reversed=$(printf '%s\n' "$made_dirs" | sed '/^$/d;1!G;h;$!d') || reversed=
        while IFS= read -r dir; do
            [ -n "$dir" ] || continue
            rmdir -- "$dir" 2>/dev/null || :
        done <<EOF
$reversed
EOF
    fi
    if [ -n "$stage" ] && [ -d "$stage" ]; then
        rm -rf -- "$stage" 2>/dev/null || complete=0
    fi
    for tmp in "$temp_config" "$temp_sub" "$device_file"; do
        [ -n "$tmp" ] && [ -f "$tmp" ] && { rm -f -- "$tmp" 2>/dev/null || complete=0; }
    done
    if [ -n "$tmpdir" ] && [ -d "$tmpdir" ]; then
        rm -rf -- "$tmpdir" 2>/dev/null || complete=0
    fi
    if [ "$created_root" = 1 ] && [ -n "$root" ] && [ -d "$root" ]; then
        rmdir -- "$root" 2>/dev/null || :
    fi
    [ "$complete" = 1 ]
}

on_exit() {
    rc=$?
    trap - EXIT HUP INT TERM
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
        if [ "$phase" = validate ] || [ "$phase" = stage ]; then
            rollback >/dev/null 2>&1 || true
        elif rollback; then
            echo "install failed (phase: $phase); every committed file was removed" >&2
            rc=3
        else
            echo "install failed (phase: $phase) and the rollback is incomplete." >&2
            echo "remove the remaining files by hand before retrying." >&2
            rc=4
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 1' HUP INT TERM

# ---- operator inputs (nothing is echoed) ---------------------------------
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/pd-init.XXXXXXXX") || { echo 'cannot create temp directory' >&2; exit 1; }
chmod 0700 "$tmpdir"
temp_config=$tmpdir/config.json
temp_sub=$tmpdir/subscription

if [ -n "$sub_file" ] && [ "$sub_file" != - ]; then
    "$PY" "$here/lib/initctl.py" read-subscription --file "$sub_file" --out "$temp_sub"
elif [ -z "$sub_file" ] && [ -t 0 ]; then
    echo 'a subscription is required: --subscription-file FILE or pipe the URL on stdin' >&2
    exit 2
else
    "$PY" "$here/lib/initctl.py" read-subscription --stdin --out "$temp_sub"
fi

if [ -n "$devices" ]; then
    device_file=$tmpdir/devices
    printf '%s' "$devices" > "$device_file"
    chmod 0600 "$device_file"
fi

# ---- 1. validate ----------------------------------------------------------
"$PY" "$here/lib/initctl.py" build-config \
    --example "$here/config/config.example.json" \
    --schema "$here/config/config.schema.json" \
    --root "$root" --state "$state" --config "$config" --units "$units" \
    --python "$python_bin" --out "$temp_config" >/dev/null

"$PY" "$here/lib/config.py" --config "$temp_config" --schema "$here/config/config.schema.json" --validate >/dev/null

[ -x "$python_bin" ] || { echo "python interpreter is not executable: $python_bin" >&2; exit 1; }
"$python_bin" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' ||
    { echo 'python 3.8 or newer is required' >&2; exit 1; }

missing=0
for tool in jq ssh scp sha256sum flock curl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing dependency: $tool" >&2; missing=1; }
done
[ "$missing" -eq 0 ] || exit 1
"$python_bin" -c 'import yaml' 2>/dev/null ||
    echo 'warning: PyYAML is absent; only Clash YAML sources need it, share-link sources do not' >&2
command -v systemctl >/dev/null 2>&1 || echo 'warning: systemctl not found; units are rendered but not reloaded' >&2

# Engine assets come from this package (relative engine paths). An asset the
# package itself ships is installed in the same commit, so it is checked in the
# source tree as well.
for key in engine.validate engine.sample engine.score engine.jq_lib; do
    path=$("$PY" "$here/lib/config.py" --config "$temp_config" --schema "$here/config/config.schema.json" --resolve "$key")
    [ -e "$path" ] && continue
    case $path in
        "$root"/*) [ -e "$here/${path#"$root"/}" ] && continue ;;
    esac
    echo "warning: engine asset not found: $key = $path" >&2
done

# The state tree must not exist yet, and every operator input is valid against
# the very schemas the controller uses. Nothing is written here.
set -- init-state --config "$temp_config" --subscription-file "$temp_sub" \
    --default-rules "$here/config/rules.default.json" \
    --validate-sh "$here/core/validate.sh" --dry-run
if [ -n "$device_file" ]; then
    set -- "$@" --device-file "$device_file"
fi
if [ -n "$rules_file" ]; then
    set -- "$@" --rules-file "$rules_file"
fi
"$PY" "$here/lib/initctl.py" "$@" >/dev/null

if [ -e "$root/state/installed.json" ]; then
    echo "an installation already exists at $root; use upgrade.sh" >&2
    exit 1
fi
if [ -e "$config" ]; then
    echo "a configuration already exists at $config; refusing to re-initialize" >&2
    exit 1
fi

# Verify the source tree before touching the target.
( cd "$here" && sha256sum -c MANIFEST.sha256 >/dev/null ) ||
    { echo 'package manifest verification failed' >&2; exit 1; }

service_name=$("$PY" "$here/lib/config.py" --config "$temp_config" --get units.service)
timer_name=$("$PY" "$here/lib/config.py" --config "$temp_config" --get units.timer)

while read -r _hash rel; do
    if [ -e "$root/$rel" ] || [ -L "$root/$rel" ]; then
        echo "target already exists: $root/$rel" >&2
        exit 1
    fi
done < "$here/MANIFEST.sha256"
for rel in lib/generated/shell.env lib/generated/contract.ps1; do
    if [ -e "$root/$rel" ] || [ -L "$root/$rel" ]; then
        echo "target already exists: $root/$rel" >&2
        exit 1
    fi
done
for unit in "$units/$service_name" "$units/$timer_name"; do
    if [ -e "$unit" ] || [ -L "$unit" ]; then
        echo "target already exists: $unit" >&2
        exit 1
    fi
done

if [ "$dry" -eq 1 ]; then
    echo "dry run: would install version $version"
    echo "  root   : $root"
    echo "  state  : $state"
    echo "  config : $config"
    echo "  units  : $units"
    echo "  python : $python_bin"
    echo "  files  : $(wc -l < "$here/MANIFEST.sha256")"
    rm -rf -- "$tmpdir"
    tmpdir=
    exit 0
fi

if [ -L "$root" ] || { [ -e "$root" ] && [ ! -d "$root" ]; }; then
    echo "installation root is not a plain directory: $root" >&2
    exit 1
fi
if [ ! -d "$root" ]; then
    mkdir -p "$root"
    created_root=1
fi

# ---- 2. stage -------------------------------------------------------------
phase=stage
stage=$(mktemp -d "$root/.install-stage.XXXXXXXX") || { echo 'cannot create staging directory' >&2; exit 1; }
chmod 0700 "$stage"

staged_file() { # REL MODE
    rel=$1
    mode=$2
    mkdir -p "$(dirname "$stage/$rel")"
    install -m "$mode" "$here/$rel" "$stage/$rel"
}

# Payload modes: entrypoints and the vendored executables stay executable;
# everything else is a plain data file. The sampler binaries live either flat
# (distributor: vendor/xray-<arch>) or below a platform/arch directory (device
# packages: vendor/<os>/<arch>/xray), so both shapes are covered.
payload_mode() { # REL
    case $1 in
        bin/*|*.sh) printf '0755' ;;
        vendor/*/xray*|vendor/*/jq*|vendor/*/curl*) printf '0755' ;;
        vendor/xray*|vendor/jq|vendor/curl) printf '0755' ;;
        *) printf '0644' ;;
    esac
}
while read -r _hash rel; do
    staged_file "$rel" "$(payload_mode "$rel")"
done < "$here/MANIFEST.sha256"

"$python_bin" "$here/lib/generate.py" --config "$temp_config" --root "$stage" >/dev/null
"$python_bin" "$here/lib/generate.py" --config "$temp_config" --root "$stage" --check >/dev/null

render_unit() { # TEMPLATE OUT
    on_boot=$("$PY" "$here/lib/config.py" --config "$temp_config" --get schedule.on_boot)
    period=$("$PY" "$here/lib/config.py" --config "$temp_config" --get schedule.period)
    random_delay=$("$PY" "$here/lib/config.py" --config "$temp_config" --get schedule.random_delay)
    timeout_start=$("$PY" "$here/lib/config.py" --config "$temp_config" --get schedule.timeout_start)
    timeout_stop=$("$PY" "$here/lib/config.py" --config "$temp_config" --get schedule.timeout_stop)
    sed -e "s|@INSTALL_ROOT@|$root|g" -e "s|@PYTHON@|$python_bin|g" \
        -e "s|@CONFIG@|$config|g" -e "s|@STATE@|$state|g" \
        -e "s|@ON_BOOT@|$on_boot|g" -e "s|@PERIOD@|$period|g" \
        -e "s|@RANDOM_DELAY@|$random_delay|g" \
        -e "s|@TIMEOUT_START@|$timeout_start|g" -e "s|@TIMEOUT_STOP@|$timeout_stop|g" \
        -e "s|@SERVICE@|$service_name|g" "$1" > "$2"
    chmod 0644 "$2"
}

mkdir -p "$stage/.units"
render_unit "$here/systemd/proxy-distributor.service.in" "$stage/.units/$service_name"
render_unit "$here/systemd/proxy-distributor.timer.in" "$stage/.units/$timer_name"

if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze verify "$stage/.units/$service_name" "$stage/.units/$timer_name" >/dev/null 2>&1 ||
        echo 'warning: systemd-analyze verify reported a problem with the rendered units' >&2
fi

cp "$here/MANIFEST.sha256" "$stage/MANIFEST.sha256"
( cd "$stage" && sha256sum -c MANIFEST.sha256 >/dev/null ) ||
    { echo 'staged tree verification failed' >&2; exit 1; }
rm -f "$stage/MANIFEST.sha256"

# Vendored sampler self-check. The control-side sampler must be executable in
# the installed layout, not just present: a package that ships the binary
# without the executable bit would install a distributor whose every sampling
# run fails. The check runs on the staged copy so a failure commits nothing.
vendor_arch=$(uname -m 2>/dev/null || echo unknown)
case $vendor_arch in
    x86_64|amd64) vendor_arch=amd64 ;;
    aarch64|arm64) vendor_arch=arm64 ;;
    *) vendor_arch= ;;
esac

sampler_check() { # ROOT PHASE
    _sc_root=$1
    _sc_phase=$2
    if [ ! -d "$_sc_root/vendor" ]; then
        if [ "$_sc_phase" = staged ]; then
            echo 'install: vendor-missing: the package ships no vendor/ directory; the sampler self-check was skipped' >&2
        fi
        return 0
    fi
    if [ -z "$vendor_arch" ]; then
        echo "install: vendor-arch-unknown: cannot map $(uname -m) to xray-amd64/xray-arm64; the sampler self-check was skipped" >&2
        return 0
    fi
    _sc_bin=$_sc_root/vendor/xray-$vendor_arch
    if [ ! -f "$_sc_bin" ]; then
        echo "install: vendor-xray-missing: $_sc_bin" >&2
        return 1
    fi
    if [ ! -x "$_sc_bin" ]; then
        echo "install: vendor-xray-not-executable: $_sc_bin" >&2
        return 1
    fi
    if ! "$_sc_bin" --version >/dev/null 2>&1; then
        echo "install: vendor-xray-selfcheck-failed: $_sc_bin --version" >&2
        return 1
    fi
    return 0
}

sampler_check "$stage" staged ||
    { echo 'install: refusing to commit: the vendored sampler does not run' >&2; exit 1; }

# ---- 3. commit ------------------------------------------------------------
phase=commit

ensure_dir() { # DIR
    dir=$1
    [ -d "$dir" ] && return 0
    missing=$dir
    parent=$(dirname -- "$dir")
    while [ "$parent" != "$dir" ] && [ ! -d "$parent" ]; do
        missing="$parent
$missing"
        dir=$parent
        parent=$(dirname -- "$dir")
    done
    mkdir -p -- "$1"
    made_dirs="$made_dirs
$missing"
    return 0
}

commit_file() { # SRC DEST
    ensure_dir "$(dirname -- "$2")"
    mv -f -- "$1" "$2"
    committed_paths="$committed_paths
$2"
    return 0
}

while read -r _hash rel; do
    commit_file "$stage/$rel" "$root/$rel"
    record_files="$record_files$rel
"
done < "$here/MANIFEST.sha256"
for rel in lib/generated/shell.env lib/generated/contract.ps1; do
    commit_file "$stage/$rel" "$root/$rel"
    record_files="$record_files$rel
"
done
mkdir -p "$units"
[ -d "$units" ] || { echo "cannot create unit directory: $units" >&2; exit 1; }
commit_file "$stage/.units/$service_name" "$units/$service_name"
commit_file "$stage/.units/$timer_name" "$units/$timer_name"
record_units="$units/$service_name
$units/$timer_name"

# ---- 4. init --------------------------------------------------------------
phase=init
rm -rf -- "$stage"
stage=
set -- init-state --config "$temp_config" --subscription-file "$temp_sub" \
    --default-rules "$here/config/rules.default.json" \
    --validate-sh "$root/core/validate.sh"
if [ -n "$device_file" ]; then
    set -- "$@" --device-file "$device_file"
fi
if [ -n "$rules_file" ]; then
    set -- "$@" --rules-file "$rules_file"
fi
"$PY" "$here/lib/initctl.py" "$@" >/dev/null
created_state=1

ensure_dir "$(dirname -- "$config")"
install -m 0600 "$temp_config" "$config"
created_config=1
rm -f -- "$temp_config" "$temp_sub" "$device_file"
temp_config= temp_sub= device_file=
rm -rf -- "$tmpdir"
tmpdir=

# ---- 5. record ------------------------------------------------------------
phase=record
if [ ! -d "$root/state" ]; then
    mkdir -p "$root/state"
fi
"$python_bin" - "$root" "$version" "$config" "$state" "$python_bin" "$units" \
    "$record_files" "$record_units" <<'PY'
import datetime, os, sys
root, version, config, state, python_bin, units, files_blob, units_blob = sys.argv[1:9]
sys.path.insert(0, os.path.join(root, 'lib'))
import state as state_module
meta = {
    'package': 'proxy-distributor',
    'version': version,
    'installed_at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'install_root': root,
    'config': config,
    'state': state,
    'units_dir': units,
    'python': python_bin,
}
files = [line for line in files_blob.splitlines() if line.strip()]
unit_paths = [line for line in units_blob.splitlines() if line.strip()]
record = state_module.build_install_record(root, meta, files, unit_paths)
state_module.write_installed(root, record)
PY

# Post-install self-check: the sampler must be executable where it was
# committed, not only in the staging directory. A failure here is a real
# installation defect, so it rolls back like every other commit-phase failure.
sampler_check "$root" installed || exit 1

trap - EXIT HUP INT TERM

if command -v systemctl >/dev/null 2>&1 && [ "$units" = "$example_units" ]; then
    systemctl daemon-reload || echo 'warning: systemctl daemon-reload failed; run it by hand' >&2
fi

cat <<EOF
Installed and initialized proxy-distributor $version
  root   : $root
  state  : $state
  config : $config
  units  : $units/$service_name, $units/$timer_name

Nothing was enabled or started. Next steps (see docs/INSTALL.md):
  1. Check the installation:                $root/bin/doctor --config $config
  2. Run one fetch cycle in the foreground: $root/bin/proxy-distributor --config $config
  3. Run one apply cycle:                   $root/bin/proxy-distributor --config $config --apply
  4. Enable the timer only after that:      systemctl enable --now $timer_name
EOF
