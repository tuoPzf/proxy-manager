#!/bin/sh
# Install the relay package on a fresh Linux VPS.
#
#   sh install.sh --port PORT --password-file FILE [--allow-cidr CIDR]...
#
#   Use --password-file - to read the key from stdin instead of a file. The key
#   value is not accepted as a command-line argument, so the installer never
#   puts it in its own argv; a caller that types the key into a shell command
#   can still record it in that shell's history, which is outside this script.
#
# The run is split into two phases.
#
#   A. Preflight. The installer's own writes are confined to a private scratch
#      directory made with `mktemp -d` (0700, unpredictable name); reads may
#      still update atime on the files it opens. It parses arguments, checks
#      tools, the listening port and the SSH port, collects this host's global
#      addresses from two structured `ip -j` queries per family, decides the
#      nftables table state from `nft -j list tables`, exports the live table
#      and a neighbouring-table snapshot, then renders the candidate config,
#      derives a test copy that differs only in log.error, and runs
#      `xray run -test` on that copy. It also decides whether the log path and
#      the two backup roots (/var/lib/proxy-relay and its backups/ child) are
#      usable - a symlink, a non-directory or a non-root owner there is
#      refused, because the commit phase would write and chmod through it. The
#      same preflight pass refuses a published file target that already exists
#      as anything but a regular file (a directory or symlink there would make
#      the rename land somewhere else). This phase does not create or change
#      any path under /opt, /etc or /var, nor any nftables rule.
#
#   B. Commit. Starts only after A passed. `mutation=yes` is set before the
#      first system object is written (the backup root counts as a write).
#      Every restore-managed target is recorded in a small manifest before the
#      command that could partially apply to it, files are published with an
#      exclusive temporary file in the target directory plus rename, and any
#      catchable failure in B runs the compensation, never a bare "refused".
#      `systemctl daemon-reload` is the last systemd action of B; after the
#      post-install verification, the run writes
#      /var/lib/proxy-relay/managed.list, the inventory that uninstall.sh
#      checks before it deletes anything, and /var/lib/proxy-relay/accounts,
#      the record of whether the service user and group were created by this
#      run or already existed, together with the uid/gid the account had when
#      it was recorded and this installation's install-id. uninstall.sh removes
#      an account only when the record says `created` and both the live
#      uid:gid and the install-id still match, so an account that was deleted
#      and then re-created from outside (different uid) is never mistaken for
#      one this package made. /var/lib/proxy-relay/install-id holds that
#      identity, written once and preserved by reinstall and uninstall.
#
# Exit codes:
#   0  installed and checked (or, with --dry-run, preflight passed)
#   1  refused before the commit phase; no relay change was committed
#   2  usage error
#   3  commit failed, every attempted target in the manifest was restored and
#      checked, the nft state was restored and checked; any allowed residue is
#      listed
#   4  state unknown: a restore step failed or could not be checked
#
# A refusal never claims the host is untouched: it says the run was not
# committed. Uncatchable termination (SIGKILL, power loss) can interrupt either
# phase without an exit code and without running the compensation; no status
# below is claimed for that case.
# A successful install proves the objects it lists; it does not prove that no
# other unit, nft table or running service changed, and it does not prove that
# the unprivileged service user can bind the port or write the log (the config
# test runs as root with the log redirected into the scratch directory).
set -eu
# A write to a closed pipe must be an ordinary failed write, not a signal that
# kills the process (and with it the EXIT trap). `set +e` alone does not stop
# the default SIGPIPE action, so ignore the signal for the whole run: output
# helpers below tolerate a failed write, and a late success banner can no
# longer turn a verified install into a non-zero exit through a dead pipe.
trap '' PIPE
umask 077

PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || exit 1
. "$PKG_ROOT/lib/render.sh"

OPT_DIR=/opt/proxy-relay
ETC_DIR=/etc/proxy-relay
LOG_DIR=/var/log/proxy-relay
LOG_FILE=$LOG_DIR/error.log
UNIT=/etc/systemd/system/proxy-relay.service
USER_NAME=proxy-relay
GROUP_NAME=proxy-relay
BACKUP_VAR=/var/lib/proxy-relay
BACKUP_ROOT=$BACKUP_VAR/backups
# Written only by a verified install; uninstall.sh deletes nothing that is not
# registered here. See the inventory section at the end of the commit phase.
MANAGED_LIST=$BACKUP_VAR/managed.list
# Account ownership, written only by a verified install. Lines are
# "type:name:state:install-id=HEX32[:uid=N]:gid=N" (state is created, reused or
# deleted); uninstall.sh removes an account only when the record says this
# package created it, the live uid:gid still matches the record and the
# record's install-id is the one in ./install-id.
ACCOUNTS=$BACKUP_VAR/accounts
# This installation's identity: 32 hex characters, written once into a new
# state directory and carried forward by every later install into it. It binds
# an account record to the installation that wrote it, so a record copied in
# from elsewhere cannot be read as ownership of the accounts on this host.
INSTALL_ID=$BACKUP_VAR/install-id

SESSION=
BK=
MANIFEST=
ATTEMPTED=
mutation=no

# Every output helper tolerates a failed write. Under `set -e` an unguarded
# `printf` to a full device or a closed pipe would abort the shell, and inside
# the EXIT handler that would skip the rest of the compensation. Reporting is
# never allowed to change what the installer does: the verdict below is decided
# only by the restore checks (3 or 4).
say() { printf '%s\n' "$*" 2>/dev/null || :; }
note() { printf '%s\n' "install: $*" >&2 2>/dev/null || :; }
refuse() { printf '%s\n' "install: $*; not committed" >&2 2>/dev/null || :; exit 1; }
commit_fail() { printf '%s\n' "install: $*" >&2 2>/dev/null || :; exit 1; }
usage() {
    printf '%s\n' "usage: sh install.sh --port PORT --password-file FILE|- [--allow-cidr CIDR]... [--dry-run]" >&2 2>/dev/null || :
    exit 2
}

# ---- arguments -------------------------------------------------------------
port=
password_file=
cidrs=
dry_run=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --port) [ "$#" -ge 2 ] || usage; port=$2; shift 2 ;;
        --password-file) [ "$#" -ge 2 ] || usage; password_file=$2; shift 2 ;;
        --password) printf '%s\n' "install: --password was removed; use --password-file FILE or --password-file -" >&2; usage ;;
        --allow-cidr) [ "$#" -ge 2 ] || usage; cidrs="$cidrs $2"; shift 2 ;;
        --dry-run) dry_run=yes; shift ;;
        -h|--help) usage ;;
        *) printf '%s\n' "install: unknown argument: $1" >&2; usage ;;
    esac
done

# ---- --allow-cidr syntax ---------------------------------------------------
# Validated before the root check so a bad value is always a usage-style
# refusal with a clear message, never something left for `nft -c` to catch.
# Every octet must be 0-255, the prefix length is bounded by the family
# (IPv4 <= 32, IPv6 <= 128), and ambiguous spellings (leading zeros in an
# octet or in the prefix length) are refused: "010.0.0.0/8" and "10.0.0.01/8"
# do not mean what they look like. `nft -c` still runs later as a backstop.
valid_ipv6() { # ADDRESS
    printf '%s\n' "$1" | awk '
    {
        s = $0
        if (s !~ /^[0-9A-Fa-f:]+$/) exit 1
        if (s ~ /:::/) exit 1
        # Only one "::" compression is legal. A second one (2001::db8::1)
        # must be refused here, before nft sees it; `nft -c` stays a backstop.
        t = s
        if (gsub(/::/, "", t) > 1) exit 1
        n = split(s, a, ":")
        groups = 0; empty = 0
        for (i = 1; i <= n; i++) {
            if (a[i] == "") { empty++; continue }
            if (length(a[i]) > 4) exit 1
            groups++
        }
        if (s == "::") exit 0
        if (index(s, "::") > 0) {
            if (groups > 7) exit 1
            exit 0
        }
        if (empty != 0) exit 1
        if (groups != 8) exit 1
        exit 0
    }'
}

valid_cidr() { # CIDR
    vc_cidr=$1
    vc_addr=$vc_cidr
    vc_prefix=
    case $vc_cidr in
        */*)
            vc_addr=${vc_cidr%%/*}
            vc_prefix=${vc_cidr#*/}
            [ -n "$vc_prefix" ] || return 1
            case $vc_prefix in
                *[!0-9]*) return 1 ;;
                0?*) return 1 ;;
            esac
            ;;
    esac
    case $vc_addr in
        *:*)
            [ -z "$vc_prefix" ] || [ "$vc_prefix" -le 128 ] || return 1
            valid_ipv6 "$vc_addr" || return 1
            ;;
        *)
            [ -z "$vc_prefix" ] || [ "$vc_prefix" -le 32 ] || return 1
            printf '%s\n' "$vc_addr" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' ||
                return 1
            vc_old_ifs=$IFS
            IFS=.
            # shellcheck disable=SC2086
            set -- $vc_addr
            IFS=$vc_old_ifs
            [ "$#" -eq 4 ] || return 1
            for vc_octet in "$@"; do
                case $vc_octet in
                    0) ;;
                    0*) return 1 ;;
                esac
                [ "$vc_octet" -le 255 ] || return 1
            done
            ;;
    esac
    return 0
}
for c in $cidrs; do
    case $c in -*) refuse "invalid --allow-cidr value: $c" ;; esac
    valid_cidr "$c" || refuse "invalid --allow-cidr value: $c"
done

[ "$(id -u)" -eq 0 ] || refuse 'run as root'
[ -n "$port" ] || usage
[ -n "$password_file" ] || usage

case $port in
    ''|*[!0-9]*) refuse "port is not a decimal number: $port" ;;
esac
[ "$port" -ge 1024 ] || refuse "port must be >= 1024: the service runs unprivileged"
[ "$port" -le 65535 ] || refuse "port must be <= 65535"

if [ "$password_file" = - ]; then
    # Read stdin to EOF. `cat` (through command substitution) strips the
    # trailing newlines, so a key produced by `base64 -w0` (no final newline)
    # is accepted, while an embedded newline still fails the base64 charset
    # check below.
    psk=$(cat) || refuse 'cannot read the pre-shared key from stdin'
else
    [ -r "$password_file" ] || refuse "cannot read password file: $password_file"
    psk=$(head -n 1 -- "$password_file") || refuse "cannot read password file: $password_file"
fi
[ -n "$psk" ] || refuse 'pre-shared key is empty'
psk=$(printf '%s' "$psk" | tr -d '\r')
case $psk in
    ''|*[!A-Za-z0-9+/=]*) refuse 'pre-shared key must be base64 (A-Z a-z 0-9 + / =)' ;;
esac
printf '%s' "$psk" | grep -Eq '^[A-Za-z0-9+/]{43}=$' ||
    refuse 'pre-shared key must be 44 base64 characters encoding 32 bytes'
psk_bytes=$(printf '%s' "$psk" | base64 -d 2>/dev/null | wc -c)
[ "$psk_bytes" -eq 32 ] || refuse 'pre-shared key must decode to exactly 32 bytes'

# Tools used anywhere below, including the structured parsers. `nft` is
# mandatory: without it the live table cannot be inspected, snapshotted or
# restored, and the state would have to be guessed.
for tool in systemctl useradd groupadd getent sha256sum awk sed base64 install \
            ss stat cmp mktemp date find sort diff tr uname id chmod chown cp \
            mv rm mkdir rmdir dirname ip nft; do
    command -v "$tool" >/dev/null 2>&1 || refuse "missing required tool: $tool"
done

# ---- private scratch root --------------------------------------------------
SESSION=$(mktemp -d "${TMPDIR:-/tmp}/proxy-relay.XXXXXX") ||
    { printf '%s\n' 'install: cannot create a private scratch directory' >&2; exit 1; }
chmod 0700 "$SESSION" || { printf '%s\n' "install: cannot restrict $SESSION" >&2; exit 1; }

# A compensation verdict should survive a log path that cannot be written.
# The durable copy is attempted in the transaction's own backup directory; the
# session copy is a second chance for the window before that directory exists.
# Every write here is best effort: if both paths fail there is no record, and
# the caller must treat the outcome as unknown. Nothing here may abort the
# EXIT handler.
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
# pre-shared key readable in a kept scratch directory. `shred` is used when
# present; when it is absent or fails, the file is overwritten with zeros in
# 4096-byte blocks and then unlinked. Both can fail. The return status is the
# only proof: true only when the path is gone.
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
# The directory holds the raw key (`psk`), the rendered config and its
# derivatives (`config.json`, `config.test.json`, `config.redacted`,
# `config.test.redacted`), plus query/log scratch files. Only the `result`
# record is retained; every other path is wiped. A path that is still present
# afterwards makes this return 1; the caller must report that, never assume a
# clean directory.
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
        # Attempted before any announcement: if stderr is gone, a copy may
        # still be on disk. The exit status below comes from the restore checks
        # alone, never from whether this write (or any note) succeeded.
        if ! write_result "$f_state" "$f_rc"; then
            # No durable result under the backup root. Keep the scratch
            # directory for its result line, but wipe every file that could
            # contain the key first. A wipe that cannot be verified is named
            # in the result record and on stderr; it is never called clean.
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
    fi
    if [ -n "${SESSION:-}" ] && [ "$f_keep_session" = no ]; then
        rm -rf -- "$SESSION" 2>/dev/null ||
            note "cleanup: could not remove the scratch directory $SESSION"
    fi
    exit "$f_rc"
}
trap finalize EXIT
trap 'exit 130' HUP INT TERM

# ---- listening port and SSH port ------------------------------------------
# Capture `ss` output and check its exit status first: a failed query must
# never be mistaken for "the port is free".
if ! ss -lnt >"$SESSION/ss.out" 2>"$SESSION/ss.err"; then
    ss_rc=$?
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

# Refuse the SSH port explicitly: taking it over can lock the operator out.
# When the SSH port cannot be established (no usable `sshd -T`, no Port line)
# the state is "unknown": the installer does not guess 22, it says so and only
# vouches for the listeners it actually checked through `ss`.
ssh_ports=
ssh_source=
if command -v sshd >/dev/null 2>&1 &&
    sshd -T >"$SESSION/sshd-t.out" 2>"$SESSION/sshd-t.err"; then
    ssh_ports=$(awk '$1 == "port" { print $2 }' "$SESSION/sshd-t.out")
    ssh_source='sshd -T'
elif [ -r /etc/ssh/sshd_config ]; then
    ssh_ports=$(awk 'tolower($1) == "port" { print $2 }' /etc/ssh/sshd_config 2>/dev/null || :)
    if [ -n "$ssh_ports" ]; then ssh_source=/etc/ssh/sshd_config; fi
fi
ssh_state=unknown
for ssh_port in $ssh_ports; do
    case $ssh_port in ''|*[!0-9]*) continue ;; esac
    ssh_state=known
    if [ "$port" -eq "$ssh_port" ]; then
        refuse "port $port is the SSH port; choose another port"
    fi
done

case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) refuse "unsupported architecture: $(uname -m)" ;;
esac
xray_src=$PKG_ROOT/vendor/relay/$arch/xray
[ -f "$xray_src" ] || refuse "missing bundled binary: vendor/relay/$arch/xray"

# ---- package manifest ------------------------------------------------------
# `sha256sum -c` alone is not enough: GNU sha256sum exits 0 while warning about
# a malformed line, so every line is format-checked, the listed set must equal
# the files that are actually present (an extra file is a refusal), and the
# digest check runs with --strict. A mismatch is a refusal, never a warning.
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

# Three states, not two. `is-active` exits 0 when the unit is running and 3
# when it is not; any other status (no systemd bus, a permission error, a unit
# name systemd rejects) means the answer is unknown, and an unknown answer must
# never be read as "not running".
systemctl_active_rc=0
systemctl is-active --quiet proxy-relay.service >/dev/null 2>&1 || systemctl_active_rc=$?
case $systemctl_active_rc in
    0)
        refuse 'proxy-relay.service is running; stop it before reinstalling (systemctl stop proxy-relay)'
        ;;
    3)
        : # inactive: safe to continue
        ;;
    *)
        refuse "cannot determine whether proxy-relay.service is active (systemctl is-active exited $systemctl_active_rc); refusing to guess"
        ;;
esac

# ---- nftables state, replayable export, comparison snapshot ---------------
nft_bin=$(command -v nft)

# present / absent / unknown from a structured query. Never from stderr text,
# never from /proc. Anything that cannot be parsed is "unknown".
#
# The flattened table list is written to FLAT_OUT by *this* call. FLAT_OUT is
# removed first and only a successful parse leaves a non-empty file behind, so
# a caller may consume FLAT_OUT only when the printed state is present/absent:
# a failed or empty query can never hand a previous call's list to the next
# snapshot.
nft_state() { # FLAT_OUT
    ns_flat=$1
    if ! rm -f -- "$ns_flat" 2>/dev/null; then
        note "cannot clear $ns_flat before the nft query"
        printf 'unknown\n'
        return 0
    fi
    if ! "$nft_bin" -j list tables >"$SESSION/nft-tables.json" 2>"$SESSION/nft-query.err"; then
        note "nft -j list tables failed: $(sed -n '1,3p' "$SESSION/nft-query.err" | tr '\n' ' ')"
        printf 'unknown\n'
        return 0
    fi
    if ! awk -f "$PKG_ROOT/lib/jsonflat.awk" "$SESSION/nft-tables.json" \
        >"$ns_flat" 2>"$SESSION/nft-parse.err"; then
        note "cannot parse the nft table list: $(sed -n '1,1p' "$SESSION/nft-parse.err")"
        printf 'unknown\n'
        return 0
    fi
    if [ ! -s "$ns_flat" ]; then
        note "the flattened nft table list is empty"
        printf 'unknown\n'
        return 0
    fi
    if awk -f "$PKG_ROOT/lib/nftables.awk" -v want_family=inet -v want_name=proxy_relay \
        "$ns_flat" >"$SESSION/nft-state.txt" 2>"$SESSION/nft-state.err"; then
        cat "$SESSION/nft-state.txt"
        return 0
    fi
    note "cannot interpret the nft table list: $(sed -n '1,1p' "$SESSION/nft-state.err")"
    printf 'unknown\n'
}

strip_handles() {
    sed -e 's/, "handle": [0-9]*//g' \
        -e 's/"handle": [0-9]*, //g' \
        -e 's/"handle": [0-9]*//g' \
        -e 's/, "bytes": [0-9]*//g' \
        -e 's/"bytes": [0-9]*, //g' \
        -e 's/, "packets": [0-9]*//g' \
        -e 's/"packets": [0-9]*, //g'
}

# Two independent representations of one live table: the replayable text (fed
# back to `nft -f` on rollback) and the structured export with volatile fields
# (handles, counters) removed, used for the comparison.
nft_export_live() { # DEST_TEXT DEST_JSON
    "$nft_bin" list table inet proxy_relay >"$1" 2>"$SESSION/nft-export.err" || return 1
    [ -s "$1" ] || return 1
    "$nft_bin" -j list table inet proxy_relay >"$SESSION/nft-export.json" \
        2>>"$SESSION/nft-export.err" || return 1
    strip_handles <"$SESSION/nft-export.json" >"$2" || return 1
    [ -s "$2" ] || return 1
}

# Every table except table inet proxy_relay, rendered text, in nft order.
# FLAT must be the flattened list from a *successful* query made by this run;
# the empty-file check is the guard that stops a stale or half-written list
# from producing a snapshot that proves nothing.
snapshot_neighbours() { # FLAT DEST
    sn_flat=$1
    sn_dest=$2
    if [ ! -s "$sn_flat" ]; then
        note "no current flattened table list at $sn_flat; refusing to reuse an older snapshot"
        return 1
    fi
    awk -f "$PKG_ROOT/lib/nftneighbours.awk" -v skip_family=inet -v skip_name=proxy_relay \
        "$sn_flat" >"$SESSION/neigh.list" 2>"$SESSION/neigh.err" || return 1
    : >"$sn_dest" || return 1
    while IFS=$(printf '\t') read -r sn_fam sn_name; do
        [ -n "$sn_fam" ] || continue
        printf '=== %s %s\n' "$sn_fam" "$sn_name" >>"$sn_dest" || return 1
        "$nft_bin" list table "$sn_fam" "$sn_name" >>"$sn_dest" 2>>"$SESSION/neigh.err" || return 1
    done <"$SESSION/neigh.list"
    return 0
}

nft_prestate=$(nft_state "$SESSION/nft-tables.flat")
nft_had=no
case $nft_prestate in
    absent)
        nft_had=no
        ;;
    present)
        nft_had=yes
        nft_export_live "$SESSION/nft-live.txt" "$SESSION/nft-json.txt" ||
            refuse 'table inet proxy_relay exists but its live rules cannot be exported for rollback'
        ;;
    *)
        refuse 'cannot determine whether table inet proxy_relay exists (structured nft query failed); refusing to guess'
        ;;
esac
snapshot_neighbours "$SESSION/nft-tables.flat" "$SESSION/neigh.before" ||
    refuse 'cannot export the neighbouring nft tables; without that snapshot the post-install comparison is meaningless'

# ---- this host's global addresses -----------------------------------------
# `ip -j` is the only source: a hostname or /proc fallback is not a structured
# answer. Each family is queried twice - `scope global` and the full dump,
# filtered by scope - and the two sets must agree, so a truncated or filtered
# dump cannot silently drop an address. Any non-zero exit, any stderr (which is
# where "Dump was interrupted" lands), invalid JSON, an unexpected field or an
# address that is not a plain literal is a refusal.
collect_family() { # FAMILY(4|6)
    cf_f=$1
    cf_scope=$SESSION/ip$cf_f.scope.json
    cf_all=$SESSION/ip$cf_f.all.json
    if ! LC_ALL=C ip -j -"$cf_f" addr show scope global >"$cf_scope" 2>"$SESSION/ip$cf_f.scope.err"; then
        sed -n '1,5p' "$SESSION/ip$cf_f.scope.err" >&2 || :
        refuse "cannot enumerate IPv$cf_f addresses: 'ip -j -$cf_f addr show scope global' failed"
    fi
    if [ -s "$SESSION/ip$cf_f.scope.err" ]; then
        sed -n '1,5p' "$SESSION/ip$cf_f.scope.err" >&2 || :
        refuse "the IPv$cf_f address dump wrote to stderr; treating it as truncated"
    fi
    awk -f "$PKG_ROOT/lib/jsonflat.awk" "$cf_scope" \
        >"$SESSION/ip$cf_f.scope.flat" 2>"$SESSION/ip$cf_f.scope.parse" ||
        refuse "malformed JSON in the IPv$cf_f address dump: $(sed -n '1,1p' "$SESSION/ip$cf_f.scope.parse")"
    awk -f "$PKG_ROOT/lib/ipglobals.awk" -v fam="$cf_f" -v mode=filtered \
        "$SESSION/ip$cf_f.scope.flat" >"$SESSION/ip$cf_f.scope.addr" \
        2>"$SESSION/ip$cf_f.scope.check" ||
        refuse "invalid IPv$cf_f address records: $(sed -n '1,1p' "$SESSION/ip$cf_f.scope.check")"

    if ! LC_ALL=C ip -j -"$cf_f" addr show >"$cf_all" 2>"$SESSION/ip$cf_f.all.err"; then
        sed -n '1,5p' "$SESSION/ip$cf_f.all.err" >&2 || :
        refuse "cannot cross-check IPv$cf_f addresses: 'ip -j -$cf_f addr show' failed"
    fi
    if [ -s "$SESSION/ip$cf_f.all.err" ]; then
        sed -n '1,5p' "$SESSION/ip$cf_f.all.err" >&2 || :
        refuse "the full IPv$cf_f dump wrote to stderr; treating it as truncated"
    fi
    awk -f "$PKG_ROOT/lib/jsonflat.awk" "$cf_all" \
        >"$SESSION/ip$cf_f.all.flat" 2>"$SESSION/ip$cf_f.all.parse" ||
        refuse "malformed JSON in the full IPv$cf_f dump: $(sed -n '1,1p' "$SESSION/ip$cf_f.all.parse")"
    awk -f "$PKG_ROOT/lib/ipglobals.awk" -v fam="$cf_f" -v mode=all \
        "$SESSION/ip$cf_f.all.flat" >"$SESSION/ip$cf_f.all.raw" \
        2>"$SESSION/ip$cf_f.all.check" ||
        refuse "invalid IPv$cf_f address records in the full dump: $(sed -n '1,1p' "$SESSION/ip$cf_f.all.check")"

    LC_ALL=C sort -u "$SESSION/ip$cf_f.scope.addr" >"$SESSION/ip$cf_f.a" || refuse "cannot sort IPv$cf_f addresses"
    LC_ALL=C sort -u "$SESSION/ip$cf_f.all.raw" >"$SESSION/ip$cf_f.b" || refuse "cannot sort IPv$cf_f addresses"
    if ! cmp -s "$SESSION/ip$cf_f.a" "$SESSION/ip$cf_f.b"; then
        refuse "the scoped and full IPv$cf_f queries disagree; refusing to build a partial deny list"
    fi
}
collect_family 4
collect_family 6

own4=$(cat "$SESSION/ip4.a")
own6=$(cat "$SESSION/ip6.a")
if [ -z "$own4$own6" ]; then
    refuse 'this host reports no global IPv4 or IPv6 address; refusing to install a relay that could dial itself'
fi

# Fixed deny list. Loopback, RFC1918, CGNAT, link-local (includes the cloud
# metadata address 169.254.169.254), documentation/benchmark ranges, multicast
# and reserved space never get a dial; the relay's own global addresses are
# appended below so it cannot be used to reach itself.
blocked='0.0.0.0/8
10.0.0.0/8
100.64.0.0/10
127.0.0.0/8
169.254.0.0/16
172.16.0.0/12
192.0.0.0/24
192.0.2.0/24
192.168.0.0/16
198.18.0.0/15
198.51.100.0/24
203.0.113.0/24
224.0.0.0/4
240.0.0.0/4
255.255.255.255/32
::/128
::1/128
::/96
fc00::/7
fe80::/10
ff00::/8
2001:db8::/32'
for a in $own6; do
    blocked="$blocked
$a/128"
done
for a in $own4; do
    blocked="$blocked
$a/32"
done
ips_json=$(printf '%s\n' $blocked | awk 'NF && !seen[$0]++ {printf "%s\"%s\"", sep, $0; sep=","}')

# ---- candidate config and its derived test copy ---------------------------
printf '%s\n' "$psk" >"$SESSION/psk" || refuse 'cannot stage the key in the scratch directory'
relay_render_config "$PKG_ROOT/config/config.template.json" "$port" "$SESSION/psk" "$ips_json" \
    "$LOG_FILE" >"$SESSION/config.json" || refuse 'cannot render the config'
[ -s "$SESSION/config.json" ] || refuse 'config renderer produced an empty file'
relay_render_config "$PKG_ROOT/config/config.template.json" "$port" "$SESSION/psk" "$ips_json" \
    "$SESSION/error.log" >"$SESSION/config.test.json" || refuse 'cannot render the test config'

# The test copy must differ from the install candidate in log.error and nowhere
# else. Both files come from the same renderer, so redacting the error line
# must make them byte-identical; that is the proof, and it also proves the line
# exists exactly once.
redact_error() {
    sed 's|^\([[:space:]]*"error"[[:space:]]*:[[:space:]]*\)".*"\([[:space:]]*,*\)$|\1"@ERROR@"\2|' -- "$1"
}
redact_error "$SESSION/config.json" >"$SESSION/config.redacted" || refuse 'cannot normalise the config for comparison'
redact_error "$SESSION/config.test.json" >"$SESSION/config.test.redacted" || refuse 'cannot normalise the test config for comparison'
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

# ---- firewall file --------------------------------------------------------
if [ -n "$cidrs" ]; then
    {
        printf 'add table inet proxy_relay\n'
        printf 'delete table inet proxy_relay\n'
        printf 'table inet proxy_relay {\n'
        printf '  chain input {\n'
        printf '    type filter hook input priority -10; policy accept;\n'
        printf '    iifname "lo" accept\n'
        for c in $cidrs; do
            case $c in
                *:*) printf '    ip6 saddr %s tcp dport %s accept\n' "$c" "$port" ;;
                *)   printf '    ip saddr %s tcp dport %s accept\n' "$c" "$port" ;;
            esac
        done
        printf '    tcp dport %s drop\n' "$port"
        printf '  }\n'
        printf '}\n'
    } >"$SESSION/firewall.nft" || refuse 'cannot render the firewall ruleset'
    if ! "$nft_bin" -c -f "$SESSION/firewall.nft" >"$SESSION/nft-check.log" 2>&1; then
        sed -n '1,120p' "$SESSION/nft-check.log" >&2
        refuse 'nftables rejected the generated ruleset'
    fi
    firewall_pre="ExecStartPre=+$nft_bin -f $ETC_DIR/firewall.nft"
else
    firewall_pre="# no --allow-cidr: the source filter is not installed"
fi

sed -e "s|@XRAY@|$OPT_DIR/xray|g" \
    -e "s|@CONFIG@|$ETC_DIR/config.json|g" \
    -e "s|@FIREWALL_PRE@|$firewall_pre|g" \
    "$PKG_ROOT/systemd/proxy-relay.service.in" >"$SESSION/proxy-relay.service" ||
    refuse 'cannot render the unit'

# ---- log path feasibility (read-only) -------------------------------------
# This is a check, not a proof: the directory is created in the commit phase,
# and a failure there is compensated (exit 3/4), never reported as a refusal.
# A symlinked directory or log file is refused outright, because writing
# through it could land anywhere.
log_mode=create
if [ -L "$LOG_DIR" ]; then
    refuse "$LOG_DIR is a symbolic link; refusing to write through it"
elif [ -d "$LOG_DIR" ]; then
    [ -w "$LOG_DIR" ] || refuse "log directory $LOG_DIR is not writable (read-only filesystem?)"
    stat -c '%a' -- "$LOG_DIR" >/dev/null 2>&1 || refuse "cannot stat the log directory $LOG_DIR"
    log_mode=exists
elif [ -e "$LOG_DIR" ]; then
    refuse "$LOG_DIR exists and is not a directory"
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

# ---- unit pre-state (read-only) -------------------------------------------
# Only the *existence* is recorded, so compensation knows which load state to
# expect after it puts the unit back. The state itself is read after the
# rollback's daemon-reload, where it is meaningful.
unit_existed=no
if [ -L "$UNIT" ] || [ -e "$UNIT" ]; then unit_existed=yes; fi

# ---- backup roots (read-only) ---------------------------------------------
# The commit phase creates /var/lib/proxy-relay/backups when it is absent and
# restricts an existing backups/ to 0700. Both paths are checked here first:
# a symbolic link would redirect the write (and the chmod) somewhere else, a
# non-directory cannot hold the transaction, and a directory not owned by root
# would let another user read or replace the recorded pre-install objects.
# An existing backups/ is recorded now, because the commit phase is about to
# change its mode; compensation puts the original mode/uid/gid back.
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

# ---- published file targets (read-only) -----------------------------------
# Every path the commit phase publishes as a regular file must be absent or a
# regular file *now*. GNU `mv` moves a source file into a directory target
# (config.json/.proxy-relay-publish.XXXX) instead of replacing it; the config
# verification then fails, and only the directory's mode/uid/gid are restored,
# leaving the candidate inside. Rejecting the shape here keeps that branch out
# of the normal path. The publish helper re-checks immediately before rename as
# defence in depth, and a directory-class restore registers any publish
# temporary it finds as residue.
preflight_publish_target() { # PATH
    if [ -L "$1" ]; then
        refuse "$1 is a symbolic link; a published target must be a regular file"
    elif [ -e "$1" ] && [ ! -f "$1" ]; then
        refuse "$1 exists and is not a regular file; refusing to publish over it"
    fi
}
preflight_publish_target "$OPT_DIR/xray"
preflight_publish_target "$OPT_DIR/config.template.json"
preflight_publish_target "$OPT_DIR/VERSION"
preflight_publish_target "$OPT_DIR/status.sh"
preflight_publish_target "$ETC_DIR/config.json"
preflight_publish_target "$ETC_DIR/firewall.nft"
preflight_publish_target "$UNIT"

# ---- dry run --------------------------------------------------------------
if [ "$dry_run" = yes ]; then
    say "dry run: proxy-relay $(cat "$PKG_ROOT/VERSION") would be installed"
    say "  binary:  $OPT_DIR/xray ($arch)"
    say "  config:  $ETC_DIR/config.json (0640 root:$GROUP_NAME), port $port, TCP only"
    say "  unit:    $UNIT (User=$USER_NAME, not started)"
    say "  block:   $(printf '%s\n' "$blocked" | awk 'NF' | wc -l) address ranges denied"
    say "  own:     $(printf '%s\n' $own4 $own6 | awk 'NF' | wc -l) global address(es) of this host on the deny list"
    if [ -n "$cidrs" ]; then
        say "  filter:  $ETC_DIR/firewall.nft applied at once and at service start via nftables"
    else
        say "  filter:  none; the listening port would be reachable from anywhere"
    fi
    say "  log:     $LOG_DIR ($log_mode) and $LOG_FILE (managed only if it exists)"
    say "  nft:     table inet proxy_relay is $nft_prestate"
    case $ssh_state in
        known) say "  ssh:     port(s) $ssh_ports checked (source: $ssh_source)" ;;
        *)     say "  ssh:     port unknown; only the listeners seen by ss were checked" ;;
    esac
    say '  preflight only: the config was validated by the bundled binary; whether'
    say '  the unprivileged user can bind the port or write the log is not proven.'
    say '--- unit ---'
    cat "$SESSION/proxy-relay.service"
    say '--- config (key redacted) ---'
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

publish() { # SRC MODE OWNER DEST
    pb_src=$1
    pb_mode=$2
    pb_owner=$3
    pb_dest=$4
    pb_dir=$(dirname -- "$pb_dest") || return 1
    pb_tmp=$(mktemp "$pb_dir/.proxy-relay-publish.XXXXXX") || return 1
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

item_restore() { # LABEL
    ir_label=$1
    ir_ok=yes
    if ! IFS=$(printf '\t') read -r ir_kind ir_mode ir_uid ir_gid ir_path <"$BK/items/$ir_label.state"; then
        return 1
    fi
    case $ir_kind in
        none)
            if [ -d "$ir_path" ] && [ ! -L "$ir_path" ]; then
                rmdir -- "$ir_path" 2>/dev/null || ir_ok=no
            else
                rm -f -- "$ir_path" 2>/dev/null || ir_ok=no
            fi
            path_absent "$ir_path" || ir_ok=no
            ;;
        file)
            ir_dir=$(dirname -- "$ir_path")
            ir_tmp=$(mktemp "$ir_dir/.proxy-relay-restore.XXXXXX") || return 1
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
            # A directory restore cannot remove a file that a publish left
            # inside it (that is the failure this installer now refuses in
            # phase A). If one is still there, name it in the residue list so
            # the verdict never hides it.
            for ir_res in "$ir_path"/.proxy-relay-publish.*; do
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

compensate_nft() {
    cn_ok=yes
    if [ "$nft_had" = yes ]; then
        {
            printf 'add table inet proxy_relay\n'
            printf 'delete table inet proxy_relay\n'
            cat "$BK/nft-live.txt"
        } >"$BK/nft-restore.nft" || return 1
        if ! "$nft_bin" -f "$BK/nft-restore.nft" >/dev/null 2>"$SESSION/nft-restore.err"; then
            sed -n '1,20p' "$SESSION/nft-restore.err" >&2 || :
            note 'rollback: the one-shot nft batch could not restore the table'
            return 1
        fi
        if ! nft_export_live "$SESSION/nft-after.txt" "$SESSION/nft-after.json"; then
            note 'rollback: cannot export the restored nft table'
            return 1
        fi
        cmp -s -- "$BK/nft-live.txt" "$SESSION/nft-after.txt" ||
            { note 'rollback: the restored rules differ from the pre-install export'; cn_ok=no; }
        cmp -s -- "$BK/nft-json.txt" "$SESSION/nft-after.json" ||
            { note 'rollback: the restored structured export differs from the pre-install snapshot'; cn_ok=no; }
    else
        {
            printf 'add table inet proxy_relay\n'
            printf 'delete table inet proxy_relay\n'
        } >"$BK/nft-remove.nft" || return 1
        if ! "$nft_bin" -f "$BK/nft-remove.nft" >/dev/null 2>"$SESSION/nft-restore.err"; then
            sed -n '1,20p' "$SESSION/nft-restore.err" >&2 || :
            note 'rollback: the one-shot nft batch could not remove the table'
            return 1
        fi
        cn_state=$(nft_state "$SESSION/nft-tables.cn.flat")
        if [ "$cn_state" != absent ]; then
            note "rollback: nft table state is $cn_state, not absent; the removal is not proven"
            cn_ok=no
        fi
    fi
    [ "$cn_ok" = yes ]
}

# Read the unit load state as three states: a value, or a failed query. An
# empty answer is a failed query, never "not loaded": `systemctl show
# --value` prints nothing when it could not answer, and that must not be
# mistaken for a clean state.
unit_load_state() { # prints the state; non-zero when the query failed
    uls=$(systemctl show -p LoadState --value proxy-relay.service 2>/dev/null) || return 1
    [ -n "$uls" ] || return 1
    printf '%s\n' "$uls"
}

# What the load state must be after compensation: the unit is back exactly as
# it was, so an originally absent unit must read not-found and an originally
# present one must read loaded.
unit_expected_load_state() { # -> "loaded" | "not-found"
    if [ "${unit_existed:-no}" = yes ]; then
        printf 'loaded\n'
    else
        printf 'not-found\n'
    fi
}

compensate() {
    ROLLBACK_OK=yes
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

    if [ -f "$BK/nft-attempted" ]; then
        compensate_nft || ROLLBACK_OK=no
    else
        note 'rollback: the nftables table was never touched'
    fi

    # The rollback writes its own verdict, so it must read the live state with
    # a query made *now*. A failure here is exit 4: without a fresh flattened
    # list there is nothing that can prove the table was put back, and the
    # neighbour snapshot must never fall back to the pre-install list.
    rb_nft_state=$(nft_state "$SESSION/nft-tables.rb.flat")
    rb_nft_expect=absent
    if [ "$nft_had" = yes ]; then rb_nft_expect=present; fi
    if [ "$rb_nft_state" = unknown ]; then
        note 'rollback: cannot re-read the nftables table state; the neighbour comparison is not attempted'
        ROLLBACK_OK=no
    else
        if [ "$rb_nft_state" != "$rb_nft_expect" ]; then
            note "rollback: nftables table state is $rb_nft_state, expected $rb_nft_expect"
            ROLLBACK_OK=no
        fi
        if snapshot_neighbours "$SESSION/nft-tables.rb.flat" "$SESSION/neigh.after"; then
            if ! cmp -s -- "$BK/neigh.before" "$SESSION/neigh.after"; then
                note 'rollback: the neighbouring nft tables differ from the pre-install snapshot'
                ROLLBACK_OK=no
            fi
        else
            note 'rollback: cannot re-read the neighbouring nft tables'
            ROLLBACK_OK=no
        fi
    fi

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
        note 'rollback objects restored: files (bytes, type, mode, uid, gid), directories (type, mode, uid, gid), nftables table'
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
    vi_uid=$(id -u "$USER_NAME" 2>/dev/null) || return 1
    vi_gid=$(id -g "$USER_NAME" 2>/dev/null) || return 1
    verify_file "$OPT_DIR/xray" "$xray_src" 755 0 0 || return 1
    verify_file "$OPT_DIR/config.template.json" "$PKG_ROOT/config/config.template.json" 644 0 0 || return 1
    verify_file "$OPT_DIR/VERSION" "$PKG_ROOT/VERSION" 644 0 0 || return 1
    verify_file "$OPT_DIR/status.sh" "$PKG_ROOT/status.sh" 755 0 0 || return 1
    verify_file "$ETC_DIR/config.json" "$SESSION/config.json" 640 0 "$vi_gid" || return 1
    verify_file "$UNIT" "$SESSION/proxy-relay.service" 644 0 0 || return 1
    if [ -n "$cidrs" ]; then
        verify_file "$ETC_DIR/firewall.nft" "$SESSION/firewall.nft" 644 0 0 || return 1
        [ "$(nft_state "$SESSION/nft-tables.verify.flat")" = present ] || return 1
        "$nft_bin" list table inet proxy_relay >"$SESSION/nft-installed.txt" 2>/dev/null || return 1
        grep -q "tcp dport $port drop" "$SESSION/nft-installed.txt" || return 1
        grep -q 'iifname "lo" accept' "$SESSION/nft-installed.txt" || return 1
        for c in $cidrs; do
            grep -Fq -- "$c" "$SESSION/nft-installed.txt" || return 1
        done
    else
        [ ! -e "$ETC_DIR/firewall.nft" ] || return 1
        [ "$(nft_state "$SESSION/nft-tables.verify2.flat")" = absent ] || return 1
    fi
    [ -d "$LOG_DIR" ] && [ ! -L "$LOG_DIR" ] || return 1
    [ "$(stat -c '%a %u %g' -- "$LOG_DIR" 2>/dev/null)" = "750 $vi_uid $vi_gid" ] || return 1
    if [ -e "$LOG_FILE" ]; then
        [ -f "$LOG_FILE" ] && [ ! -L "$LOG_FILE" ] || return 1
        [ "$(stat -c '%a %u %g' -- "$LOG_FILE" 2>/dev/null)" = "640 $vi_uid $vi_gid" ] || return 1
    fi
    return 0
}

# ---- commit ---------------------------------------------------------------
mutation=yes

backup_var_created=no
if [ ! -d "$BACKUP_VAR" ]; then backup_var_created=yes; fi
mkdir -p -m 0700 "$BACKUP_VAR" || commit_fail 'cannot create /var/lib/proxy-relay'
backup_root_created=no
if [ ! -d "$BACKUP_ROOT" ]; then backup_root_created=yes; fi
# mkdir -p leaves an existing directory's mode alone; the restriction is a
# separate step below, after its pre-state is in the manifest.
mkdir -p -m 0700 "$BACKUP_ROOT" || commit_fail 'cannot create the backup root'
BK=$(mktemp -d "$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") ||
    commit_fail 'cannot create a private backup directory'
MANIFEST=$BK/manifest
ATTEMPTED=$BK/attempted
mkdir -p "$BK/items" || commit_fail 'cannot prepare the backup directory'
: >"$MANIFEST"
: >"$ATTEMPTED"
: >"$BK/residue"
printf 'var_created=%s\nroot_created=%s\n' "$backup_var_created" "$backup_root_created" >"$BK/pre" ||
    commit_fail 'cannot record the backup-root pre-state'

# The backup root is an ordinary transaction object: its pre-state goes into
# the manifest before the chmod that could change it, so compensation restores
# the original mode/uid/gid and verifies them. A root created by this run is
# recorded as the 0700 directory it is and left in place (listed as residue).
item_prepare backup_root "$BACKUP_ROOT" || commit_fail "cannot record $BACKUP_ROOT"
item_mark backup_root
chmod 0700 "$BACKUP_ROOT" || commit_fail 'cannot restrict the backup root'

cp -p -- "$SESSION/neigh.before" "$BK/neigh.before" ||
    commit_fail 'cannot store the neighbouring-table snapshot in the backup'
if [ "$nft_had" = yes ]; then
    cp -p -- "$SESSION/nft-live.txt" "$BK/nft-live.txt" ||
        commit_fail 'cannot store the nft replay text in the backup'
    cp -p -- "$SESSION/nft-json.txt" "$BK/nft-json.txt" ||
        commit_fail 'cannot store the nft comparison snapshot in the backup'
fi

# ---- installation identity -------------------------------------------------
# One identity per state directory. It is generated the first time this
# directory is used and then preserved by every reinstall and by uninstall, so
# it identifies "this installation" and not "this run". An accounts record
# carries it; a record whose id is not the one on disk was not written by this
# installation (it belongs to another host, or to a state directory that was
# replaced) and proves nothing about the accounts here.
new_install_id() {
    ni_id=
    if [ -r /dev/urandom ] && command -v od >/dev/null 2>&1; then
        ni_id=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null) || ni_id=
        ni_id=$(printf '%s' "$ni_id" | tr -d ' \n') || ni_id=
    fi
    case ${ni_id:-} in
        *[!0-9a-f]*|'') ni_id= ;;
    esac
    if [ "${#ni_id}" -ne 32 ]; then
        ni_id=$( { date -u +%s 2>/dev/null || :; printf '%s %s\n' "$$" "${HOSTNAME:-}"; } |
            sha256sum 2>/dev/null | awk '{ print substr($1, 1, 32) }') || ni_id=
    fi
    case ${ni_id:-} in
        *[!0-9a-f]*|'') return 1 ;;
    esac
    [ "${#ni_id}" -eq 32 ] || return 1
    printf '%s\n' "$ni_id"
}

install_id=
if [ -f "$INSTALL_ID" ] && [ ! -L "$INSTALL_ID" ]; then
    while IFS= read -r ii_line || [ -n "${ii_line:-}" ]; do
        install_id=$ii_line
        break
    done <"$INSTALL_ID"
    case ${install_id:-} in
        *[!0-9a-f]*|'') install_id= ;;
    esac
    [ "${#install_id}" -eq 32 ] || install_id=
fi
[ -n "$install_id" ] || install_id=$(new_install_id) ||
    commit_fail 'cannot generate an installation identity'

# The identity is a transaction object like every other target: its pre-state
# goes into the manifest before it is written, so a failed commit restores the
# old file (or removes one this run created) and never leaves a half-written id
# behind.
item_prepare install_id "$INSTALL_ID" || commit_fail "cannot record $INSTALL_ID"
item_mark install_id
id_tmp=$BK/install-id
printf '%s\n' "$install_id" >"$id_tmp" ||
    commit_fail 'cannot stage the installation identity'
publish "$id_tmp" 0644 root:root "$INSTALL_ID" ||
    commit_fail "cannot install $INSTALL_ID"
cmp -s -- "$id_tmp" "$INSTALL_ID" ||
    commit_fail 'the installation identity on disk differs from what was staged'
rm -f -- "$id_tmp" || note "cleanup: could not remove the staged installation identity $id_tmp"

# Read back the account record as a whole, not just its state: the state alone
# cannot tell an account this installation made from one that was deleted and
# re-created under the same name.
account_lookup() { # TYPE NAME -> ac_found, ac_state, ac_id, ac_uid, ac_gid
    ac_found=no
    ac_state=
    ac_id=
    ac_uid=
    ac_gid=
    [ -f "$ACCOUNTS" ] && [ ! -L "$ACCOUNTS" ] || return 0
    while IFS= read -r al_line || [ -n "${al_line:-}" ]; do
        case $al_line in
            ''|'#'*) continue ;;
            *:*:*) ;;
            *) continue ;;
        esac
        al_rest=${al_line#*:}
        al_type=${al_line%%:*}
        al_name=${al_rest%%:*}
        al_rest=${al_rest#*:}
        [ "$al_type" = "$1" ] && [ "$al_name" = "$2" ] || continue
        ac_found=yes
        ac_state=${al_rest%%:*}
        al_rest=${al_rest#*:}
        while [ -n "$al_rest" ]; do
            al_field=${al_rest%%:*}
            case $al_field in
                install-id=*) ac_id=${al_field#install-id=} ;;
                uid=*) ac_uid=${al_field#uid=} ;;
                gid=*) ac_gid=${al_field#gid=} ;;
            esac
            case $al_rest in
                *:*) al_rest=${al_rest#*:} ;;
                *) al_rest= ;;
            esac
        done
        return 0
    done <"$ACCOUNTS"
    return 0
}

# The account record is the proof uninstall.sh needs. It is decided here, at
# the moment each account is met:
#
#   no record, account absent      -> this run creates it: `created`
#   no record, account present     -> it pre-dated the installation: `reused`
#   record + live uid:gid + install-id all agree
#                                  -> the recorded state is carried forward, so
#                                     an account this package made stays
#                                     `created` across reinstalls, and one it
#                                     did not make stays `reused`
#   record, but the identity differs (uid/gid changed, install-id foreign, or
#   the record says `deleted`)
#                                  -> the name now points at something this
#                                     installation did not create: `reused`,
#                                     with a note naming the mismatch. The old
#                                     `created` claim is never transferred to
#                                     the new account.
#
# The record is written further down, next to managed.list, and removed again
# if the commit fails.
acct_group=reused
acct_group_gid=
if ! getent group "$GROUP_NAME" >/dev/null 2>&1; then
    acct_group=created
    printf 'group:%s\n' "$GROUP_NAME" >>"$BK/residue"
    groupadd --system "$GROUP_NAME" || commit_fail 'cannot create the proxy-relay group'
    acct_group_gid=$(getent group "$GROUP_NAME" | awk -F: '{ print $3 }') ||
        commit_fail 'cannot read the gid of the proxy-relay group'
    case ${acct_group_gid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay group has no numeric gid' ;;
    esac
else
    acct_group_gid=$(getent group "$GROUP_NAME" | awk -F: '{ print $3 }') ||
        commit_fail 'cannot read the gid of the proxy-relay group'
    case ${acct_group_gid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay group has no numeric gid' ;;
    esac
    account_lookup group "$GROUP_NAME"
    if [ "$ac_found" = yes ] && [ "$ac_state" = created ] &&
        [ "$ac_id" = "$install_id" ] && [ "$ac_gid" = "$acct_group_gid" ]; then
        acct_group=created
    else
        acct_group=reused
        if [ "$ac_found" = yes ] && [ "$ac_state" = created ]; then
            note "group $GROUP_NAME exists with gid $acct_group_gid, but the record describes a gid ${ac_gid:-?} written by install-id ${ac_id:-?}; it was re-created outside this installation, recording it as reused"
        fi
    fi
fi
acct_user=reused
acct_user_uid=
acct_user_gid=
if ! getent passwd "$USER_NAME" >/dev/null 2>&1; then
    acct_user=created
    printf 'user:%s\n' "$USER_NAME" >>"$BK/residue"
    useradd --system --gid "$GROUP_NAME" --home-dir /nonexistent \
        --shell /usr/sbin/nologin --no-create-home "$USER_NAME" ||
        commit_fail 'cannot create the proxy-relay user'
    acct_user_uid=$(getent passwd "$USER_NAME" | awk -F: '{ print $3 }') ||
        commit_fail 'cannot read the uid of the proxy-relay user'
    acct_user_gid=$(getent passwd "$USER_NAME" | awk -F: '{ print $4 }') ||
        commit_fail 'cannot read the gid of the proxy-relay user'
    case ${acct_user_uid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay user has no numeric uid' ;;
    esac
    case ${acct_user_gid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay user has no numeric gid' ;;
    esac
else
    acct_user_uid=$(getent passwd "$USER_NAME" | awk -F: '{ print $3 }') ||
        commit_fail 'cannot read the uid of the proxy-relay user'
    acct_user_gid=$(getent passwd "$USER_NAME" | awk -F: '{ print $4 }') ||
        commit_fail 'cannot read the gid of the proxy-relay user'
    case ${acct_user_uid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay user has no numeric uid' ;;
    esac
    case ${acct_user_gid:-} in
        ''|*[!0-9]*) commit_fail 'the proxy-relay user has no numeric gid' ;;
    esac
    account_lookup user "$USER_NAME"
    if [ "$ac_found" = yes ] && [ "$ac_state" = created ] &&
        [ "$ac_id" = "$install_id" ] && [ "$ac_uid" = "$acct_user_uid" ] &&
        [ "$ac_gid" = "$acct_user_gid" ]; then
        acct_user=created
    else
        acct_user=reused
        if [ "$ac_found" = yes ] && [ "$ac_state" = created ]; then
            note "user $USER_NAME exists with uid:gid $acct_user_uid:$acct_user_gid, but the record describes uid:gid ${ac_uid:-?}:${ac_gid:-?} written by install-id ${ac_id:-?}; it was re-created outside this installation, recording it as reused"
        fi
    fi
fi

item_prepare opt_dir "$OPT_DIR" || commit_fail "cannot record $OPT_DIR"
item_mark opt_dir
install -d -m 0755 "$OPT_DIR" || commit_fail "cannot create $OPT_DIR"

item_prepare opt_xray "$OPT_DIR/xray" || commit_fail "cannot record $OPT_DIR/xray"
item_mark opt_xray
publish "$xray_src" 0755 root:root "$OPT_DIR/xray" || commit_fail "cannot install $OPT_DIR/xray"

item_prepare opt_template "$OPT_DIR/config.template.json" ||
    commit_fail "cannot record $OPT_DIR/config.template.json"
item_mark opt_template
publish "$PKG_ROOT/config/config.template.json" 0644 root:root \
    "$OPT_DIR/config.template.json" || commit_fail "cannot install $OPT_DIR/config.template.json"

# status.sh reads /opt/proxy-relay/VERSION. It is an ordinary managed file: the
# pre-state goes into the manifest before the publish, so a failed commit
# removes it again (or restores the previous file) like every other target.
item_prepare version "$OPT_DIR/VERSION" || commit_fail "cannot record $OPT_DIR/VERSION"
item_mark version
publish "$PKG_ROOT/VERSION" 0644 root:root "$OPT_DIR/VERSION" ||
    commit_fail "cannot install $OPT_DIR/VERSION"

# status.sh is installed beside VERSION so the operator never has to go back to
# the unpack directory. It reads the fixed /opt/proxy-relay path (see the script
# itself), so the installed copy is the one that must be verified. Same rules as
# VERSION: pre-state into the manifest first, so a failed commit removes it (or
# restores the previous copy) like every other target.
item_prepare status_sh "$OPT_DIR/status.sh" ||
    commit_fail "cannot record $OPT_DIR/status.sh"
item_mark status_sh
publish "$PKG_ROOT/status.sh" 0755 root:root "$OPT_DIR/status.sh" ||
    commit_fail "cannot install $OPT_DIR/status.sh"

item_prepare etc_dir "$ETC_DIR" || commit_fail "cannot record $ETC_DIR"
item_mark etc_dir
install -d -m 0750 -o root -g "$GROUP_NAME" "$ETC_DIR" || commit_fail "cannot create $ETC_DIR"

item_prepare etc_config "$ETC_DIR/config.json" || commit_fail "cannot record $ETC_DIR/config.json"
item_mark etc_config
publish "$SESSION/config.json" 0640 "root:$GROUP_NAME" "$ETC_DIR/config.json" ||
    commit_fail "cannot install $ETC_DIR/config.json"

item_prepare etc_firewall "$ETC_DIR/firewall.nft" || commit_fail "cannot record $ETC_DIR/firewall.nft"
if [ -n "$cidrs" ]; then
    item_mark etc_firewall
    publish "$SESSION/firewall.nft" 0644 root:root "$ETC_DIR/firewall.nft" ||
        commit_fail "cannot install $ETC_DIR/firewall.nft"
elif [ -e "$ETC_DIR/firewall.nft" ] || [ -L "$ETC_DIR/firewall.nft" ]; then
    item_mark etc_firewall
    rm -f -- "$ETC_DIR/firewall.nft" || commit_fail "cannot remove the old $ETC_DIR/firewall.nft"
fi

# The log directory and the explicit log.error file are the only log objects
# this installer manages. Other files already inside the directory are not
# read, renamed, chowned or chmodded.
#
# log.error is created here when it does not exist yet, so that its owner and
# mode are set by the installer instead of by whichever process writes first.
# It is a transaction object like every other created file: a failed commit
# removes it again (kind=none in the manifest). A log file that already exists
# is normalised, not recreated, and is not registered in the managed inventory
# below: the inventory only names log files this run created.
log_file_created=no
item_prepare log_dir "$LOG_DIR" || commit_fail "cannot record $LOG_DIR"
item_mark log_dir
install -d -m 0750 -o "$USER_NAME" -g "$GROUP_NAME" "$LOG_DIR" ||
    commit_fail "cannot create or normalise $LOG_DIR"
if [ -e "$LOG_FILE" ] || [ -L "$LOG_FILE" ]; then
    item_prepare log_file "$LOG_FILE" || commit_fail "cannot record $LOG_FILE"
    item_mark log_file
    chown "$USER_NAME:$GROUP_NAME" -- "$LOG_FILE" || commit_fail "cannot set the owner of $LOG_FILE"
    chmod 0640 -- "$LOG_FILE" || commit_fail "cannot set the mode of $LOG_FILE"
else
    log_file_created=yes
    item_prepare log_file_new "$LOG_FILE" || commit_fail "cannot record $LOG_FILE"
    item_mark log_file_new
    : >"$LOG_FILE" || commit_fail "cannot create $LOG_FILE"
    chown "$USER_NAME:$GROUP_NAME" -- "$LOG_FILE" || commit_fail "cannot set the owner of $LOG_FILE"
    chmod 0640 -- "$LOG_FILE" || commit_fail "cannot set the mode of $LOG_FILE"
fi

# Replace or remove the table in one batch (see the ruleset preamble): a
# separate delete followed by an apply would leave the host without its filter
# if the apply failed.
if [ -n "$cidrs" ]; then
    cp -p -- "$SESSION/firewall.nft" "$SESSION/apply.nft" || commit_fail 'cannot stage the nftables batch'
else
    {
        printf 'add table inet proxy_relay\n'
        printf 'delete table inet proxy_relay\n'
    } >"$SESSION/apply.nft" || commit_fail 'cannot stage the nftables batch'
fi
: >"$BK/nft-attempted"
if ! "$nft_bin" -f "$SESSION/apply.nft" >"$SESSION/nft-apply.out" 2>"$SESSION/nft-apply.err"; then
    sed -n '1,20p' "$SESSION/nft-apply.err" >&2 || :
    commit_fail 'nftables rejected the table replacement'
fi
nft_after=$(nft_state "$SESSION/nft-tables.after.flat")
if [ -n "$cidrs" ]; then
    [ "$nft_after" = present ] ||
        commit_fail "the new nftables table was not confirmed (state: $nft_after)"
else
    [ "$nft_after" = absent ] ||
        commit_fail "could not confirm removal of the old nftables table (state: $nft_after)"
fi

item_prepare unit "$UNIT" || commit_fail "cannot record $UNIT"
item_mark unit
publish "$SESSION/proxy-relay.service" 0644 root:root "$UNIT" || commit_fail "cannot install $UNIT"

# daemon-reload is the last step of the commit phase. If it fails, the unit is
# put back first and reloaded again, then the unit's load state is read.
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
# A successful install must leave the unit *loaded*. An empty answer is a
# failed query and "not-found" is a different state; neither is success.
if ! ul_state=$(unit_load_state); then
    commit_fail 'cannot read the installed unit load state from systemd; the load is not proven'
fi
[ "$ul_state" = loaded ] ||
    commit_fail "the installed unit load state is '$ul_state', not 'loaded'"

verify_install || commit_fail 'post-install verification failed'

# ---- account ownership -----------------------------------------------------
# Written before managed.list, as a transaction object like every other target:
# a failure removes it again, and only a committed install leaves the record
# uninstall.sh trusts.
item_prepare accounts "$ACCOUNTS" || commit_fail "cannot record $ACCOUNTS"
item_mark accounts
acct_tmp=$(mktemp "$BACKUP_VAR/.accounts.XXXXXX") ||
    commit_fail 'cannot stage the account record'
{
    printf '%s\n' '# proxy-relay account ownership record (one line per account).'
    printf '%s\n' '# type:name:state:install-id=HEX32[:uid=N]:gid=N'
    printf '%s\n' '# created = this installation made the account; reused = it pre-dated the'
    printf '%s\n' '# installation (or was re-created outside it); deleted = this installation'
    printf '%s\n' '# removed it. uid/gid are the identity the account had when recorded, so a'
    printf '%s\n' '# later account under the same name is not mistaken for this one.'
    printf 'group:%s:%s:install-id=%s:gid=%s\n' \
        "$GROUP_NAME" "$acct_group" "$install_id" "$acct_group_gid"
    printf 'user:%s:%s:install-id=%s:uid=%s:gid=%s\n' \
        "$USER_NAME" "$acct_user" "$install_id" "$acct_user_uid" "$acct_user_gid"
} >"$acct_tmp" || commit_fail 'cannot stage the account record'
publish "$acct_tmp" 0644 root:root "$ACCOUNTS" ||
    commit_fail 'cannot install the account record'
cmp -s -- "$acct_tmp" "$ACCOUNTS" ||
    commit_fail 'the account record on disk differs from what was staged'
rm -f -- "$acct_tmp" || note "cleanup: could not remove the staged account record $acct_tmp"

# ---- managed inventory -----------------------------------------------------
# uninstall.sh deletes only what is listed here. One line per object:
#
#   kind <TAB> mode <TAB> sha256 <TAB> absolute path
#
# The mode and the digest are read back from the installed file, not copied
# from this script's intent, so the record describes what is actually on disk
# (publish and verify_install have already checked both). The list is a
# transaction object: a failure below compensates like every other target, and
# a reinstall rewrites the whole file. Directories are not listed; the
# uninstaller only ever rmdirs the fixed paths and never removes a non-empty
# one.
managed_add() { # KIND MODE PATH
    ma_path=$3
    [ -f "$ma_path" ] && [ ! -L "$ma_path" ] || return 1
    ma_mode=$(stat -c '%a' -- "$ma_path") || return 1
    [ "$ma_mode" = "$2" ] || return 1
    ma_sha=$(sha256sum -- "$ma_path" | awk '{print $1}') || return 1
    [ -n "$ma_sha" ] || return 1
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$ma_sha" "$3" >>"$ml_tmp" || return 1
    return 0
}

item_prepare managed_list "$MANAGED_LIST" || commit_fail "cannot record $MANAGED_LIST"
item_mark managed_list
ml_tmp=$(mktemp "$BACKUP_VAR/.managed.list.XXXXXX") ||
    commit_fail 'cannot stage the managed inventory'
: >"$ml_tmp" || commit_fail 'cannot stage the managed inventory'
managed_add file 755 "$OPT_DIR/xray" || commit_fail 'cannot register /opt/proxy-relay/xray'
managed_add file 644 "$OPT_DIR/config.template.json" ||
    commit_fail 'cannot register /opt/proxy-relay/config.template.json'
managed_add file 644 "$OPT_DIR/VERSION" || commit_fail 'cannot register /opt/proxy-relay/VERSION'
managed_add file 755 "$OPT_DIR/status.sh" ||
    commit_fail 'cannot register /opt/proxy-relay/status.sh'
managed_add file 640 "$ETC_DIR/config.json" ||
    commit_fail 'cannot register /etc/proxy-relay/config.json'
if [ -n "$cidrs" ]; then
    managed_add file 644 "$ETC_DIR/firewall.nft" ||
        commit_fail 'cannot register /etc/proxy-relay/firewall.nft'
fi
managed_add file 644 "$UNIT" || commit_fail "cannot register $UNIT"
if [ "$log_file_created" = yes ]; then
    managed_add log 640 "$LOG_FILE" || commit_fail "cannot register $LOG_FILE"
fi
publish "$ml_tmp" 0644 root:root "$MANAGED_LIST" ||
    commit_fail 'cannot install the managed inventory'
cmp -s -- "$ml_tmp" "$MANAGED_LIST" ||
    commit_fail 'the managed inventory on disk differs from what was staged'
rm -f -- "$ml_tmp" || note "cleanup: could not remove the staged inventory $ml_tmp"
mutation=no
write_result installed 0 || :

# The commit is complete and verified. From here on the exit status must be 0
# for this shell (barring an uncatchable signal such as SIGKILL): a write error
# on stdout (a full device, a closed pipe) under `set -e` would
# otherwise abort with a non-zero code, possibly 1, which the documented exit
# codes reserve for "refused before commit". SIGPIPE is ignored for the whole
# run (see the top of this file), so a dead pipe surfaces as a failed write
# instead of killing the process. Disable the EXIT trap and errexit, swallow
# every remaining output/cleanup error, and end with an explicit 0.
trap - EXIT HUP INT TERM
set +e

# ---- success --------------------------------------------------------------
# A fresh query by this run, not the pre-install list: the comparison has to
# describe the live ruleset that the install left behind.
success_nft_state=$(nft_state "$SESSION/nft-tables.success.flat")
if [ "$success_nft_state" = unknown ]; then
    note 'note: cannot re-read the nftables table state after the install; the neighbour comparison is skipped'
elif snapshot_neighbours "$SESSION/nft-tables.success.flat" "$SESSION/neigh.after"; then
    if ! cmp -s -- "$BK/neigh.before" "$SESSION/neigh.after"; then
        note 'note: neighbouring nft tables differ from the pre-install snapshot (this installer only writes table inet proxy_relay)'
    fi
else
    note 'note: cannot compare the neighbouring nft tables after the install'
fi

if command -v systemd-analyze >/dev/null 2>&1; then
    if ! systemd-analyze verify "$UNIT" >/dev/null 2>&1; then
        note 'warning: systemd-analyze verify reported problems with the unit'
    fi
fi

printf '%s\n' "installed proxy-relay $(cat "$PKG_ROOT/VERSION")"
printf '%s\n' "  backup:  $BK"
printf '%s\n' "  inventory: $MANAGED_LIST (uninstall.sh removes only what is registered here)"
printf '%s\n' "  accounts: $ACCOUNTS (group $acct_group, user $acct_user; only an account recorded as 'created' with a matching uid:gid and install-id is removed on uninstall)"
printf '%s\n' "  binary:  $OPT_DIR/xray"
printf '%s\n' "  config:  $ETC_DIR/config.json (0640 root:$GROUP_NAME), port $port, TCP only"
printf '%s\n' "  unit:    $UNIT (User=$USER_NAME, not started)"
if [ -n "$cidrs" ]; then
    printf '%s\n' "  filter:  $ETC_DIR/firewall.nft applied now and at service start via nftables"
else
    printf '%s\n' "  filter:  none installed; the listening port is reachable from anywhere"
fi
printf '%s\n' "  nftables table inet proxy_relay: $nft_after"
printf '%s\n' '  checked: binary, template, version, status.sh, config, unit, firewall file, log directory, nft table, managed inventory'
printf '%s\n' '  not proven: that other units/tables did not change (only neighbouring tables'
printf '%s\n' '  were compared), or that the service user can bind the port and write the log.'
printf '%s\n' ''
printf '%s\n' 'next steps (not done by this installer):'
printf '%s\n' "  systemctl enable --now proxy-relay"
printf '%s\n' "  $OPT_DIR/status.sh"
printf '%s\n' "  use a client outbound: shadowsocks, 2022-blake3-aes-256-gcm, tcp, $port, the same key"

# Cleanup is explicit now that the EXIT trap is gone. The install already
# succeeded; a failed removal is reported but does not change exit 0.
rm -rf -- "$SESSION" 2>/dev/null ||
    note "cleanup: could not remove the scratch directory $SESSION"
exit 0
