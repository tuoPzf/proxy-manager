#!/bin/sh
# Install the distributor package into an installation root.
#
# The script is transactional:
#
#   1. validate  - configuration, interpreter, dependencies, manifest, engine
#                  assets and the target (nothing is written to the root).
#   2. stage     - copy the package, generate lib/generated and render the units
#                  into a private 0700 staging directory inside the root, then
#                  verify the staged tree against MANIFEST.sha256.
#   3. commit    - move every staged file into place with one mv per file.
#   4. record    - write <root>/state/installed.json.
#
# A failure before step 3 leaves the root as it was. A failure during step 3
# removes what was already moved (exit 3), or reports the exact paths that could
# not be removed (exit 4). It never enables or starts a unit; that is an
# operator decision documented in docs/INSTALL.md.
set -eu
umask 022
export PYTHONDONTWRITEBYTECODE=1

here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
version=$(cat "$here/VERSION")

usage() {
    cat <<'EOF'
Usage: install.sh [--root DIR] [--state DIR] [--config FILE] [--units DIR]
                  [--python BIN] [--dry-run]

Defaults come from config/config.example.json and from the configuration file.
Values given on the command line must agree with install.root, install.state,
install.config and install.units in the configuration.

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

root= state= config= units= python_bin= dry=0
while [ "$#" -gt 0 ]; do
    case $1 in
        --root) root=$2; shift 2 ;;
        --state) state=$2; shift 2 ;;
        --config) config=$2; shift 2 ;;
        --units) units=$2; shift 2 ;;
        --python) python_bin=$2; shift 2 ;;
        --dry-run) dry=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[ -n "$root" ] || root=$(default install.root)
[ -n "$state" ] || state=$(default install.state)
[ -n "$config" ] || config=$(default install.config)
[ -n "$units" ] || units=$(default install.units)
[ -n "$python_bin" ] || python_bin=$(default python)
example_units=$(default install.units)

# ---- rollback state -------------------------------------------------------
# The committed paths and the directories created by the commit live in shell
# variables, not in files: the staging tree is deleted before the install record
# is written, and a record failure must still be able to undo the commit.
stage= temp_config= created_config=0 created_root=0 created_state=0
committed_paths= made_dirs= record_files= record_units=
phase=validate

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
    if [ -n "$made_dirs" ]; then
        reversed=$(printf '%s\n' "$made_dirs" | sed '/^$/d;1!G;h;$!d') || reversed=
        while IFS= read -r dir; do
            [ -n "$dir" ] || continue
            rmdir -- "$dir" 2>/dev/null || :
        done <<EOF
$reversed
EOF
    fi
    if [ "$created_state" = 1 ]; then
        rm -f -- "$root/state/installed.json" 2>/dev/null || :
    fi
    if [ -n "$stage" ] && [ -d "$stage" ]; then
        rm -rf -- "$stage" 2>/dev/null || complete=0
    fi
    if [ -n "$temp_config" ] && [ -f "$temp_config" ]; then
        rm -f -- "$temp_config" 2>/dev/null || complete=0
    fi
    if [ "$created_config" = 1 ] && [ -n "$config" ] && [ -f "$config" ]; then
        rm -f -- "$config" 2>/dev/null || complete=0
    fi
    if [ "$created_state" = 1 ]; then
        rmdir -- "$root/state" 2>/dev/null || :
    fi
    if [ "$created_root" = 1 ]; then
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
            echo "remove the remaining files under $root by hand before retrying." >&2
            rc=4
        fi
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 1' HUP INT TERM

# ---- 1. validate ----------------------------------------------------------
cfg_get() {
    "$PY" "$here/lib/config.py" --config "$1" --schema "$here/config/config.schema.json" --get "$2"
}

if [ ! -e "$config" ]; then
    if [ "$dry" -eq 1 ]; then
        temp_config=$(mktemp "${TMPDIR:-/tmp}/pd-config.XXXXXXXX")
        cp "$here/config/config.example.json" "$temp_config"
        "$PY" - "$temp_config" "$root" "$state" "$config" "$units" <<'PY'
import json, sys
path, root, state, config, units = sys.argv[1:6]
doc = json.load(open(path))
doc['install'].update(root=root, state=state, config=config, units=units)
with open(path, 'w') as stream:
    json.dump(doc, stream, indent=2)
    stream.write('\n')
PY
        config_to_use=$temp_config
    else
        mkdir -p "$(dirname "$config")"
        install -m 0600 "$here/config/config.example.json" "$config"
        created_config=1
        "$PY" - "$config" "$root" "$state" "$units" <<'PY'
import json, sys
path, root, state, units = sys.argv[1:5]
doc = json.load(open(path))
doc['install'].update(root=root, state=state, config=path, units=units)
with open(path, 'w') as stream:
    json.dump(doc, stream, indent=2)
    stream.write('\n')
PY
        echo "created example configuration: $config"
        config_to_use=$config
    fi
else
    config_to_use=$config
fi

"$PY" "$here/lib/config.py" --config "$config_to_use" --schema "$here/config/config.schema.json" --validate

want_root=$(cfg_get "$config_to_use" install.root)
want_state=$(cfg_get "$config_to_use" install.state)
want_config=$(cfg_get "$config_to_use" install.config)
want_units=$(cfg_get "$config_to_use" install.units)
want_python=$(cfg_get "$config_to_use" python)
[ "$want_root" = "$root" ] || { echo "config install.root is $want_root, not $root" >&2; exit 1; }
[ "$want_state" = "$state" ] || { echo "config install.state is $want_state, not $state" >&2; exit 1; }
[ "$want_config" = "$config" ] || { echo "config install.config is $want_config, not $config" >&2; exit 1; }
[ "$want_units" = "$units" ] || { echo "config install.units is $want_units, not $units" >&2; exit 1; }
[ "$want_python" = "$python_bin" ] || { echo "config python is $want_python, not $python_bin" >&2; exit 1; }
[ -x "$python_bin" ] || { echo "python interpreter is not executable: $python_bin" >&2; exit 1; }

"$python_bin" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' ||
    { echo 'python 3.8 or newer is required' >&2; exit 1; }

missing=0
for tool in jq ansible ansible-playbook sha256sum flock curl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing dependency: $tool" >&2; missing=1; }
done
[ "$missing" -eq 0 ] || exit 1
"$python_bin" -c 'import yaml' 2>/dev/null ||
    echo 'warning: PyYAML is absent; only Clash YAML sources need it, share-link sources do not' >&2
command -v systemctl >/dev/null 2>&1 || echo 'warning: systemctl not found; units are rendered but not reloaded' >&2

# Engine assets come from this package (relative engine paths) or from a device
# package installation (absolute paths). A missing one blocks the first real
# run, so it is reported now rather than at build time; an asset that the package
# itself ships is not reported because it is installed in the same commit.
for key in engine.validate engine.sample engine.score engine.jq_lib; do
    path=$("$PY" "$here/lib/config.py" --config "$config_to_use" --schema "$here/config/config.schema.json" --resolve "$key")
    [ -e "$path" ] && continue
    case $path in
        "$root"/*) [ -e "$here/${path#"$root"/}" ] && continue ;;
    esac
    echo "warning: engine asset not found: $key = $path" >&2
done

if [ -e "$root/state/installed.json" ]; then
    echo "an installation already exists at $root; use upgrade.sh" >&2
    exit 1
fi

# Verify the source tree before touching the target.
( cd "$here" && sha256sum -c MANIFEST.sha256 >/dev/null ) ||
    { echo 'package manifest verification failed' >&2; exit 1; }

service_name=$(cfg_get "$config_to_use" units.service)
timer_name=$(cfg_get "$config_to_use" units.timer)

# The commit is per-file mv, so a pre-existing target cannot be replaced
# silently. This runs before staging; nothing has been written then.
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

while read -r _hash rel; do
    case $rel in
        bin/*|*.sh) staged_file "$rel" 0755 ;;
        *) staged_file "$rel" 0644 ;;
    esac
done < "$here/MANIFEST.sha256"

"$python_bin" "$here/lib/generate.py" --config "$config_to_use" --root "$stage" >/dev/null
"$python_bin" "$here/lib/generate.py" --config "$config_to_use" --root "$stage" --check >/dev/null

render_unit() { # TEMPLATE OUT
    on_boot=$(cfg_get "$config_to_use" schedule.on_boot)
    period=$(cfg_get "$config_to_use" schedule.period)
    random_delay=$(cfg_get "$config_to_use" schedule.random_delay)
    timeout_start=$(cfg_get "$config_to_use" schedule.timeout_start)
    timeout_stop=$(cfg_get "$config_to_use" schedule.timeout_stop)
    sed -e "s|@INSTALL_ROOT@|$root|g" -e "s|@PYTHON@|$python_bin|g" \
        -e "s|@CONFIG@|$config_to_use|g" -e "s|@STATE@|$state|g" \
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

# Verify the staged tree, not just the source tree: generation and rendering
# are part of the installation and can fail on their own.
cp "$here/MANIFEST.sha256" "$stage/MANIFEST.sha256"
( cd "$stage" && sha256sum -c MANIFEST.sha256 >/dev/null ) ||
    { echo 'staged tree verification failed' >&2; exit 1; }
rm -f "$stage/MANIFEST.sha256"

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

# ---- 4. record ------------------------------------------------------------
phase=record
# The staging tree is gone before the record is written, and the record is built
# only from the commit lists above: the installation root is never walked, so
# pre-existing operator files are never recorded as managed and can never be
# removed by uninstall.sh. The rollback lists stay in memory.
rm -rf -- "$stage"
stage=
if [ ! -d "$root/state" ]; then
    mkdir -p "$root/state"
    created_state=1
fi
"$python_bin" - "$root" "$version" "$config_to_use" "$state" "$python_bin" "$units" \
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

trap - EXIT HUP INT TERM

# Only the system unit directory needs a reload; a test or staging directory
# must not touch the running systemd. A failed reload does not undo a completed
# commit, so it is reported instead of raised.
if command -v systemctl >/dev/null 2>&1 && [ "$units" = "$example_units" ]; then
    systemctl daemon-reload || echo 'warning: systemctl daemon-reload failed; run it by hand' >&2
fi

cat <<EOF
Installed proxy-distributor $version
  root   : $root
  state  : $state
  config : $config
  units  : $units/$service_name, $units/$timer_name

Nothing was enabled or started. Next steps (see docs/INSTALL.md):
  1. Review the configuration: $config
  2. Run one cycle in the foreground: $root/bin/proxy-distributor --config $config
  3. Run one apply cycle:                $root/bin/proxy-distributor --config $config --apply
  4. Enable the timer only after that:   systemctl enable --now $timer_name
EOF
