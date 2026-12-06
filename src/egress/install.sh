#!/bin/sh
# Install the egress package: a loopback SOCKS5 exit for the controller.
#
#   sh install.sh [--profile NAME] [--port PORT] [--controller-config PATH]
#                 [--agent ADDR:PORT] [--dry-run] [--no-start]
#                 [--manage-existing-log]
#
# The listener is fixed at 127.0.0.1 and never exposed: this package exists so
# the controller (subscription fetcher) has an exit that does not depend on any
# managed device. The upstream is read from the controller configuration
# (relay.profiles.<profile>) at every service start; the package itself carries
# no address, host name or key.
#
# The run is split into two phases.
#
#   A. Preflight. The installer's own writes are confined to a private scratch
#      directory made with `mktemp -d` (0700, unpredictable name); reads may
#      still update atime on the files it opens. It parses arguments, checks
#      tools, reads and validates the named relay profile, checks that the
#      target port is free (the `ss` exit status is inspected before its output
#      is parsed), decides the service state from `systemctl is-active` (three
#      states: active refuses, inactive passes, anything else is unknown and
#      refuses), reads the `systemctl is-enabled` baseline as three states too
#      (only an exact `disabled` with exit 1, an exact `enabled` with exit 0, or
#      an exact `not-found` with exit 4 while the unit file really is absent is
#      a restorable baseline; `enabled-runtime` - enabled for this boot only -
#      and `masked-runtime` are *not* restorable: a plain `systemctl enable`
#      would turn the transient wants link into a permanent one, so they are
#      refused with a hint to run `systemctl disable` and then `enable` if the
#      operator wants a permanent baseline. masked, static, indirect, generated,
#      transient, an empty answer or any other status cannot be restored
#      losslessly by enable/disable and is refused the same way), checks
#      the *whole* ancestor chain of every path it will write (including
#      /var/lib/proxy-egress, its backups directory and the managed list
#      itself) for symlinks and non-directories, refuses a target path that
#      already exists as a symlink or a non-directory, renders the candidate
#      config and a test copy that differs only in log.error, and runs
#      `xray run -test` on the test copy. It does not create or change any
#      path under /opt, /etc or /var.
#
#   Log ownership: an error.log that already exists before this run belongs to
#   whoever made it. It is never recorded in managed.list (so --purge-logs can
#   never remove it) unless --manage-existing-log is given explicitly. Only a
#   file this run created - absent in phase A and first seen no earlier than
#   the start attempt - is recorded as managed.
#
#   B. Commit. Starts only after A passed. `mutation=yes` is set before the
#      first system object is written (the backup root counts as a write).
#      Once the private backup directory exists, the manifest this run intends
#      to publish is written there as new-manifest, before any managed file is
#      touched; it is kept on failure so a state-unknown restore can derive the
#      planned digests even when managed.list was never published. Every
#      restore-managed target is recorded in a small manifest before the
#      command that could partially apply to it, files are published with an
#      exclusive temporary file in the target directory plus rename, and any
#      catchable failure in B runs the compensation, never a bare "refused".
#      The unit is enabled and started (`systemctl enable --now`) unless
#      --no-start; a start failure is compensated like any other.
#
# Exit codes:
#   0  installed and checked (or, with --dry-run, preflight passed)
#   1  refused before the commit phase; nothing was committed
#   2  usage error
#   3  commit failed, every attempted target in the manifest was restored and
#      checked; any allowed residue is listed
#   4  state unknown: a restore step failed or could not be checked
#
# A refusal never claims the host is untouched: it says the run was not
# committed. Uncatchable termination (SIGKILL, power loss) can interrupt either
# phase without an exit code and without running the compensation.
set -eu
# A write to a closed pipe must be an ordinary failed write, not a signal that
# kills the process (and with it the EXIT trap). `set +e` alone does not stop
# the default SIGPIPE action, so ignore the signal for the whole run.
trap '' PIPE
umask 077

PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || {
    printf '%s\n' 'install: cannot resolve the package directory; not committed' >&2
    exit 1
}
. "$PKG_ROOT/lib/render.sh"

OPT_DIR=/opt/proxy-egress
ETC_DIR=/etc/proxy-egress
LOG_DIR=/var/log/proxy-egress
LOG_FILE=$LOG_DIR/error.log
UNIT=/etc/systemd/system/proxy-egress.service
SERVICE=proxy-egress.service
BACKUP_VAR=/var/lib/proxy-egress
BACKUP_ROOT=$BACKUP_VAR/backups
MANAGED_LIST=$BACKUP_VAR/managed.list

SESSION=
BK=
MANIFEST=
ATTEMPTED=
mutation=no
enable_attempted=no
start_attempted=no

# Every output helper tolerates a failed write. Reporting is never allowed to
# change what the installer does: the verdict is decided by the restore checks.
say() { printf '%s\n' "$*" 2>/dev/null || :; }
note() { printf '%s\n' "install: $*" >&2 2>/dev/null || :; }
refuse() { printf '%s\n' "install: $*; not committed" >&2 2>/dev/null || :; exit 1; }
commit_fail() { printf '%s\n' "install: $*" >&2 2>/dev/null || :; exit 1; }
usage() {
    printf '%s\n' "usage: sh install.sh [--profile NAME] [--port PORT] [--controller-config PATH] [--agent ADDR:PORT] [--dry-run] [--no-start] [--manage-existing-log]" >&2 2>/dev/null || :
    exit 2
}

# ---- arguments -------------------------------------------------------------
profile=relay
port=20808
ctl=/etc/proxy-manager/config.json
agent=127.0.0.1:10808
dry_run=no
start=yes
manage_existing_log=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --profile) [ "$#" -ge 2 ] || usage; profile=$2; shift 2 ;;
        --port) [ "$#" -ge 2 ] || usage; port=$2; shift 2 ;;
        --controller-config) [ "$#" -ge 2 ] || usage; ctl=$2; shift 2 ;;
        --agent) [ "$#" -ge 2 ] || usage; agent=$2; shift 2 ;;
        --dry-run) dry_run=yes; shift ;;
        --no-start) start=no; shift ;;
        --manage-existing-log) manage_existing_log=yes; shift ;;
        -h|--help) usage ;;
        *) printf '%s\n' "install: unknown argument: $1" >&2; usage ;;
    esac
done

case $profile in
    ''|*[!A-Za-z0-9._-]*) refuse "relay profile name is not a plain name: $profile" ;;
esac
case $port in
    ''|*[!0-9]*) refuse "port is not a decimal number: $port" ;;
esac
[ "$port" -ge 1 ] || refuse "port must be >= 1: $port"
[ "$port" -le 65535 ] || refuse "port must be <= 65535: $port"
case $agent in
    *:*) ;;
    *) refuse "agent must be ADDR:PORT: $agent" ;;
esac
agent_host=${agent%:*}
agent_port=${agent##*:}
[ -n "$agent_host" ] || refuse "agent host is empty: $agent"
case $agent_host in
    *[!A-Za-z0-9._-]*) refuse "agent host contains unsupported characters: $agent_host" ;;
esac
case $agent_port in
    ''|*[!0-9]*) refuse "agent port is not a decimal number: $agent" ;;
esac
[ "$agent_port" -ge 1 ] && [ "$agent_port" -le 65535 ] ||
    refuse "agent port must be 1..65535: $agent"

[ "$(id -u)" -eq 0 ] || refuse 'run as root'

# Tools used anywhere below, including the renderer and the structured jq
# parser. `jq` is mandatory: without it the controller configuration cannot be
# read and the upstream cannot be resolved.
for tool in jq systemctl ss sha256sum awk sed base64 install stat cmp mktemp \
            date find sort tr uname id chmod chown cp mv rm mkdir rmdir dirname \
            grep head wc cat cut; do
    command -v "$tool" >/dev/null 2>&1 || refuse "missing required tool: $tool"
done

# ---- private scratch root --------------------------------------------------
SESSION=$(mktemp -d "${TMPDIR:-/tmp}/proxy-egress.XXXXXX") ||
    { printf '%s\n' 'install: cannot create a private scratch directory; not committed' >&2; exit 1; }
chmod 0700 "$SESSION" ||
    { printf '%s\n' "install: cannot restrict $SESSION; not committed" >&2; exit 1; }

# A compensation verdict should survive a log path that cannot be written.
# The durable copy is attempted in the transaction's own backup directory; the
# session copy is a second chance for the window before that directory exists.
# Every write here is best effort and nothing here may abort the EXIT handler.
write_result() { # STATE RC
    wr_state=$1
    wr_rc=$2
    wr_stamp=$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null) || wr_stamp=unknown
    wr_body=$(printf 'state=%s\nrc=%s\nbackup=%s\nsession=%s\ndate=%s\n' \
        "$wr_state" "$wr_rc" "${BK:-}" "${SESSION:-}" "$wr_stamp" 2>/dev/null) || wr_body=
    [ -n "$wr_body" ] || return 1
    wr_durable=no
    if [ -n "${BK:-}" ] && [ -d "$BK" ]; then
        printf '%s\n' "$wr_body" >"$BK/result" 2>/dev/null && wr_durable=yes
    fi
    if [ -n "${SESSION:-}" ] && [ -d "$SESSION" ]; then
        printf '%s\n' "$wr_body" >"$SESSION/result" 2>/dev/null || :
    fi
    [ "$wr_durable" = yes ]
}

# Attempt to overwrite before unlinking, so a failed unlink does not leave the
# key readable in a kept scratch directory. The return status is the only
# proof: true only when the path is gone.
wipe_file() { # PATH
    wf_path=$1
    [ -e "$wf_path" ] || [ -L "$wf_path" ] || return 0
    if [ -f "$wf_path" ] && [ ! -L "$wf_path" ]; then
        if command -v shred >/dev/null 2>&1; then
            shred -u -n 1 -- "$wf_path" >/dev/null 2>&1 || :
        fi
        if [ -e "$wf_path" ]; then
            wf_size=$(wc -c <"$wf_path" 2>/dev/null || printf '0')
            case ${wf_size:-0} in ''|*[!0-9]*) wf_size=0 ;; esac
            if [ "$wf_size" -gt 0 ]; then
                wf_blocks=$(( (wf_size + 4095) / 4096 ))
                dd if=/dev/zero of="$wf_path" bs=4096 count="$wf_blocks" \
                    conv=notrunc >/dev/null 2>&1 || :
            fi
        fi
    fi
    rm -f -- "$wf_path" >/dev/null 2>&1 || :
    [ ! -e "$wf_path" ] && [ ! -L "$wf_path" ]
}

# Remove every key-bearing file from a scratch directory that is being kept.
# The directory holds the rendered config and its derivatives, plus the profile
# record (a copy of the key) and parser scratch files. Only `result` is kept.
scrub_session() { # -> 0 only when every file except result is gone
    ss_dir=${SESSION:-}
    [ -n "$ss_dir" ] && [ -d "$ss_dir" ] || return 0
    ss_ok=yes
    for ss_path in "$ss_dir"/* "$ss_dir"/.[!.]* "$ss_dir"/..?*; do
        [ -e "$ss_path" ] || [ -L "$ss_path" ] || continue
        ss_base=${ss_path##*/}
        [ "$ss_base" = result ] && continue
        if [ -d "$ss_path" ] && [ ! -L "$ss_path" ]; then
            for ss_sub in "$ss_path"/* "$ss_path"/.[!.]* "$ss_path"/..?*; do
                [ -e "$ss_sub" ] || [ -L "$ss_sub" ] || continue
                wipe_file "$ss_sub" || ss_ok=no
            done
            rmdir -- "$ss_path" >/dev/null 2>&1 || ss_ok=no
        else
            wipe_file "$ss_path" || ss_ok=no
        fi
    done
    [ "$ss_ok" = yes ]
}

finalize() {
    f_rc=$?
    f_keep_session=no
    trap - EXIT HUP INT TERM
    if [ "${mutation:-no}" = yes ]; then
        mutation=no
        if compensate; then
            f_rc=3
            f_state=compensated
        else
            f_rc=4
            f_state=unknown
        fi
        if ! write_result "$f_state" "$f_rc"; then
            f_keep_session=yes
            note "no durable result record: ${BK:-<no backup directory>}/result could not be written; keeping ${SESSION:-the scratch directory}"
            if scrub_session; then
                if [ -n "${SESSION:-}" ] && [ -d "$SESSION" ]; then
                    printf 'cleanup=ok\n' >>"$SESSION/result" 2>/dev/null || :
                fi
            else
                note 'cleanup: scratch files that may contain the key could not all be removed'
                if [ -n "${SESSION:-}" ] && [ -d "$SESSION" ]; then
                    printf 'cleanup=failed\n' >>"$SESSION/result" 2>/dev/null || :
                fi
                if [ -n "${BK:-}" ] && [ -d "$BK" ]; then
                    printf 'cleanup=failed\n' >>"$BK/result" 2>/dev/null || :
                fi
            fi
        fi
        if [ "$f_state" = compensated ]; then
            note 'compensated and checked (exit 3)'
        else
            note 'compensation could not be checked; host state is UNKNOWN (exit 4)'
        fi
        # The documented restore needs this exact path: the plan lives in the
        # transaction directory, not in the operator's manual rollback point.
        if [ -n "${BK:-}" ] && [ -d "$BK" ]; then
            note "plan: ${BK}/new-manifest"
        fi
    fi
    if [ -n "${SESSION:-}" ] && [ "$f_keep_session" = no ]; then
        rm -rf -- "$SESSION" 2>/dev/null ||
            note "cleanup: could not remove the scratch directory $SESSION"
    fi
    exit "$f_rc"
}
trap finalize EXIT
trap 'exit 130' HUP INT TERM

# ---- package manifest ------------------------------------------------------
# `sha256sum -c` alone is not enough: GNU sha256sum exits 0 while warning about
# a malformed line, so every line is format-checked, the listed set must equal
# the files that are actually present, and the digest check runs with --strict.
[ -f "$PKG_ROOT/MANIFEST.sha256" ] || refuse 'MANIFEST.sha256 is missing'
manifest_ok() {
    (
        cd "$PKG_ROOT" || exit 1
        awk 'NF != 3 || $1 !~ /^[0-9a-f]{64}$/ || $2 !~ /^[0-7]{3,4}$/ { bad = 1 }
             END { exit bad ? 1 : 0 }' MANIFEST.sha256 || exit 1
        listed=$(awk '{print $3}' MANIFEST.sha256 | LC_ALL=C sort)
        present=$(find . -type f ! -name MANIFEST.sha256 -print |
                  sed 's|^\./||' | LC_ALL=C sort)
        [ "$listed" = "$present" ] || exit 1
        awk '{print $1"  "$3}' MANIFEST.sha256 | sha256sum -c --strict --quiet
    ) >/dev/null 2>&1
}
manifest_ok || refuse 'MANIFEST.sha256 does not match the unpacked package'

# ---- controller configuration and the named relay profile -----------------
[ -r "$ctl" ] || refuse "cannot read the controller configuration: $ctl"

profiled=$(jq -c --arg p "$profile" '.relay.profiles[$p] // empty' "$ctl" 2>"$SESSION/jq.err") ||
    refuse "the controller configuration is not valid JSON: $(head -n 1 "$SESSION/jq.err" 2>/dev/null)"
[ -n "$profiled" ] || refuse "relay profile '$profile' is absent from $ctl"

# The field check runs in jq so one call decides; the password is only ever
# read from the file, never passed on a command line.
if ! printf '%s' "$profiled" | jq -er '
        if (.host | type) != "string" or (.host | length) == 0
          then error("host must be a non-empty string") else . end
        | if (.port | type) != "number" or (.port | floor) != .port
             or .port < 1 or .port > 65535
          then error("port must be an integer 1..65535") else . end
        | if .method != "2022-blake3-aes-256-gcm"
          then error("method must be 2022-blake3-aes-256-gcm") else . end
        | if (.network // "tcp") != "tcp"
          then error("network must be tcp") else . end
        | if (.protocol // "shadowsocks") != "shadowsocks"
          then error("protocol must be shadowsocks") else . end
        | if (.password | type) != "string" or (.password | length) != 44
          then error("password must be 44 base64 characters") else . end
        | [ .host, (.port | tostring), .method, .password ] | @tsv
    ' >"$SESSION/profile.tsv" 2>"$SESSION/profile.err"; then
    refuse "relay profile '$profile' is invalid: $(head -n 1 "$SESSION/profile.err" 2>/dev/null)"
fi
IFS=$(printf '\t') read -r relay_host relay_port relay_method relay_password \
    <"$SESSION/profile.tsv"
case $relay_method in
    2022-blake3-aes-256-gcm) ;;
    *) refuse "relay profile '$profile': method must be 2022-blake3-aes-256-gcm" ;;
esac
# Same rule the runtime renderer applies (lib/render.sh): 44 base64 characters
# decoding to exactly 32 bytes. One implementation, two entry points.
egress_password_ok "$relay_password" ||
    refuse "relay profile '$profile': password must be 44 base64 characters encoding 32 bytes"

# ---- architecture and bundled binary --------------------------------------
case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) refuse "unsupported architecture: $(uname -m)" ;;
esac
xray_src=$PKG_ROOT/vendor/egress/$arch/xray
[ -f "$xray_src" ] || refuse "missing bundled binary: vendor/egress/$arch/xray"

# Three states, not two. `is-active` exits 0 when the unit is running and 3
# when it is not; any other status means the answer is unknown, and an unknown
# answer must never be read as "not running".
systemctl_active_rc=0
systemctl is-active --quiet "$SERVICE" >/dev/null 2>&1 || systemctl_active_rc=$?
case $systemctl_active_rc in
    0)
        refuse "$SERVICE is running; stop it before reinstalling (systemctl stop proxy-egress)"
        ;;
    3)
        : # inactive: safe to continue
        ;;
    *)
        refuse "cannot determine whether $SERVICE is active (systemctl is-active exited $systemctl_active_rc); refusing to guess"
        ;;
esac

# ---- listening port --------------------------------------------------------
# Capture `ss` output and check its exit status first: a failed query must
# never be mistaken for "the port is free". The status is saved before it is
# tested: inside `if ! cmd`, `$?` is the status of the negation (always 0), so
# reporting it from there would print a bogus `exit 0`.
ss_rc=0
ss -lnt >"$SESSION/ss.out" 2>"$SESSION/ss.err" || ss_rc=$?
if [ "$ss_rc" -ne 0 ]; then
    sed -n '1,20p' "$SESSION/ss.err" >&2 || :
    refuse "ss -lnt failed (exit $ss_rc); cannot establish which ports are listening"
fi
ss_listen=$(cat "$SESSION/ss.out")
port_in_use() {
    printf '%s\n' "$ss_listen" |
        awk -v p=":$port" 'NR > 1 && $4 ~ (p "$") { found = 1 } END { exit !found }'
}
if port_in_use; then
    refuse "port $port is already in use (inspect with: ss -lntp)"
fi

# ---- target path types (read-only) ----------------------------------------
# Every path the commit phase writes must be absent, a directory (for the two
# roots and every intermediate directory) or a regular file (for a published
# file) *now*. A symlink anywhere in the chain, or a non-directory where a
# directory is expected, would make the write land outside the managed tree,
# so the whole chain up to / is checked, not just the final path.
preflight_dir() { # PATH
    pd_path=$1
    while :; do
        if [ -L "$pd_path" ]; then
            refuse "$pd_path is a symbolic link; refusing to write through it"
        elif [ -e "$pd_path" ] && [ ! -d "$pd_path" ]; then
            refuse "$pd_path exists and is not a directory"
        fi
        if [ -d "$pd_path" ]; then
            [ -w "$pd_path" ] && [ -x "$pd_path" ] ||
                refuse "$pd_path is not writable; refusing to publish under it"
        fi
        [ "$pd_path" = / ] && break
        pd_path=$(dirname -- "$pd_path")
    done
}
preflight_publish_target() { # PATH
    if [ -L "$1" ]; then
        refuse "$1 is a symbolic link; a published target must be a regular file"
    elif [ -e "$1" ] && [ ! -f "$1" ]; then
        refuse "$1 exists and is not a regular file; refusing to publish over it"
    fi
    preflight_dir "$(dirname -- "$1")"
}
preflight_dir "$OPT_DIR"
preflight_dir "$OPT_DIR/lib"
preflight_dir "$OPT_DIR/config"
preflight_dir "$ETC_DIR"
preflight_dir "$LOG_DIR"
preflight_dir "$(dirname -- "$UNIT")"
preflight_publish_target "$OPT_DIR/xray"
preflight_publish_target "$OPT_DIR/lib/render.sh"
preflight_publish_target "$OPT_DIR/config/egress.template.json"
preflight_publish_target "$OPT_DIR/VERSION"
preflight_publish_target "$ETC_DIR/config.json"
preflight_publish_target "$UNIT"

# Log path feasibility (read-only): the directory is created in the commit
# phase; a symlinked directory or log file is refused outright, because
# writing through it could land anywhere. The chain itself is covered by the
# preflight_dir "$LOG_DIR" above: a symlinked /var/log must not carry the key
# elsewhere.
log_mode=create
if [ -L "$LOG_DIR" ]; then
    refuse "$LOG_DIR is a symbolic link; refusing to write through it"
elif [ -d "$LOG_DIR" ]; then
    [ -w "$LOG_DIR" ] || refuse "log directory $LOG_DIR is not writable (read-only filesystem?)"
    log_mode=exists
else
    log_parent=$(dirname -- "$LOG_DIR")
    [ -d "$log_parent" ] || refuse "cannot create $LOG_DIR: $log_parent does not exist"
    [ -w "$log_parent" ] || refuse "cannot create $LOG_DIR: $log_parent is not writable"
fi
if [ -L "$LOG_FILE" ]; then
    refuse "$LOG_FILE is a symbolic link; refusing to write through it"
elif [ -e "$LOG_FILE" ] && [ ! -f "$LOG_FILE" ]; then
    refuse "$LOG_FILE exists and is not a regular file"
fi

# Ownership of the log file is decided here, read-only: a file that exists now
# was not created by this run and is never recorded as managed unless the
# operator asks for it with --manage-existing-log.
log_pre=absent
if [ -e "$LOG_FILE" ] || [ -L "$LOG_FILE" ]; then log_pre=present; fi

# ---- backup roots (read-only) ---------------------------------------------
# The backup variable directory, the backup root and managed.list (whose parent
# is BACKUP_VAR) are written by the commit phase, so their whole ancestor chain
# is checked exactly like the /opt and /etc targets: a symlink at /var/lib, at
# BACKUP_VAR or at BACKUP_ROOT would move the transaction record - and the
# copies of the previous config and key - outside the managed tree.
preflight_dir "$BACKUP_VAR"
backup_var_kind=none
if [ -L "$BACKUP_VAR" ]; then
    refuse "$BACKUP_VAR is a symbolic link; refusing to write through it"
elif [ -e "$BACKUP_VAR" ] && [ ! -d "$BACKUP_VAR" ]; then
    refuse "$BACKUP_VAR exists and is not a directory"
elif [ -d "$BACKUP_VAR" ]; then
    backup_var_kind=dir
    bv_uid=$(stat -c '%u' -- "$BACKUP_VAR") || refuse "cannot stat $BACKUP_VAR"
    [ "$bv_uid" -eq 0 ] || refuse "$BACKUP_VAR is not owned by root (uid $bv_uid)"
    [ -w "$BACKUP_VAR" ] && [ -x "$BACKUP_VAR" ] ||
        refuse "$BACKUP_VAR is not writable; the transaction backup cannot be created"
fi
backup_root_mode=-
backup_root_uid=-
backup_root_gid=-
preflight_dir "$BACKUP_ROOT"
if [ -L "$BACKUP_ROOT" ]; then
    refuse "$BACKUP_ROOT is a symbolic link; refusing to write through it"
elif [ -e "$BACKUP_ROOT" ] && [ ! -d "$BACKUP_ROOT" ]; then
    refuse "$BACKUP_ROOT exists and is not a directory"
elif [ -d "$BACKUP_ROOT" ]; then
    backup_root_mode=$(stat -c '%a' -- "$BACKUP_ROOT") || refuse "cannot stat $BACKUP_ROOT"
    backup_root_uid=$(stat -c '%u' -- "$BACKUP_ROOT") || refuse "cannot stat $BACKUP_ROOT"
    backup_root_gid=$(stat -c '%g' -- "$BACKUP_ROOT") || refuse "cannot stat $BACKUP_ROOT"
    [ "$backup_root_uid" -eq 0 ] ||
        refuse "$BACKUP_ROOT is not owned by root (uid $backup_root_uid)"
    [ -w "$BACKUP_ROOT" ] && [ -x "$BACKUP_ROOT" ] ||
        refuse "$BACKUP_ROOT is not writable; the transaction backup cannot be created"
fi

# managed.list is a publication target of its own, not just a parent chain:
# `item_prepare` would refuse a symlink or a special file there, but only after
# mutation=yes, i.e. after the commit has already started. Checking it here
# keeps every refusal that names a publish target in phase A, where the
# message "not committed" is literally true.
preflight_publish_target "$MANAGED_LIST"

# ---- unit pre-state (read-only) -------------------------------------------
unit_existed=no
if [ -L "$UNIT" ] || [ -e "$UNIT" ]; then unit_existed=yes; fi
# Record the enable state before the commit so compensation can put it back
# instead of blindly disabling a unit that was enabled before this run.
# Three states, and only three are restorable: an exact `disabled` (exit 1),
# an exact `enabled` (exit 0), and an exact `not-found` (exit 4) when the unit
# file really is absent (a clean host). Older systemd answers a missing unit
# with an empty stdout and exit 1; when the unit file is provably absent that
# answer is the same fact and is accepted as `not-found` (a unit that does not
# exist cannot be `disabled`).
#
# `enabled-runtime` is deliberately *not* a restorable baseline even though it
# exits 0: it means "enabled for this boot only" (a wants link in
# /run/systemd/system), and the compensation only knows `systemctl enable`,
# which would replace it with a permanent /etc/systemd/system wants link. That
# is a silent, irreversible change of intent, so phase A refuses and tells the
# operator to express the intent explicitly. `masked-runtime` is refused for
# the same reason. `masked`, `static`, `indirect`, `generated`, `transient`, an
# empty answer for an existing unit file, or any other status cannot be
# reproduced losslessly by enable/disable either, so the run is refused instead
# of risking a rollback that silently changes the unit's state.
unit_was_enabled=unknown
ie_rc=0
ie_out=$(systemctl is-enabled "$SERVICE" 2>/dev/null) || ie_rc=$?
case "$ie_rc:$ie_out" in
    0:enabled) unit_was_enabled=enabled ;;
    1:disabled) unit_was_enabled=disabled ;;
    4:not-found|1:)
        if [ "$unit_existed" = no ]; then unit_was_enabled=not-found; fi
        ;;
esac
if [ "$unit_was_enabled" = unknown ]; then
    refuse "cannot determine whether $SERVICE is enabled (systemctl is-enabled printed '${ie_out:-<empty>}' and exited $ie_rc); enabled-runtime/masked-runtime and the other transient or masked states cannot be restored losslessly by enable/disable - if you want a permanent baseline, run 'systemctl disable $SERVICE' first, then 'systemctl enable $SERVICE', and re-run this installer"
fi

# ---- candidate config and its derived test copy ---------------------------
egress_render_config "$PKG_ROOT/config/egress.template.json" "$ctl" "$profile" \
    "$port" "$agent_host" "$agent_port" "$LOG_FILE" >"$SESSION/config.json" ||
    refuse 'cannot render the config'
[ -s "$SESSION/config.json" ] || refuse 'the config renderer produced an empty file'
egress_render_config "$PKG_ROOT/config/egress.template.json" "$ctl" "$profile" \
    "$port" "$agent_host" "$agent_port" "$SESSION/error.log" >"$SESSION/config.test.json" ||
    refuse 'cannot render the test config'

# The listener must stay on loopback whatever the template says.
if ! jq -e '.inbounds[0].listen == "127.0.0.1" and .inbounds[0].protocol == "socks"' \
    "$SESSION/config.json" >/dev/null 2>"$SESSION/listen.err"; then
    refuse 'the rendered config does not listen on 127.0.0.1 with SOCKS'
fi

# The test copy must differ from the install candidate in log.error and nowhere
# else. Both come from the same renderer, so redacting the error line must make
# them byte-identical; that is the proof, and it also proves the line exists
# exactly once.
redact_error() {
    sed 's|^\([[:space:]]*"error"[[:space:]]*:[[:space:]]*\)".*"\([[:space:]]*,*\)$|\1"@ERROR@"\2|' -- "$1"
}
redact_error "$SESSION/config.json" >"$SESSION/config.redacted" ||
    refuse 'cannot normalise the config for comparison'
redact_error "$SESSION/config.test.json" >"$SESSION/config.test.redacted" ||
    refuse 'cannot normalise the test config for comparison'
[ "$(grep -c '@ERROR@' "$SESSION/config.redacted")" -eq 1 ] ||
    refuse 'the rendered config has no single log.error line; cannot derive a safe test copy'
[ "$(grep -c '@ERROR@' "$SESSION/config.test.redacted")" -eq 1 ] ||
    refuse 'the test config has no single log.error line'
cmp -s "$SESSION/config.redacted" "$SESSION/config.test.redacted" ||
    refuse 'the derived test config differs from the install candidate beyond log.error'
if cmp -s "$SESSION/config.json" "$SESSION/config.test.json"; then
    refuse 'the test copy did not redirect log.error; refusing to test against the install log path'
fi

# Only the test copy runs through the binary, and only its log path is opened.
if ! "$xray_src" run -test -c "$SESSION/config.test.json" >"$SESSION/xray-test.log" 2>&1; then
    sed -n '1,200p' "$SESSION/xray-test.log" >&2
    refuse 'xray rejected the rendered config (tested with log.error redirected into the scratch directory)'
fi

# ---- unit ------------------------------------------------------------------
sed -e "s|@CTL@|$ctl|g" \
    -e "s|@PROFILE@|$profile|g" \
    -e "s|@PORT@|$port|g" \
    -e "s|@AGENT@|$agent|g" \
    -e "s|@CONFIG@|$ETC_DIR/config.json|g" \
    -e "s|@LOG@|$LOG_FILE|g" \
    -e "s|@TEMPLATE@|$OPT_DIR/config/egress.template.json|g" \
    -e "s|@RENDER@|$OPT_DIR/lib/render.sh|g" \
    -e "s|@XRAY@|$OPT_DIR/xray|g" \
    "$PKG_ROOT/systemd/proxy-egress.service.in" >"$SESSION/proxy-egress.service" ||
    refuse 'cannot render the unit'

# ---- dry run ---------------------------------------------------------------
if [ "$dry_run" = yes ]; then
    say "dry run: proxy-egress $(cat "$PKG_ROOT/VERSION") would be installed"
    say "  binary:  $OPT_DIR/xray ($arch)"
    say "  render:  $OPT_DIR/lib/render.sh (profile '$profile' from $ctl)"
    say "  config:  $ETC_DIR/config.json (0600 root:root), socks 127.0.0.1:$port"
    say "  agent:   $agent (non-443 targets)"
    say "  unit:    $UNIT (User=root, $([ "$start" = yes ] && printf 'started' || printf 'not started'))"
    if [ "$log_pre" = present ] && [ "$manage_existing_log" = no ]; then
        say "  log:     $LOG_DIR ($log_mode); existing $LOG_FILE is not managed (no --manage-existing-log)"
    elif [ "$log_pre" = present ]; then
        say "  log:     $LOG_DIR ($log_mode); existing $LOG_FILE will be managed (--manage-existing-log)"
    else
        say "  log:     $LOG_DIR ($log_mode) and $LOG_FILE (managed only if this run creates it)"
    fi
    say '  preflight only: the config was validated by the bundled binary against a'
    say '  copy whose log path points into the scratch directory; whether the key is'
    say '  accepted by the relay at start time is not proven here.'
    say '--- unit ---'
    cat "$SESSION/proxy-egress.service"
    say '--- config (secret redacted) ---'
    sed 's|"password": "[^"]*"|"password": "<redacted>"|' "$SESSION/config.json"
    exit 0
fi

# ---- commit helpers -------------------------------------------------------
# Small manifest, no two-phase commit: one line per target, written before the
# command that could partially apply to it, restored in reverse order.
item_prepare() { # LABEL PATH
    ip_label=$1
    ip_path=$2
    ip_kind=none
    ip_mode=-
    ip_uid=-
    ip_gid=-
    if [ -L "$ip_path" ]; then
        note "refusing to manage a symbolic link: $ip_path"
        exit 1
    fi
    if [ -d "$ip_path" ]; then
        ip_kind=dir
    elif [ -f "$ip_path" ]; then
        ip_kind=file
    elif [ -e "$ip_path" ]; then
        note "refusing to manage a special file: $ip_path"
        exit 1
    fi
    if [ "$ip_kind" != none ]; then
        ip_mode=$(stat -c '%a' -- "$ip_path") || return 1
        ip_uid=$(stat -c '%u' -- "$ip_path") || return 1
        ip_gid=$(stat -c '%g' -- "$ip_path") || return 1
        if [ "$ip_kind" = file ]; then
            cp -p -- "$ip_path" "$BK/items/$ip_label.blob" || return 1
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$ip_kind" "$ip_mode" "$ip_uid" "$ip_gid" "$ip_path" \
        >"$BK/items/$ip_label.state" || return 1
    printf '%s\t%s\n' "$ip_label" "$ip_path" >>"$MANIFEST" || return 1
    return 0
}
item_mark() { # LABEL
    printf '%s\n' "$1" >>"$ATTEMPTED"
}

# Re-check a directory chain inside the commit phase. Phase A already did this,
# but the commit can run after an external change; a symlink introduced between
# the two phases must still not be followed.
commit_dir_chain() { # PATH
    cdc_path=$1
    while :; do
        if [ -L "$cdc_path" ]; then
            commit_fail "$cdc_path is a symbolic link during the commit; refusing to write through it"
        fi
        if [ -e "$cdc_path" ] && [ ! -d "$cdc_path" ]; then
            commit_fail "$cdc_path is not a directory during the commit"
        fi
        [ "$cdc_path" = / ] && break
        cdc_path=$(dirname -- "$cdc_path")
    done
}

publish() { # SRC MODE OWNER DEST
    pb_src=$1
    pb_mode=$2
    pb_owner=$3
    pb_dest=$4
    pb_dir=$(dirname -- "$pb_dest") || return 1
    commit_dir_chain "$pb_dir"
    pb_tmp=$(mktemp "$pb_dir/.proxy-egress-publish.XXXXXX") || return 1
    if ! cp -- "$pb_src" "$pb_tmp"; then rm -f -- "$pb_tmp"; return 1; fi
    if ! chmod "$pb_mode" "$pb_tmp"; then rm -f -- "$pb_tmp"; return 1; fi
    if [ -n "$pb_owner" ]; then
        if ! chown "$pb_owner" "$pb_tmp"; then rm -f -- "$pb_tmp"; return 1; fi
    fi
    # Re-check immediately before the rename. The preflight already refused a
    # non-regular target, so this is only reachable if something replaced the
    # path during the commit; `mv` would otherwise move the temporary *into* a
    # directory instead of replacing it.
    if [ -L "$pb_dest" ]; then
        rm -f -- "$pb_tmp"
        commit_fail "$pb_dest became a symbolic link during the commit; refusing to publish over it"
    fi
    if [ -e "$pb_dest" ] && [ ! -f "$pb_dest" ]; then
        rm -f -- "$pb_tmp"
        commit_fail "$pb_dest became a non-regular file during the commit; refusing to publish over it"
    fi
    if ! mv -f -- "$pb_tmp" "$pb_dest"; then rm -f -- "$pb_tmp"; return 1; fi
    return 0
}

path_absent() { # PATH  - true only when absence is observable, not merely unreadable
    if [ -e "$1" ] || [ -L "$1" ]; then return 1; fi
    pa_dir=$(dirname -- "$1")
    if [ -d "$pa_dir" ] && [ -x "$pa_dir" ] && [ -r "$pa_dir" ]; then
        return 0
    fi
    return 1
}

# True only when no component of the path's directory chain is a symbolic link.
# Compensation runs after the commit, so it re-checks the chain itself instead
# of trusting that nothing changed since phase A.
chain_clean() { # PATH
    cc_path=$(dirname -- "$1") || return 1
    while :; do
        if [ -L "$cc_path" ]; then return 1; fi
        [ "$cc_path" = / ] && break
        cc_path=$(dirname -- "$cc_path")
    done
    return 0
}

item_restore() { # LABEL
    ir_label=$1
    ir_ok=yes
    if ! IFS=$(printf '\t') read -r ir_kind ir_mode ir_uid ir_gid ir_path <"$BK/items/$ir_label.state"; then
        return 1
    fi
    # A symlink swapped in after the commit must not redirect the restore.
    if ! chain_clean "$ir_path"; then
        note "rollback: $ir_path now has a symlink in its directory chain; not restoring through it"
        return 1
    fi
    case $ir_kind in
        none)
            if [ -d "$ir_path" ] && [ ! -L "$ir_path" ]; then
                if ! rmdir -- "$ir_path" 2>/dev/null; then
                    ir_ok=no
                    # Name what kept the directory alive (e.g. the log this run
                    # created) instead of only reporting a failed restore.
                    if [ -d "$ir_path" ] && [ ! -L "$ir_path" ]; then
                        find "$ir_path" -mindepth 1 -maxdepth 1 -print 2>/dev/null |
                            while IFS= read -r ir_res; do
                                printf 'left in a directory that should be absent: %s\n' "$ir_res" \
                                    >>"$BK/residue" || :
                            done
                    fi
                fi
            else
                rm -f -- "$ir_path" 2>/dev/null || ir_ok=no
            fi
            path_absent "$ir_path" || ir_ok=no
            ;;
        file)
            ir_dir=$(dirname -- "$ir_path")
            ir_tmp=$(mktemp "$ir_dir/.proxy-egress-restore.XXXXXX") || return 1
            if ! cp -p -- "$BK/items/$ir_label.blob" "$ir_tmp"; then rm -f -- "$ir_tmp"; return 1; fi
            if ! mv -f -- "$ir_tmp" "$ir_path"; then rm -f -- "$ir_tmp"; return 1; fi
            cmp -s -- "$BK/items/$ir_label.blob" "$ir_path" || ir_ok=no
            [ -f "$ir_path" ] && [ ! -L "$ir_path" ] || ir_ok=no
            [ "$(stat -c '%a %u %g' -- "$ir_path" 2>/dev/null)" = "$ir_mode $ir_uid $ir_gid" ] || ir_ok=no
            ;;
        dir)
            chown "$ir_uid:$ir_gid" -- "$ir_path" 2>/dev/null || ir_ok=no
            chmod "$ir_mode" -- "$ir_path" 2>/dev/null || ir_ok=no
            [ -d "$ir_path" ] && [ ! -L "$ir_path" ] || ir_ok=no
            [ "$(stat -c '%a %u %g' -- "$ir_path" 2>/dev/null)" = "$ir_mode $ir_uid $ir_gid" ] || ir_ok=no
            # A directory restore cannot remove a file a publish left inside
            # it. If one is still there, name it in the residue list.
            for ir_res in "$ir_path"/.proxy-egress-publish.*; do
                [ -e "$ir_res" ] || [ -L "$ir_res" ] || continue
                printf 'publish temporary in a restored directory: %s\n' "$ir_res" \
                    >>"$BK/residue" || :
            done
            ;;
        *)
            ir_ok=no
            ;;
    esac
    [ "$ir_ok" = yes ]
}

# Read the unit load state as three states: a value, or a failed query. An
# empty answer is a failed query, never "not loaded".
unit_load_state() { # prints the state; non-zero when the query failed
    uls=$(systemctl show -p LoadState --value "$SERVICE" 2>/dev/null) || return 1
    [ -n "$uls" ] || return 1
    printf '%s\n' "$uls"
}

unit_expected_load_state() { # -> "loaded" | "not-found"
    if [ "${unit_existed:-no}" = yes ]; then
        printf 'loaded\n'
    else
        printf 'not-found\n'
    fi
}

compensate() {
    ROLLBACK_OK=yes
    # Stop the process before its binary and config are removed. A successful
    # `enable --now` is not the only way a process can exist: the command can
    # fail after systemd already started it. So ask `is-active` after the stop
    # instead of trusting the stop status alone.
    if [ "${start_attempted:-no}" = yes ]; then
        if ! systemctl stop "$SERVICE" >/dev/null 2>&1; then
            note "rollback: systemctl stop $SERVICE returned non-zero; checking is-active"
        fi
        sa_rc=0
        sa_state=$(systemctl is-active "$SERVICE" 2>/dev/null) || sa_rc=$?
        case $sa_rc in
            0)
                note "rollback: $SERVICE is still active after stop (state '$sa_state')"
                ROLLBACK_OK=no
                ;;
            3)
                : # inactive: the process is gone
                ;;
            *)
                note "rollback: cannot determine whether $SERVICE is active (is-active exited $sa_rc)"
                ROLLBACK_OK=no
                ;;
        esac
    fi
    # Restore the enable state recorded before the commit. A unit that was
    # enabled must stay enabled; a unit that was disabled must stay disabled.
    # `enable --now` may have created the wants symlink before the start failed,
    # and an unconditional `disable` would silently turn off a unit the operator
    # had enabled before this run. The recorded baseline can only be `enabled`
    # (permanent) or `disabled`: `enabled-runtime` was refused in phase A, so a
    # plain `enable` can never silently promote a per-boot link to a permanent
    # one here.
    if [ "${enable_attempted:-no}" = yes ]; then
        case ${unit_was_enabled:-unknown} in
            enabled)
                if ! systemctl enable "$SERVICE" >/dev/null 2>&1; then
                    note "rollback: systemctl enable $SERVICE failed; the unit was enabled before this run"
                    ROLLBACK_OK=no
                fi
                ;;
            disabled)
                if ! systemctl disable "$SERVICE" >/dev/null 2>&1; then
                    note "rollback: systemctl disable $SERVICE failed; the unit may still be enabled"
                    ROLLBACK_OK=no
                fi
                ;;
            not-found)
                # The unit did not exist before this run. `disable` is called
                # while the unit file is still there, so the wants symlink
                # created by enable --now is removed; the not-found state itself
                # is proven afterwards by the unit file being absent and by
                # LoadState=not-found, not by an is-enabled word.
                if ! systemctl disable "$SERVICE" >/dev/null 2>&1; then
                    note "rollback: systemctl disable $SERVICE failed; the wants link may remain"
                    ROLLBACK_OK=no
                fi
                ;;
            *)
                note "rollback: the unit's enable state before this run is unknown; cannot restore it"
                ROLLBACK_OK=no
                ;;
        esac
        # Verify the state, whatever the command returned. The exact-match rule
        # is the one phase A used, tightened to the recorded word: `enabled`
        # must come with exit 0 *and* the exact answer `enabled`; `disabled`
        # must come with exit 1 and the exact answer `disabled`. Accepting
        # `enabled-runtime` here would let a compensation that permanently
        # enabled a per-boot unit pass as a clean rollback, which is exactly the
        # silent promotion this check exists to catch. `not-found` is verified
        # below, after the unit file has been removed and systemd reloaded.
        if [ "$unit_was_enabled" != not-found ]; then
            ve_rc=0
            ve_out=$(systemctl is-enabled "$SERVICE" 2>/dev/null) || ve_rc=$?
            case "$unit_was_enabled:$ve_rc:$ve_out" in
                enabled:0:enabled) : ;;
                disabled:1:disabled) : ;;
                *)
                    note "rollback: unit enable state is '$ve_out' (is-enabled exited $ve_rc), expected '${unit_was_enabled:-unknown}'"
                    ROLLBACK_OK=no
                    ;;
            esac
        fi
    fi
    if [ -z "$BK" ] || [ ! -f "$MANIFEST" ]; then
        note 'rollback: no manifest exists; cannot prove what was touched'
        return 1
    fi
    awk '{ a[NR] = $0 } END { for (i = NR; i >= 1; i--) print a[i] }' "$MANIFEST" \
        >"$SESSION/restore.order" || return 1
    while IFS=$(printf '\t') read -r rb_label rb_path; do
        [ -n "$rb_label" ] || continue
        if ! grep -Fqx -- "$rb_label" "$ATTEMPTED"; then
            continue
        fi
        if item_restore "$rb_label"; then
            continue
        fi
        note "rollback: could not restore $rb_path"
        ROLLBACK_OK=no
    done <"$SESSION/restore.order"

    if systemctl daemon-reload >/dev/null 2>&1; then
        :
    else
        note 'rollback: systemctl daemon-reload failed'
        ROLLBACK_OK=no
    fi
    rb_expect_load=$(unit_expected_load_state)
    if ! rb_load=$(unit_load_state); then
        note 'rollback: cannot read the unit load state from systemd'
        ROLLBACK_OK=no
    elif [ "$rb_load" != "$rb_expect_load" ]; then
        note "rollback: unit load state is '$rb_load', expected '$rb_expect_load'"
        ROLLBACK_OK=no
    fi

    if [ "$ROLLBACK_OK" = yes ]; then
        note 'rollback objects restored: files (bytes, type, mode, uid, gid), directories (type, mode, uid, gid)'
        if [ -s "$BK/residue" ]; then
            while IFS= read -r rb_residue; do
                note "left in place (created by this run, outside the restore list): $rb_residue"
            done <"$BK/residue"
        fi
        if [ -f "$BK/pre" ]; then
            while IFS= read -r rb_pre; do
                case $rb_pre in
                    var_created=yes) note "left in place (created by this run): $BACKUP_VAR" ;;
                    root_created=yes) note "left in place (created by this run): $BACKUP_ROOT" ;;
                esac
            done <"$BK/pre"
        fi
    fi
    [ "$ROLLBACK_OK" = yes ]
}

verify_file() { # PATH SRC MODE UID GID
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    cmp -s -- "$2" "$1" || return 1
    [ "$(stat -c '%a %u %g' -- "$1" 2>/dev/null)" = "$3 $4 $5" ] || return 1
}

verify_install() {
    verify_file "$OPT_DIR/xray" "$xray_src" 755 0 0 || return 1
    verify_file "$OPT_DIR/lib/render.sh" "$PKG_ROOT/lib/render.sh" 755 0 0 || return 1
    verify_file "$OPT_DIR/config/egress.template.json" \
        "$PKG_ROOT/config/egress.template.json" 644 0 0 || return 1
    verify_file "$OPT_DIR/VERSION" "$PKG_ROOT/VERSION" 644 0 0 || return 1
    verify_file "$ETC_DIR/config.json" "$SESSION/config.json" 600 0 0 || return 1
    verify_file "$UNIT" "$SESSION/proxy-egress.service" 644 0 0 || return 1
    [ -d "$LOG_DIR" ] && [ ! -L "$LOG_DIR" ] || return 1
    [ "$(stat -c '%a %u %g' -- "$LOG_DIR" 2>/dev/null)" = "700 0 0" ] || return 1
    if [ -e "$LOG_FILE" ]; then
        [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] || return 1
    fi
    # The managed list is the only proof of ownership uninstall.sh accepts.
    [ -f "$MANAGED_LIST" ] && [ ! -L "$MANAGED_LIST" ] || return 1
    [ "$(stat -c '%a %u %g' -- "$MANAGED_LIST" 2>/dev/null)" = "600 0 0" ] || return 1
    return 0
}

# Write the ownership record read by uninstall.sh: one tab-separated line per
# managed object, with kind, mode, sha256 (files only) and absolute path.
# Directories are listed child-first so a reader that removes them in file
# order always sees the deepest directory first.
#
# /etc/proxy-egress/config.json is a `dynamic` row, not a `file` row: the unit's
# ExecStartPre re-renders it on every start, so rotating the relay key changes
# its bytes and a fixed digest would make a normal uninstall demand --force.
# The row records the mode, the owner, the renderer and the exact render inputs
# instead; uninstall.sh asks the renderer (`--check`) whether the file is still
# a fresh render of those inputs, which is true after a rotation and false after
# an operator edit. Binaries, the renderer, the template, VERSION and the unit
# cannot change on their own, so they stay `file` rows with a digest.
#
# The log line is written only when log_claim=yes: the file was created by this
# run (absent in phase A, first seen at the start attempt) or the operator
# explicitly passed --manage-existing-log. A pre-existing file that was not
# taken over is never in this list, so --purge-logs cannot remove it.
managed_list_body() { # [installed|planned]
    # planned: hash the staged sources because the installed paths do not exist
    # yet. `publish` is a plain byte copy, so those digests are exactly the ones
    # the final list records. installed: hash the live targets.
    mlb_basis=${1:-installed}
    ml_emit_file() { # MODE PATH [SRC]
        ml_hash=$(sha256sum -- "${3:-$2}" | cut -d' ' -f1) || return 1
        printf 'file\t%s\t%s\t%s\n' "$1" "$ml_hash" "$2" || return 1
    }
    # MODE OWNER PATH RENDERER RULE PROFILE PORT AGENT CTL TEMPLATE LOG
    ml_emit_dynamic() {
        printf 'dynamic\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}"
    }
    if [ "$mlb_basis" = planned ]; then
        ml_emit_file 755 "$OPT_DIR/xray" "$xray_src" || return 1
        ml_emit_file 755 "$OPT_DIR/lib/render.sh" "$PKG_ROOT/lib/render.sh" || return 1
        ml_emit_file 644 "$OPT_DIR/config/egress.template.json" \
            "$PKG_ROOT/config/egress.template.json" || return 1
        ml_emit_file 644 "$OPT_DIR/VERSION" "$PKG_ROOT/VERSION" || return 1
    else
        ml_emit_file 755 "$OPT_DIR/xray" || return 1
        ml_emit_file 755 "$OPT_DIR/lib/render.sh" || return 1
        ml_emit_file 644 "$OPT_DIR/config/egress.template.json" || return 1
        ml_emit_file 644 "$OPT_DIR/VERSION" || return 1
    fi
    ml_emit_dynamic 600 0:0 "$ETC_DIR/config.json" \
        "$OPT_DIR/lib/render.sh" render-config-v1 \
        "$profile" "$port" "$agent" "$ctl" \
        "$OPT_DIR/config/egress.template.json" "$LOG_FILE" || return 1
    if [ "$mlb_basis" = planned ]; then
        ml_emit_file 644 "$UNIT" "$SESSION/proxy-egress.service" || return 1
    else
        ml_emit_file 644 "$UNIT" || return 1
    fi
    if [ "${log_claim:-no}" = yes ]; then
        printf 'log\t-\t-\t%s\n' "$LOG_FILE" || return 1
    fi
    printf 'dir\t755\t-\t%s\n' "$OPT_DIR/lib"
    printf 'dir\t755\t-\t%s\n' "$OPT_DIR/config"
    printf 'dir\t755\t-\t%s\n' "$OPT_DIR"
    printf 'dir\t700\t-\t%s\n' "$ETC_DIR"
    printf 'dir\t700\t-\t%s\n' "$LOG_DIR"
}

write_managed_list() {
    # The parent chain was checked before the commit and before mutation; check
    # it once more immediately before the list is published.
    commit_dir_chain "$BACKUP_VAR"
    wml_tmp=$(mktemp "$BACKUP_VAR/.managed-list.XXXXXX") || return 1
    if ! managed_list_body >"$wml_tmp"; then
        rm -f -- "$wml_tmp" 2>/dev/null || :
        return 1
    fi
    if ! chmod 0600 "$wml_tmp"; then
        rm -f -- "$wml_tmp" 2>/dev/null || :
        return 1
    fi
    if ! mv -f -- "$wml_tmp" "$MANAGED_LIST"; then
        rm -f -- "$wml_tmp" 2>/dev/null || :
        return 1
    fi
    return 0
}

# The manifest this run intends to publish, recorded in the transaction backup
# as $BK/new-manifest. It is written before the first managed file is touched
# and is never removed, so it survives any later failure.
#
# Why it is needed: managed.list itself is only published after every managed
# file has been committed. If the commit fails before that publication, the
# live managed.list still describes the *previous* install (or does not exist).
# The documented state table cannot derive "what this run was installing" from
# it; it derives new-sums from this planned file instead. Missing or empty is a
# stop-and-judge signal, never a guess.
#
# planned (commit start): digests come from the staged sources; the optional
# `log` row is not decided yet and is omitted (it carries no digest, so it can
# never affect new-sums). installed (after the start): every target exists and
# the log decision is known, so the file then equals the list about to be
# published.
write_managed_plan() { # [planned|installed]
    wmp_basis=${1:-planned}
    wmp_tmp=$(mktemp "$BK/.new-manifest.XXXXXX") || return 1
    if ! managed_list_body "$wmp_basis" >"$wmp_tmp"; then
        rm -f -- "$wmp_tmp" 2>/dev/null || :
        return 1
    fi
    if ! chmod 0600 "$wmp_tmp"; then
        rm -f -- "$wmp_tmp" 2>/dev/null || :
        return 1
    fi
    if ! mv -f -- "$wmp_tmp" "$BK/new-manifest"; then
        rm -f -- "$wmp_tmp" 2>/dev/null || :
        return 1
    fi
    return 0
}

# ---- commit ---------------------------------------------------------------
# Re-check the backup ancestors (and the managed list's parent) right before
# the first write. Phase A checked them; a symlink introduced since then must
# still not be followed. This is a read-only re-walk that still refuses with
# "not committed", so it is truthful for exit 1.
preflight_dir "$BACKUP_VAR"
preflight_dir "$BACKUP_ROOT"
mutation=yes

backup_var_created=no
if [ ! -d "$BACKUP_VAR" ]; then backup_var_created=yes; fi
commit_dir_chain "$BACKUP_VAR"
mkdir -p -m 0700 "$BACKUP_VAR" || commit_fail 'cannot create /var/lib/proxy-egress'
backup_root_created=no
if [ ! -d "$BACKUP_ROOT" ]; then backup_root_created=yes; fi
commit_dir_chain "$BACKUP_ROOT"
mkdir -p -m 0700 "$BACKUP_ROOT" || commit_fail 'cannot create the backup root'
commit_dir_chain "$BACKUP_ROOT"
BK=$(mktemp -d "$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") ||
    commit_fail 'cannot create a private backup directory'
MANIFEST=$BK/manifest
ATTEMPTED=$BK/attempted
mkdir -p "$BK/items" || commit_fail 'cannot prepare the backup directory'
: >"$MANIFEST"
: >"$ATTEMPTED"
: >"$BK/residue"
log_claim=no
printf 'var_created=%s\nroot_created=%s\n' "$backup_var_created" "$backup_root_created" >"$BK/pre" ||
    commit_fail 'cannot record the backup-root pre-state'

# Record what this run intends to publish before the first managed file is
# touched. A failure after this point still leaves $BK/new-manifest behind, so
# the documented state table can derive the *planned* digests even when the
# live managed.list was never published (it still describes the old install).
write_managed_plan planned || commit_fail 'cannot record the planned managed list'

# The managed list is a transaction target too: on a failed reinstall the
# previous list (describing the still-installed previous files) is restored.
item_prepare managed_list "$MANAGED_LIST" || commit_fail "cannot record $MANAGED_LIST"
item_mark managed_list

item_prepare backup_root "$BACKUP_ROOT" || commit_fail "cannot record $BACKUP_ROOT"
item_mark backup_root
chmod 0700 "$BACKUP_ROOT" || commit_fail 'cannot restrict the backup root'

item_prepare opt_dir "$OPT_DIR" || commit_fail "cannot record $OPT_DIR"
item_mark opt_dir
commit_dir_chain "$OPT_DIR"
install -d -m 0755 "$OPT_DIR" || commit_fail "cannot create $OPT_DIR"

item_prepare opt_lib "$OPT_DIR/lib" || commit_fail "cannot record $OPT_DIR/lib"
item_mark opt_lib
commit_dir_chain "$OPT_DIR/lib"
install -d -m 0755 "$OPT_DIR/lib" || commit_fail "cannot create $OPT_DIR/lib"

item_prepare opt_config "$OPT_DIR/config" || commit_fail "cannot record $OPT_DIR/config"
item_mark opt_config
commit_dir_chain "$OPT_DIR/config"
install -d -m 0755 "$OPT_DIR/config" || commit_fail "cannot create $OPT_DIR/config"

item_prepare opt_xray "$OPT_DIR/xray" || commit_fail "cannot record $OPT_DIR/xray"
item_mark opt_xray
publish "$xray_src" 0755 root:root "$OPT_DIR/xray" || commit_fail "cannot install $OPT_DIR/xray"

item_prepare opt_render "$OPT_DIR/lib/render.sh" || commit_fail "cannot record $OPT_DIR/lib/render.sh"
item_mark opt_render
publish "$PKG_ROOT/lib/render.sh" 0755 root:root "$OPT_DIR/lib/render.sh" ||
    commit_fail "cannot install $OPT_DIR/lib/render.sh"

item_prepare opt_template "$OPT_DIR/config/egress.template.json" ||
    commit_fail "cannot record $OPT_DIR/config/egress.template.json"
item_mark opt_template
publish "$PKG_ROOT/config/egress.template.json" 0644 root:root \
    "$OPT_DIR/config/egress.template.json" ||
    commit_fail "cannot install $OPT_DIR/config/egress.template.json"

# status.sh reads /opt/proxy-egress/VERSION; it is a managed file like any
# other published target.
item_prepare version "$OPT_DIR/VERSION" || commit_fail "cannot record $OPT_DIR/VERSION"
item_mark version
publish "$PKG_ROOT/VERSION" 0644 root:root "$OPT_DIR/VERSION" ||
    commit_fail "cannot install $OPT_DIR/VERSION"

item_prepare etc_dir "$ETC_DIR" || commit_fail "cannot record $ETC_DIR"
item_mark etc_dir
commit_dir_chain "$ETC_DIR"
install -d -m 0700 -o root -g root "$ETC_DIR" || commit_fail "cannot create $ETC_DIR"

item_prepare etc_config "$ETC_DIR/config.json" || commit_fail "cannot record $ETC_DIR/config.json"
item_mark etc_config
publish "$SESSION/config.json" 0600 root:root "$ETC_DIR/config.json" ||
    commit_fail "cannot install $ETC_DIR/config.json"

# The log directory is the only log object this installer manages; an existing
# log file inside it is only stat'ed (to decide whether it was created by this
# run), never renamed, chowned or chmodded.
item_prepare log_dir "$LOG_DIR" || commit_fail "cannot record $LOG_DIR"
item_mark log_dir
commit_dir_chain "$LOG_DIR"
install -d -m 0700 -o root -g root "$LOG_DIR" || commit_fail "cannot create or normalise $LOG_DIR"

item_prepare unit "$UNIT" || commit_fail "cannot record $UNIT"
item_mark unit
publish "$SESSION/proxy-egress.service" 0644 root:root "$UNIT" || commit_fail "cannot install $UNIT"

if ! systemctl daemon-reload >"$SESSION/reload.out" 2>"$SESSION/reload.err"; then
    note 'systemctl daemon-reload failed; restoring the unit and reloading again'
    if ! item_restore unit; then
        note "rollback: could not restore $UNIT after the failed reload"
    fi
    if systemctl daemon-reload >/dev/null 2>&1; then
        :
    else
        note 'rollback: the second daemon-reload failed as well'
    fi
    rb_load=$(unit_load_state 2>/dev/null) || rb_load=
    note "unit load state after the failed reload: ${rb_load:-unknown}"
    commit_fail 'systemctl daemon-reload failed'
fi
if ! ul_state=$(unit_load_state); then
    commit_fail 'cannot read the installed unit load state from systemd; the load is not proven'
fi
[ "$ul_state" = loaded ] ||
    commit_fail "the installed unit load state is '$ul_state', not 'loaded'"

if [ "$start" = yes ]; then
    # Both flags are set before the command that can partially apply: systemd
    # may have started the process even when `enable --now` reports failure.
    enable_attempted=yes
    start_attempted=yes
    # Recorded before the start so the log file this run may create can be told
    # apart from one that already existed.
    log_started_at=$(date +%s 2>/dev/null) || log_started_at=0
    case $log_started_at in ''|*[!0-9]*) log_started_at=0 ;; esac
    if ! systemctl enable --now "$SERVICE" >"$SESSION/enable.out" 2>"$SESSION/enable.err"; then
        sed -n '1,20p' "$SESSION/enable.err" >&2 || :
        commit_fail "systemctl enable --now $SERVICE failed"
    fi
fi

# Decide whether the log file may be recorded as managed, i.e. whether
# --purge-logs may ever remove it. Only a file this run created is claimed: it
# was absent in phase A and its ctime is not earlier than the start attempt.
# An existing file needs the explicit --manage-existing-log flag; without it the
# file is left completely alone and is not in managed.list.
if [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ]; then
    if [ "$manage_existing_log" = yes ]; then
        log_claim=yes
        note "taking over the existing log $LOG_FILE (--manage-existing-log): --purge-logs may remove it"
    elif [ "$log_pre" = absent ]; then
        lc_ctime=$(stat -c '%Z' -- "$LOG_FILE" 2>/dev/null) || lc_ctime=0
        case $lc_ctime in ''|*[!0-9]*) lc_ctime=0 ;; esac
        if [ "${log_started_at:-0}" -gt 0 ] && [ "$lc_ctime" -ge "${log_started_at:-0}" ]; then
            log_claim=yes
        fi
    fi
fi
if [ "$log_pre" = present ] && [ "$log_claim" = no ]; then
    note "existing $LOG_FILE is not recorded as managed; --purge-logs will not remove it (use --manage-existing-log to take it over)"
fi

# Refresh the plan with the log-ownership decision made after the start. The
# digests are unchanged (the files are the ones the plan already described), so
# on success $BK/new-manifest is byte-identical to the list published next. A
# failure here is not fatal: the commit-start plan is still on disk and still
# carries every `file` row new-sums needs.
write_managed_plan installed ||
    note 'could not refresh the planned managed list; the commit-start plan is kept'

write_managed_list || commit_fail 'cannot write the managed path list'
verify_install || commit_fail 'post-install verification failed'
mutation=no
write_result installed 0 || :

# The commit is complete and verified. From here on the exit status must be 0
# for this shell (barring an uncatchable signal): a write error on stdout under
# `set -e` would otherwise abort with a non-zero code, possibly 1, which the
# documented exit codes reserve for "refused before commit". SIGPIPE is
# ignored for the whole run, so a dead pipe surfaces as a failed write.
trap - EXIT HUP INT TERM
set +e

# ---- success --------------------------------------------------------------
if command -v systemd-analyze >/dev/null 2>&1; then
    if ! systemd-analyze verify "$UNIT" >/dev/null 2>&1; then
        note 'warning: systemd-analyze verify reported problems with the unit'
    fi
fi

printf '%s\n' "installed proxy-egress $(cat "$PKG_ROOT/VERSION")"
printf '%s\n' "  backup:  $BK"
printf '%s\n' "  plan:    $BK/new-manifest"
printf '%s\n' "  binary:  $OPT_DIR/xray"
printf '%s\n' "  render:  $OPT_DIR/lib/render.sh (profile '$profile' from $ctl)"
printf '%s\n' "  config:  $ETC_DIR/config.json (0600 root:root), socks 127.0.0.1:$port"
printf '%s\n' "  agent:   $agent (non-443 targets)"
if [ "$start" = yes ]; then
    printf '%s\n' "  unit:    $UNIT (enabled and started)"
else
    printf '%s\n' "  unit:    $UNIT (not started: --no-start)"
fi
if [ "$log_claim" = yes ]; then
    printf '%s\n' "  log:     $LOG_FILE (managed: --purge-logs may remove it)"
elif [ "$log_pre" = present ]; then
    printf '%s\n' "  log:     $LOG_FILE (existing file, not managed; --purge-logs will not remove it)"
else
    printf '%s\n' "  log:     $LOG_FILE (not created by this run; not managed)"
fi
printf '%s\n' '  checked: binary, renderer, template, version, config, unit, log directory, managed list'
printf '%s\n' '  not proven: that the relay accepts the key (that is a start-time'
printf '%s\n' '  property), or that the controller reaches its sources through this exit.'
if [ "$start" = no ]; then
    printf '%s\n' ''
    printf '%s\n' 'next steps (not done by this installer):'
    printf '%s\n' "  systemctl enable --now $SERVICE"
    printf '%s\n' "  sh status.sh"
fi

rm -rf -- "$SESSION" 2>/dev/null ||
    note "cleanup: could not remove the scratch directory $SESSION"
exit 0
