#!/bin/sh
# Offline checks for the relay package. Run from anywhere:
#
#   sh tests/run_relay_tests.sh
#
# 1. every shipped shell script parses under /bin/sh (POSIX syntax) and every
#    shipped awk program parses under the host awk;
# 2. the plaintext --password option is still a usage error (exit 2);
# 3. the two nft parsers classify well-formed documents and refuse the ones
#    they cannot: an unknown object, a fused object, a duplicated member name,
#    a table without fields. A refusal must never be reported as "absent";
# 4. the renderer produces the same policy for a fixed test key, Xray accepts
#    it and rejects a key that is not 32 bytes;
# 5. when nft is available, the generated source filter parses;
# 6. fault injection (root + mount namespaces): the real installer is run
#    against disposable fake binaries with tmpfs over /etc, /opt, /var/log and
#    /var/lib. Fakes are PATH-only and the host's nft/ss/systemctl, /etc, /opt,
#    /var are never touched. Among the cases: the rollback must run its own
#    nft query (a stale list is never reused), an existing backup root's mode
#    is restored, `systemctl is-active` is three-state, the unit must end
#    `loaded` on install / at its original state after a rollback, and the
#    managed `/opt/proxy-relay/status.sh` copy (0755) is published, verified,
#    overwritten and restored/removed exactly like `/opt/proxy-relay/VERSION`.
#
# The test key is a placeholder: 32 zero bytes, base64. No real key is used.
#
# The package tree is copied into a scratch fixture first, so a source checkout
# without vendor/ can still run this: the bundled Xray is taken from
# vendor/relay/<arch>/xray when present, otherwise from the repository's
# vendor/linux/<arch>/xray, and the fixture manifest is regenerated.
set -eu

pkg=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd)
cd "$pkg"

for s in install.sh uninstall.sh status.sh lib/render.sh tests/run_relay_tests.sh; do
    sh -n "$s"
    printf 'syntax ok: %s\n' "$s"
done
for a in lib/jsonflat.awk lib/ipglobals.awk lib/nftables.awk lib/nftneighbours.awk; do
    msg=$(awk -f "$a" </dev/null 2>&1 || :)
    case $msg in
        *syntax*|*"can't open"*|*"cannot open"*)
            printf 'awk syntax FAIL: %s: %s\n' "$a" "$msg" >&2
            exit 1
            ;;
    esac
done
printf '%s\n' 'syntax ok: lib/*.awk'

# The plaintext --password option is gone: it must be a usage error (exit 2),
# never silently accepted or treated as a file.
set +e
sh install.sh --port 18443 --password AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= \
    >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] || {
    printf '%s\n' "--password was not rejected with usage status 2 (got $rc)" >&2
    exit 1
}
printf '%s\n' '--password rejected as usage error'

# ---- structured nft parsers: unknown shapes must not read as "absent" ------
# These need no root and no namespace. Every document below is valid JSON, so
# jsonflat accepts it; the two nft parsers must then classify it or refuse it.
# A parser that skipped an object it did not understand would print "absent"
# (or a neighbour list missing a table), and the installer would treat a
# malformed ruleset as a clean one.
nft_state_of() { # JSON
    printf '%s\n' "$1" | awk -f "$pkg/lib/jsonflat.awk" 2>/dev/null |
        awk -f "$pkg/lib/nftables.awk" -v want_family=inet -v want_name=proxy_relay 2>/dev/null
}
neighbours_of() { # JSON
    printf '%s\n' "$1" | awk -f "$pkg/lib/jsonflat.awk" 2>/dev/null |
        awk -f "$pkg/lib/nftneighbours.awk" -v skip_family=inet -v skip_name=proxy_relay 2>/dev/null
}
parser_ok=0
parser_fail=0
parser_say() { printf 'ok: %s\n' "$1"; parser_ok=$((parser_ok + 1)); }
parser_no() { printf 'FAIL: %s: %s\n' "$1" "${2:-}" >&2; parser_fail=$((parser_fail + 1)); }
parser_reject() { # LABEL FUNCTION JSON
    if "$2" "$3" >/dev/null 2>&1; then
        parser_no "$1" 'accepted a document it must refuse'
    else
        parser_say "$1"
    fi
}
jsonflat_reject() { # LABEL JSON
    if printf '%s\n' "$2" | awk -f "$pkg/lib/jsonflat.awk" >/dev/null 2>&1; then
        parser_no "$1" 'jsonflat accepted a document it must refuse'
    else
        parser_say "$1"
    fi
}

doc_meta='{"nftables": [{"metainfo": {"version": "1.0.9", "json_schema_version": 1}}'
doc_own=', {"table": {"family": "inet", "name": "proxy_relay", "handle": 1}}]}'
doc_other=', {"table": {"family": "ip", "name": "filter", "handle": 2}}]}'
doc_unknown=', {"chain": {"family": "inet", "name": "input", "handle": 3}}]}'
doc_fused='{"nftables": [{"metainfo": {"version": "1.0.9"}, "table": {"family": "inet", "name": "x"}}]}'
doc_dup='{"nftables": [{"metainfo": {"version": "1.0.9", "version": "1.0.9"}}]}'
doc_noname='{"nftables": [{"table": {"family": "inet", "handle": 1}}]}'
doc_emptyelem='{"nftables": [{}]}'
# A \u escape is legal JSON. jsonflat refuses it rather than replacing it, so
# an escaped spelling of a name can never be judged "absent" against a
# different (or the same) table. An escaped duplicate key must not slip past
# duplicate detection either.
doc_uesc='{"nftables": [{"table": {"family": "inet", "name": "proxy_rela\u0079", "handle": 1}}]}'
doc_uesc_dup='{"nftables": [{"metainfo": {"version": "1.0.9", "versio\u006e": "1.0.9"}}]}'

if [ "$(nft_state_of "$doc_meta$doc_own")" = present ]; then
    parser_say 'nftables.awk: a table record is present'
else
    parser_no 'nftables.awk: a table record is present' "got $(nft_state_of "$doc_meta$doc_own")"
fi
if [ "$(nft_state_of "$doc_meta$doc_other")" = absent ]; then
    parser_say 'nftables.awk: a different table is absent'
else
    parser_no 'nftables.awk: a different table is absent' "got $(nft_state_of "$doc_meta$doc_other")"
fi
parser_reject 'nftables.awk: an unknown object (chain) is refused, not "absent"' \
    nft_state_of "$doc_meta$doc_unknown"
parser_reject 'nftables.awk: an object fusing metainfo and table is refused' \
    nft_state_of "$doc_fused"
parser_reject 'nftables.awk: a duplicated member name is refused' \
    nft_state_of "$doc_dup"
parser_reject 'nftables.awk: a table without a name is refused' \
    nft_state_of "$doc_noname"
parser_reject 'nftables.awk: an empty element object is refused' \
    nft_state_of "$doc_emptyelem"
jsonflat_reject 'jsonflat.awk: a \u escape in a table name is refused' "$doc_uesc"
jsonflat_reject 'jsonflat.awk: a \u escape cannot forge a duplicate member' "$doc_uesc_dup"
parser_reject 'nftables.awk: an escaped table name is never reported as absent' \
    nft_state_of "$doc_uesc"

if [ "$(neighbours_of "$doc_meta$doc_other")" = "ip	filter" ]; then
    parser_say 'nftneighbours.awk: a foreign table is listed once'
else
    parser_no 'nftneighbours.awk: a foreign table is listed once' \
        "got $(neighbours_of "$doc_meta$doc_other" | tr '\t' ':')"
fi
parser_reject 'nftneighbours.awk: an unknown object (chain) is refused' \
    neighbours_of "$doc_meta$doc_unknown"
parser_reject 'nftneighbours.awk: a duplicated member name is refused' \
    neighbours_of "$doc_dup"

if [ "$parser_fail" -ne 0 ]; then
    printf '%s\n' 'relay package: structured-parser checks failed' >&2
    exit 1
fi
printf 'structured parsers: %d checks ok\n' "$parser_ok"

case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) printf 'skip: unsupported architecture %s\n' "$(uname -m)"; exit 0 ;;
esac

if [ -x "$pkg/vendor/relay/$arch/xray" ]; then
    vendor_xray=$pkg/vendor/relay/$arch/xray
elif [ -x "$pkg/../../vendor/linux/$arch/xray" ]; then
    vendor_xray=$pkg/../../vendor/linux/$arch/xray
else
    printf 'missing Xray binary: neither vendor/relay/%s/xray nor ../../vendor/linux/%s/xray\n' \
        "$arch" "$arch" >&2
    exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/proxy-relay-test.XXXXXX")
trap '[ -n "${RELAY_TEST_KEEP:-}" ] || rm -rf "$tmp"' EXIT HUP INT TERM
umask 077

# ---- scratch package fixture ---------------------------------------------
# Regenerate the three-field manifest from what is actually in the tree.
write_manifest() { # PKG
    (
        cd "$1" || exit 1
        find . -type f ! -name MANIFEST.sha256 -print | sed 's|^\./||' | LC_ALL=C sort > "$tmp/.files"
        : > "$tmp/.manifest"
        while IFS= read -r rel; do
            sha=$(sha256sum -- "$rel" | cut -d' ' -f1) || exit 1
            mode=$(stat -c '%a' -- "$rel") || exit 1
            printf '%s %s %s\n' "$sha" "$mode" "$rel" >> "$tmp/.manifest"
        done < "$tmp/.files"
        cp "$tmp/.manifest" MANIFEST.sha256
    )
}
make_pkg() { # DEST [XRAY_FILE]
    mkdir -p "$1"
    ( cd "$pkg" && find . -mindepth 1 -maxdepth 1 -exec cp -a {} "$1/" \; )
    mkdir -p "$1/vendor/relay/$arch"
    if [ "${2:-}" = broken ]; then
        printf '%s\n' '#!/bin/sh' 'printf "%s\n" "fake xray: failing on purpose" >&2' 'exit 1' \
            > "$1/vendor/relay/$arch/xray"
        chmod 0755 "$1/vendor/relay/$arch/xray"
    else
        cp -p "$vendor_xray" "$1/vendor/relay/$arch/xray"
    fi
    write_manifest "$1"
}

fixture=$tmp/pkg
make_pkg "$fixture"

test_psk='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
printf '%s\n' "$test_psk" > "$tmp/psk"
. "$fixture/lib/render.sh"

ips='"0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16","::1/128","fc00::/7","fe80::/10"'
relay_render_config "$fixture/config/config.template.json" 18443 "$tmp/psk" "$ips" \
    "$tmp/error.log" > "$tmp/config.json"

grep -q '"password": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="' "$tmp/config.json" ||
    { printf '%s\n' 'renderer did not substitute the key' >&2; exit 1; }
grep -q '"port": 18443' "$tmp/config.json" ||
    { printf '%s\n' 'renderer did not substitute the port' >&2; exit 1; }
if grep -q '@PORT@\|@PSK@\|@BLOCK_IPS@\|@ERROR_LOG@' "$tmp/config.json"; then
    printf '%s\n' 'renderer left a placeholder' >&2
    exit 1
fi

"$fixture/vendor/relay/$arch/xray" run -test -c "$tmp/config.json" >"$tmp/test.log" 2>&1 ||
    { cat "$tmp/test.log" >&2; exit 1; }
printf '%s\n' 'xray -test: rendered config OK'

# The checked-in example names the production log path; point it at the scratch
# directory so `-test` can open a log file without touching /var/log.
sed "s|/var/log/proxy-relay/error.log|$tmp/error.log|" \
    "$fixture/examples/config.example.json" > "$tmp/example.json"
"$fixture/vendor/relay/$arch/xray" run -test -c "$tmp/example.json" >"$tmp/example.log" 2>&1 ||
    { cat "$tmp/example.log" >&2; exit 1; }
printf '%s\n' 'xray -test: example config OK'

printf '%s\n' 'c2hvcnQ=' > "$tmp/short.psk"
relay_render_config "$fixture/config/config.template.json" 18443 "$tmp/short.psk" "$ips" \
    "$tmp/error.log" > "$tmp/bad.json"
if "$fixture/vendor/relay/$arch/xray" run -test -c "$tmp/bad.json" >"$tmp/bad.log" 2>&1; then
    printf '%s\n' 'xray accepted a 5-byte key; key validation is not effective' >&2
    exit 1
fi
printf '%s\n' 'xray -test: short key rejected as expected'

if command -v nft >/dev/null 2>&1; then
    {
        printf 'add table inet proxy_relay\n'
        printf 'delete table inet proxy_relay\n'
        printf 'table inet proxy_relay {\n'
        printf '  chain input {\n'
        printf '    type filter hook input priority -10; policy accept;\n'
        printf '    ip saddr 203.0.113.0/24 tcp dport 18443 accept\n'
        printf '    tcp dport 18443 drop\n'
        printf '  }\n'
        printf '}\n'
    } > "$tmp/fw.nft"
    nft -c -f "$tmp/fw.nft"
    printf '%s\n' 'nft -c: generated ruleset OK'
fi

# ---- --allow-cidr parameter layer -----------------------------------------
# The real installer is run only as far as argument validation: with
# `--port 0`, a *valid* CIDR passes the CIDR check and is refused by the next
# check (exit 1); an *invalid* one is refused with "invalid --allow-cidr
# value". Octet range, family prefix length and leading zeros are what these
# cases exercise; `nft -c` remains the server-side backstop.
cidr_ok=0
cidr_fail=0
cidr_say() { printf 'ok: %s\n' "$1"; cidr_ok=$((cidr_ok + 1)); }
cidr_no() { printf 'FAIL: %s: %s\n' "$1" "${2:-}" >&2; cidr_fail=$((cidr_fail + 1)); }
cidr_expect() { # VALUE KIND(valid|invalid)
    rc=0
    sh "$fixture/install.sh" --port 0 --password-file "$tmp/psk" \
        --allow-cidr "$1" >/dev/null 2>"$tmp/cidr.err" || rc=$?
    if [ "$2" = valid ]; then
        if [ "$(id -u)" -eq 0 ]; then
            next_marker='port must be >= 1024'
        else
            next_marker='run as root'
        fi
        if [ "$rc" -eq 1 ] &&
            ! grep -q 'invalid --allow-cidr value' "$tmp/cidr.err" &&
            grep -q -- "$next_marker" "$tmp/cidr.err"; then
            cidr_say "--allow-cidr $1 passes the parameter layer"
        else
            cidr_no "--allow-cidr $1 should pass the parameter layer" \
                "rc=$rc $(head -n 2 "$tmp/cidr.err" | tr '\n' '|')"
        fi
    else
        if [ "$rc" -eq 1 ] &&
            grep -q 'invalid --allow-cidr value' "$tmp/cidr.err" &&
            grep -q 'not committed' "$tmp/cidr.err"; then
            cidr_say "--allow-cidr $1 is refused by the CIDR check"
        else
            cidr_no "--allow-cidr $1 should be refused" \
                "rc=$rc $(head -n 2 "$tmp/cidr.err" | tr '\n' '|')"
        fi
    fi
}
cidr_expect 999.0.0.0/8 invalid
cidr_expect 10.0.0.0/33 invalid
cidr_expect 10.0.0.01/8 invalid
cidr_expect ::1/129 invalid
cidr_expect 2001::db8::1 invalid
cidr_expect :::1 invalid
cidr_expect 1:2:3:4:5:6:7:8:9 invalid
cidr_expect 10.0.0.0/8 valid
cidr_expect 2001:db8::/32 valid
cidr_expect ::1/128 valid
[ "$cidr_fail" -eq 0 ] || {
    printf '%s\n' 'relay package: --allow-cidr parameter checks failed' >&2
    exit 1
}
printf 'allow-cidr parameter layer: %d checks ok\n' "$cidr_ok"

# ---- --password-file - : read stdin to EOF, final newline optional --------
# A restricted PATH without `nft` lets a *valid* key run through the whole
# 44-character / 32-byte validation and stop at the tool loop ("missing
# required tool: nft"), which proves the key itself was accepted without
# touching the host. An empty stdin must be refused before that loop.
pw_bin=$tmp/nonft-bin
mkdir -p "$pw_bin"
for c in systemctl useradd groupadd getent sha256sum awk sed base64 install \
         ss stat cmp mktemp date find sort diff tr uname id chmod chown cp mv \
         rm mkdir rmdir dirname ip grep wc cat; do
    p=$(command -v "$c" 2>/dev/null) || continue
    ln -s "$p" "$pw_bin/$c" 2>/dev/null || :
done
pw_ok=0
pw_fail=0
pw_say() { printf 'ok: %s\n' "$1"; pw_ok=$((pw_ok + 1)); }
pw_no() { printf 'FAIL: %s: %s\n' "$1" "${2:-}" >&2; pw_fail=$((pw_fail + 1)); }
pw_stdin_case() { # LABEL INPUT_FILE MODE(accept|empty)
    if PATH=$pw_bin /bin/sh "$fixture/install.sh" --port 18443 \
        --password-file - <"$2" >"$tmp/pw.out" 2>"$tmp/pw.err"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$3" = accept ]; then
        if [ "$rc" -eq 1 ] &&
            grep -q 'missing required tool: nft' "$tmp/pw.err" &&
            ! grep -q 'pre-shared key' "$tmp/pw.err"; then
            pw_say "$1"
        else
            pw_no "$1" "rc=$rc $(head -n 2 "$tmp/pw.err" | tr '\n' '|')"
        fi
    else
        if [ "$rc" -eq 1 ] && grep -q 'pre-shared key is empty' "$tmp/pw.err"; then
            pw_say "$1"
        else
            pw_no "$1" "rc=$rc $(head -n 2 "$tmp/pw.err" | tr '\n' '|')"
        fi
    fi
}
printf '%s\n' "$test_psk" > "$tmp/pw-newline"
printf '%s' "$test_psk" > "$tmp/pw-nonl"
: > "$tmp/pw-empty"
pw_stdin_case 'stdin key with a trailing newline is accepted' "$tmp/pw-newline" accept
pw_stdin_case 'stdin key without a trailing newline is accepted' "$tmp/pw-nonl" accept
pw_stdin_case 'empty stdin is refused' "$tmp/pw-empty" empty
[ "$pw_fail" -eq 0 ] || {
    printf '%s\n' 'relay package: --password-file - checks failed' >&2
    exit 1
}
printf 'password-stdin layer: %d checks ok\n' "$pw_ok"

# ---- fault injection -------------------------------------------------------
# Each case runs the real installer in its own mount namespace with tmpfs over
# /etc (a copy of the host's), /opt, /var/log and /var/lib. Only PATH-prefixed
# fakes and the case's scratch package copy are used. A host without root or
# mount namespaces skips this section instead of changing anything.
if [ "$(id -u)" -eq 0 ] && command -v unshare >/dev/null 2>&1 &&
    unshare -m true 2>/dev/null; then
    fault_base=$tmp/fault
    mkdir -p "$fault_base/bin" "$fault_base/bin-nonft" "$fault_base/etc-copy"
    cp -a /etc/. "$fault_base/etc-copy/"

    # Fault knobs for the result/scratch-cleanup cases. They are pass-through
    # wrappers by default and only change behaviour when the matching env var
    # is set for one case. Real tool paths are resolved here, before the
    # installer's PATH is replaced.
    wrap=$fault_base/wrap
    mkdir -p "$wrap"
    real_mktemp=$(command -v mktemp)
    real_rm=$(command -v rm)
    real_shred=$(command -v shred 2>/dev/null || :)
    cat > "$wrap/mktemp" <<EOF
#!/bin/sh
out=\$("$real_mktemp" "\$@") || exit \$?
if [ "\${FAKE_BK_RESULT_DIR:-0}" = 1 ]; then
    case \$out in */backups/*) mkdir -- "\$out/result" 2>/dev/null || : ;; esac
fi
if [ "\${FAKE_SESSION_RESULT_DIR:-0}" = 1 ]; then
    case \$out in */proxy-relay.*) mkdir -- "\$out/result" 2>/dev/null || : ;; esac
fi
printf '%s\n' "\$out"
EOF
    cat > "$wrap/rm" <<EOF
#!/bin/sh
if [ "\${FAKE_RM_FAIL_SENSITIVE:-0}" = 1 ]; then
    for a in "\$@"; do
        case \$a in
            */proxy-relay.*/psk|*/proxy-relay.*/config.json|*/proxy-relay.*/config.test.json|*/proxy-relay.*/config.redacted|*/proxy-relay.*/config.test.redacted)
                printf '%s\n' "rm: cannot remove \$a: injected test failure" >&2
                exit 1
                ;;
        esac
    done
fi
exec "$real_rm" "\$@"
EOF
    cat > "$wrap/shred" <<EOF
#!/bin/sh
if [ "\${FAKE_SHRED_FAIL:-0}" = 1 ]; then
    exit 1
fi
${real_shred:+exec "$real_shred" "\$@"}
exit 1
EOF
    chmod 0755 "$wrap"/*

    PORT=28443
    export PORT
    export FAULT_ETC_COPY="$fault_base/etc-copy"
    export FAULT_PSK="$tmp/psk"

    cat > "$fault_base/bin/ss" <<'FAKE_SS'
#!/bin/sh
if [ "${FAKE_SS_RC:-0}" -ne 0 ]; then
    printf '%s\n' 'ss: cannot open netlink socket: Permission denied' >&2
    exit "$FAKE_SS_RC"
fi
printf '%s\n' 'State Recv-Q Send-Q Local Address:Port Peer Address:Port'
FAKE_SS

    cat > "$fault_base/bin/systemctl" <<'FAKE_SYSTEMCTL'
#!/bin/sh
case ${1:-} in
    is-active) exit "${FAKE_IS_ACTIVE_RC:-3}" ;;
    stop)
        if [ "${FAKE_STOP_RC:-0}" -ne 0 ]; then
            printf '%s\n' 'Job for proxy-relay.service failed because the control process exited with error code.' >&2
            exit "$FAKE_STOP_RC"
        fi
        exit 0
        ;;
    disable) exit "${FAKE_DISABLE_RC:-0}" ;;
    daemon-reload)
        if [ -n "${FAKE_SYSTEMCTL_COUNT:-}" ]; then
            n=0
            [ -f "$FAKE_SYSTEMCTL_COUNT" ] && n=$(cat "$FAKE_SYSTEMCTL_COUNT")
            n=$((n + 1))
            printf '%s\n' "$n" > "$FAKE_SYSTEMCTL_COUNT"
            if [ -n "${FAKE_DAEMON_FAIL_N:-}" ] && [ "$n" -eq "$FAKE_DAEMON_FAIL_N" ]; then
                printf '%s\n' 'Job for proxy-relay.service failed' >&2
                exit 1
            fi
        fi
        exit 0
        ;;
    show)
        # Two kinds of caller. install.sh reads LoadState (--value), modelled
        # by FAKE_LOADSTATE / FAKE_LOADSTATE_FAIL. uninstall.sh's stop gate
        # reads ActiveState and SubState as a pair, modelled by
        # FAKE_ACTIVE_STATE / FAKE_SUB_STATE (default: a stopped unit) and
        # FAKE_STATE_FAIL (a bus that cannot be reached, non-zero exit).
        want_load=no
        want_active=no
        want_sub=no
        want_value=no
        for a in "$@"; do
            case $a in
                LoadState) want_load=yes ;;
                ActiveState) want_active=yes ;;
                SubState) want_sub=yes ;;
                --value) want_value=yes ;;
            esac
        done
        if [ "$want_active" = yes ] || [ "$want_sub" = yes ]; then
            if [ "${FAKE_STATE_FAIL:-0}" = 1 ]; then
                printf '%s\n' 'Failed to connect to bus: No such file or directory' >&2
                exit 1
            fi
            act=${FAKE_ACTIVE_STATE:-inactive}
            sub=${FAKE_SUB_STATE:-dead}
            if [ "$want_active" = yes ]; then
                if [ "$want_value" = yes ]; then
                    printf '%s\n' "$act"
                else
                    printf 'ActiveState=%s\n' "$act"
                fi
            fi
            if [ "$want_sub" = yes ]; then
                if [ "$want_value" = yes ]; then
                    printf '%s\n' "$sub"
                else
                    printf 'SubState=%s\n' "$sub"
                fi
            fi
            exit 0
        fi
        if [ "${FAKE_LOADSTATE_FAIL:-0}" = 1 ]; then
            printf '%s\n' 'Failed to connect to bus: No such file or directory' >&2
            exit 1
        fi
        if [ "${FAKE_LOADSTATE+set}" = set ]; then
            printf '%s\n' "$FAKE_LOADSTATE"
        elif [ -f /etc/systemd/system/proxy-relay.service ]; then
            printf '%s\n' 'loaded'
        else
            printf '%s\n' 'not-found'
        fi
        exit 0
        ;;
    *) exit 0 ;;
esac
FAKE_SYSTEMCTL

    cat > "$fault_base/bin/useradd" <<'FAKE_USERADD'
#!/bin/sh
printf '%s\n' 'proxy-relay:x:990:990::/nonexistent:/usr/sbin/nologin' >> /etc/passwd
FAKE_USERADD

    cat > "$fault_base/bin/groupadd" <<'FAKE_GROUPADD'
#!/bin/sh
printf '%s\n' 'proxy-relay:x:990:' >> /etc/group
FAKE_GROUPADD

    cat > "$fault_base/bin/sshd" <<'FAKE_SSHD'
#!/bin/sh
printf '%s\n' 'port 2222'
FAKE_SSHD

    # Structured `ip -j` fake: FAKE_IP4 / FAKE_IP6 select the answer per family
    # (ok, empty, fail, interrupted, badjson, artifact). The filtered and the
    # full query return the same document, which is what a consistent host
    # looks like to the installer's cross-check.
    cat > "$fault_base/bin/ip" <<'FAKE_IP'
#!/bin/sh
fam=4
for a in "$@"; do
    case $a in
        -4) fam=4 ;;
        -6) fam=6 ;;
    esac
done
if [ "$fam" = 4 ]; then
    eval "mode=\${FAKE_IP4:-ok}"
    ok='[{"ifindex":2,"ifname":"eth0","addr_info":[{"family":"inet","local":"203.0.113.10","prefixlen":24,"scope":"global"}]}]'
    artifact='[{"ifindex":2,"ifname":"eth0","addr_info":[{"family":"inet","local":"203.0.113.10","prefixlen":24,"scope":"global"},{}]}]'
else
    eval "mode=\${FAKE_IP6:-ok}"
    ok='[{"ifindex":2,"ifname":"eth0","addr_info":[{"family":"inet6","local":"2001:db8::10","prefixlen":64,"scope":"global"}]}]'
    artifact='[{"ifindex":2,"ifname":"eth0","addr_info":[{"family":"inet6","local":"2001:db8::10","prefixlen":64,"scope":"global"},{}]}]'
fi
case $mode in
    fail)
        printf '%s\n' 'ip: cannot send dump request: Connection refused' >&2
        exit 1
        ;;
    interrupted)
        printf '%s\n' 'Dump was interrupted and may be inconsistent.' >&2
        printf '%s\n' "$ok"
        exit 0
        ;;
    badjson)
        printf '[{"ifname": "eth0", "addr_info": [\n'
        exit 0
        ;;
    empty)
        printf '[]\n'
        exit 0
        ;;
    artifact)
        printf '%s\n' "$artifact"
        exit 0
        ;;
    *)
        printf '%s\n' "$ok"
        exit 0
        ;;
esac
FAKE_IP

    # Structured `nft` fake. Tables live as files in $FAKE_NFT_DIR:
    #   <family>.<name>  -> the replayable table text
    # `nft -j list tables` walks that directory; `-f` applies a batch
    # (add + delete + optional table definition) in one go.
    cat > "$fault_base/bin/nft" <<'FAKE_NFT'
#!/bin/sh
dir=${FAKE_NFT_DIR:?}
bump() { # COUNTER-NAME
    c=0
    [ -f "$dir/.count.$1" ] && c=$(cat "$dir/.count.$1")
    c=$((c + 1))
    printf '%s' "$c" > "$dir/.count.$1"
    printf '%s' "$c"
}
list_tables_json() {
    n=$(bump list)
    if [ -n "${FAKE_NFT_FAIL_FROM:-}" ] && [ "$n" -ge "$FAKE_NFT_FAIL_FROM" ]; then
        printf '%s\n' 'Error: Could not process rule: Operation not permitted' >&2
        exit 1
    fi
    if [ "${FAKE_NFT_MALFORMED:-0}" = 1 ]; then
        printf '{"nftables": [\n'
        exit 0
    fi
    printf '{"nftables": [{"metainfo": {"version": "1.0.9", "release_name": "test", "json_schema_version": 1}}'
    if [ "${FAKE_NFT_UNKNOWN_OBJECT:-0}" = 1 ]; then
        printf ', {"chain": {"family": "inet", "name": "input", "handle": 2}}'
    fi
    for f in "$dir"/*; do
        [ -f "$f" ] || continue
        case ${f##*/} in .*) continue ;; esac
        base=${f##*/}
        fam=${base%%.*}
        name=${base#*.}
        printf ', {"table": {"family": "%s", "name": "%s", "handle": 1}}' "$fam" "$name"
    done
    printf ']}\n'
    exit 0
}
case ${1:-} in
    -c)
        exit "${FAKE_NFT_CHECK_RC:-0}"
        ;;
    -j)
        shift
        case ${1:-} in
            list)
                if [ "${2:-}" = tables ]; then list_tables_json; fi
                fam=${3:-}
                name=${4:-}
                if [ ! -f "$dir/$fam.$name" ]; then
                    printf '%s\n' 'Error: No such file or directory' >&2
                    exit 1
                fi
                sum=$(sha256sum "$dir/$fam.$name" | cut -d' ' -f1)
                printf '{"nftables": [{"metainfo": {"version": "1.0.9"}}, {"table": {"family": "%s", "name": "%s", "handle": 1}}, {"chain": {"family": "%s", "name": "input", "handle": 2, "comment": "%s"}}]}\n' \
                    "$fam" "$name" "$fam" "$sum"
                exit 0
                ;;
        esac
        ;;
    list)
        if [ "${2:-}" = tables ]; then
            for f in "$dir"/*; do
                [ -f "$f" ] || continue
                case ${f##*/} in .*) continue ;; esac
                base=${f##*/}
                printf 'table %s %s\n' "${base%%.*}" "${base#*.}"
            done
            exit 0
        fi
        fam=${3:-}
        name=${4:-}
        if [ ! -f "$dir/$fam.$name" ]; then
            printf '%s\n' 'Error: No such file or directory' >&2
            exit 1
        fi
        if [ -n "${FAKE_NFT_EXPORT_RC:-}" ]; then
            printf '%s\n' 'Error: export refused by the test' >&2
            exit "$FAKE_NFT_EXPORT_RC"
        fi
        cat "$dir/$fam.$name"
        exit 0
        ;;
    -f)
        file=${2:-}
        [ -f "$file" ] || { printf '%s\n' "Error: cannot open $file" >&2; exit 1; }
        n=$(bump apply)
        if [ -n "${FAKE_NFT_FAIL_APPLY_N:-}" ] && [ "$n" -eq "$FAKE_NFT_FAIL_APPLY_N" ]; then
            printf '%s\n' 'Error: Could not process rule: Operation not permitted' >&2
            exit 1
        fi
        if grep -q '^table inet proxy_relay {' "$file"; then
            awk '/^table inet proxy_relay \{/ { f = 1 } f' "$file" > "$dir/inet.proxy_relay.new" || exit 1
            if [ -n "${FAKE_NFT_TAMPER_APPLY_N:-}" ] && [ "$n" -eq "$FAKE_NFT_TAMPER_APPLY_N" ]; then
                printf '%s\n' '  # tampered by the test' >> "$dir/inet.proxy_relay.new"
            fi
            mv -f "$dir/inet.proxy_relay.new" "$dir/inet.proxy_relay"
        else
            rm -f "$dir/inet.proxy_relay"
        fi
        exit 0
        ;;
    delete)
        # Used by uninstall.sh: `nft delete table inet proxy_relay`.
        rm -f "$dir/${3:-}.${4:-}"
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
FAKE_NFT

    chmod 0755 "$fault_base/bin"/*
    for f in ss systemctl useradd groupadd sshd ip; do
        ln -s "$fault_base/bin/$f" "$fault_base/bin-nonft/$f"
    done

    cat > "$fault_base/run.sh" <<'FAKE_RUNNER'
#!/bin/sh
set -eu
mount -t tmpfs tmpfs /etc
cp -a "$FAULT_ETC_COPY/." /etc/
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /var/log
mount -t tmpfs tmpfs /var/lib
mkdir -p "$CASE_DIR/nft" "$CASE_DIR/result"
# Pre-existing accounts: the installer must record them as reused, and a later
# uninstall must leave them alone even with --purge-logs.
if [ "${ACCT_PREEXIST:-0}" = 1 ]; then
    printf '%s\n' 'proxy-relay:x:991:991::/nonexistent:/usr/sbin/nologin' >> /etc/passwd
    printf '%s\n' 'proxy-relay:x:991:' >> /etc/group
fi
if [ "${SEED_RELAY_TABLE:-0}" = 1 ]; then
    printf 'table inet proxy_relay {\n\tchain input {\n\t\ttcp dport 28443 drop\n\t}\n}\n' \
        > "$CASE_DIR/nft/inet.proxy_relay"
fi
if [ "${SEED_NEIGHBOUR:-0}" = 1 ]; then
    printf 'table ip filter {\n\tchain input {\n\t\ttype filter hook input priority 0; policy accept;\n\t}\n}\n' \
        > "$CASE_DIR/nft/ip.filter"
fi
if [ "${PREPARE_DIRS:-0}" = 1 ]; then
    mkdir -p /opt/proxy-relay /etc/proxy-relay /var/log/proxy-relay
    chmod 0711 /opt/proxy-relay
    chmod 0700 /etc/proxy-relay
    chmod 0701 /var/log/proxy-relay
fi
if [ "${PREPARE_OLD_VERSION:-0}" = 1 ]; then
    mkdir -p /opt/proxy-relay
    printf '0.9.9\n' > /opt/proxy-relay/VERSION
    chmod 0644 /opt/proxy-relay/VERSION
    chown 0:0 /opt/proxy-relay/VERSION
fi
# A hand-edited / older status.sh: the installer publishes over it (mv -f),
# and a failed commit must put these exact bytes and 0700 back.
if [ "${PREPARE_OLD_STATUS:-0}" = 1 ]; then
    mkdir -p /opt/proxy-relay
    printf '%s\n' '#!/bin/sh' '# hand-edited copy from an older install' \
        'printf "%s\n" "status: stale copy"' > /opt/proxy-relay/status.sh
    chmod 0700 /opt/proxy-relay/status.sh
    chown 0:0 /opt/proxy-relay/status.sh
fi
if [ "${OPT_STATUS_KIND:-}" = dir ]; then
    mkdir -p /opt/proxy-relay/status.sh
    chmod 0755 /opt/proxy-relay
    chmod 0755 /opt/proxy-relay/status.sh
fi
if [ "${ETC_CONFIG_KIND:-}" = dir ]; then
    mkdir -p /etc/proxy-relay/config.json
    chmod 0755 /etc/proxy-relay/config.json
elif [ "${ETC_CONFIG_KIND:-}" = symlink ]; then
    mkdir -p /etc/proxy-relay
    printf 'config-target\n' > /etc/proxy-relay/.config-target
    ln -s .config-target /etc/proxy-relay/config.json
fi
if [ "${PREPARE_BACKUP:-0}" != 0 ]; then
    mkdir -p /var/lib/proxy-relay/backups
    chmod "$PREPARE_BACKUP" /var/lib/proxy-relay/backups
fi
if [ "${BACKUP_ROOT_SYMLINK:-0}" = 1 ]; then
    mkdir -p /var/lib/proxy-relay /var/lib/backup-target
    chmod 0755 /var/lib/backup-target
    ln -s /var/lib/backup-target /var/lib/proxy-relay/backups
fi
if [ "${OPT_DIR_SYMLINK:-0}" = 1 ]; then
    mkdir -p /opt/real-opt
    chmod 0755 /opt/real-opt
    ln -s /opt/real-opt /opt/proxy-relay
fi
if [ "${PREPARE_LOG:-0}" = 1 ]; then
    mkdir -p /var/log/proxy-relay
    printf 'old-error-log\n' > /var/log/proxy-relay/error.log
    chmod 0600 /var/log/proxy-relay/error.log
    chown 1:1 /var/log/proxy-relay/error.log
    printf 'extra-before\n' > /var/log/proxy-relay/extra.log
    chmod 0604 /var/log/proxy-relay/extra.log
    chown 5:5 /var/log/proxy-relay/extra.log
fi
if [ "${LOG_DIR_IS_FILE:-0}" = 1 ]; then
    printf 'not-a-directory\n' > /var/log/proxy-relay
    chmod 0644 /var/log/proxy-relay
fi
if [ "${VAR_LOG_RO:-0}" = 1 ]; then
    mount -o remount,ro /var/log
fi
export PATH="$RUN_PATH"
# Hard guard: RUN_PATH keeps the real system dirs after the fake bin on
# purpose, so check that systemctl did not fall through to a real binary.
# A bare `systemctl stop` here would stop the production unit.
sc_path=$(command -v systemctl 2>/dev/null) || {
    printf 'refusing: systemctl missing from PATH=%s\n' "$RUN_PATH" >&2
    exit 97
}
case $sc_path in
    /usr/bin/systemctl|/bin/systemctl|/usr/sbin/systemctl|/sbin/systemctl)
        printf 'refusing: systemctl resolves to the real binary %s (expected the fake on PATH=%s)\n' \
            "$sc_path" "$RUN_PATH" >&2
        exit 97
        ;;
esac
unset sc_path
export TMPDIR="$CASE_DIR/tmp"
export FAKE_NFT_DIR="$CASE_DIR/nft"
export FAKE_SYSTEMCTL_COUNT="$CASE_DIR/systemctl.count"
# Snapshot /etc/proxy-relay immediately before and after the run: the phase-A
# refusal for a non-regular published target must leave that tree byte- and
# mode-identical (and must not create it when it was absent). Regular files
# record their content hash and symlinks their target, so a same-size rewrite
# or a retargeted link is caught, not just a stat/mode change.
snapshot_etc() { # OUT
    if [ -e /etc/proxy-relay ] || [ -L /etc/proxy-relay ]; then
        find /etc/proxy-relay -print | LC_ALL=C sort | while IFS= read -r f; do
            stat -c '%a %u %g %n' "$f" 2>/dev/null || :
            if [ -L "$f" ]; then
                printf 'link %s -> %s\n' "$f" "$(readlink -- "$f" 2>/dev/null)"
            elif [ -f "$f" ]; then
                fh=$(sha256sum -- "$f" 2>/dev/null) || fh='sha256-unreadable'
                printf 'sha256 %s\n' "$fh"
            fi
        done > "$1"
    else
        printf 'ABSENT /etc/proxy-relay\n' > "$1"
    fi
}
snapshot_etc "$CASE_DIR/result/etc.pre"
cd "$FAULT_PKG"
pw_arg=$FAULT_PSK
if [ -n "${STDIN_FILE:-}" ]; then
    exec < "$STDIN_FILE"
    pw_arg=-
fi
# shellcheck disable=SC2086
pipe_rc_written=no
run_install() {
    if [ "${STDERR_FULL:-0}" = 1 ]; then
        sh install.sh --port "$PORT" --password-file "$pw_arg" $INSTALL_ARGS \
            >"$CASE_DIR/result/out" 2>/dev/full
    elif [ "${STDERR_PIPE:-0}" = 1 ]; then
        # stderr goes to a FIFO with no reader once the parent closes its
        # holding descriptor: every later write fails with EPIPE. A readiness
        # FIFO orders the open before that close, so the case is not a timing
        # race. With SIGPIPE ignored the installer must still compensate; the
        # child's status is captured by the parent, not by a pipeline.
        dp=$CASE_DIR/result/dead-pipe
        rd=$CASE_DIR/result/ready-pipe
        rm -f "$dp" "$rd"
        mkfifo "$dp" "$rd"
        exec 7<>"$dp"
        (
            exec 7>&-
            exec 2>"$dp"
            printf 'ready\n' >"$rd"
            exec sh install.sh --port "$PORT" --password-file "$pw_arg" $INSTALL_ARGS \
                >"$CASE_DIR/result/out"
        ) &
        dp_pid=$!
        exec 8<"$rd"
        IFS= read -r dp_ready <&8 || :
        exec 8<&-
        exec 7<&-
        if wait "$dp_pid"; then rc=0; else rc=$?; fi
        printf '%s\n' "$rc" > "$CASE_DIR/result/rc"
        : > "$CASE_DIR/result/err"
        pipe_rc_written=yes
        return 0
    elif [ "${STDOUT_PIPE:-0}" = 1 ]; then
        # Same dead-reader FIFO, on stdout only; stderr stays a file so the
        # post-commit banner failure is the only fault under test.
        dp=$CASE_DIR/result/dead-pipe
        rd=$CASE_DIR/result/ready-pipe
        rm -f "$dp" "$rd"
        mkfifo "$dp" "$rd"
        exec 7<>"$dp"
        (
            exec 7>&-
            exec 1>"$dp"
            printf 'ready\n' >"$rd"
            exec sh install.sh --port "$PORT" --password-file "$pw_arg" $INSTALL_ARGS \
                2>"$CASE_DIR/result/err"
        ) &
        dp_pid=$!
        exec 8<"$rd"
        IFS= read -r dp_ready <&8 || :
        exec 8<&-
        exec 7<&-
        if wait "$dp_pid"; then rc=0; else rc=$?; fi
        printf '%s\n' "$rc" > "$CASE_DIR/result/rc"
        : > "$CASE_DIR/result/out"
        pipe_rc_written=yes
        return 0
    elif [ "${STDOUT_FULL:-0}" = 1 ]; then
        sh install.sh --port "$PORT" --password-file "$pw_arg" $INSTALL_ARGS \
            >/dev/full 2>"$CASE_DIR/result/err"
    else
        sh install.sh --port "$PORT" --password-file "$pw_arg" $INSTALL_ARGS \
            >"$CASE_DIR/result/out" 2>"$CASE_DIR/result/err"
    fi
}
if run_install; then
    rc=0
else
    rc=$?
fi
[ "$pipe_rc_written" = yes ] || printf '%s\n' "$rc" > "$CASE_DIR/result/rc"
# A second install over the first: the account record must keep the `created`
# ownership of the accounts the first run made, not downgrade it to `reused`.
if [ "${ACCT_REINSTALL:-0}" = 1 ] && [ "$(cat "$CASE_DIR/result/rc")" = 0 ]; then
    if run_install; then
        printf '0\n' > "$CASE_DIR/result/rc2"
    else
        printf '%s\n' "$?" > "$CASE_DIR/result/rc2"
    fi
fi
if [ "${STATUS_RUN:-0}" = 1 ]; then
    # The installed copy, run from / so a script that depends on its own
    # directory (instead of the fixed /opt/proxy-relay path) is caught here.
    if ( cd / && sh /opt/proxy-relay/status.sh ) >"$CASE_DIR/result/status.out" 2>"$CASE_DIR/result/status.err"; then
        printf '0\n' > "$CASE_DIR/result/status.rc"
    else
        printf '%s\n' "$?" > "$CASE_DIR/result/status.rc"
    fi
fi
{
    for p in /opt/proxy-relay /etc/proxy-relay /var/log/proxy-relay \
             /var/lib/proxy-relay /var/lib/backup-target /opt/real-opt; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            find "$p" -print | while IFS= read -r f; do
                stat -c '%a %u %g %n' "$f" 2>/dev/null || :
            done
        else
            printf 'ABSENT %s\n' "$p"
        fi
    done
} > "$CASE_DIR/result/tree" 2>&1
snapshot_etc "$CASE_DIR/result/etc.post"
if [ -f /opt/proxy-relay/VERSION ]; then
    cp /opt/proxy-relay/VERSION "$CASE_DIR/result/opt-version"
fi
if [ -f /opt/proxy-relay/status.sh ]; then
    cp /opt/proxy-relay/status.sh "$CASE_DIR/result/opt-status.sh"
fi
if [ -f /var/log/proxy-relay/error.log ]; then
    cp /var/log/proxy-relay/error.log "$CASE_DIR/result/error.log"
fi
if [ -f /var/log/proxy-relay/extra.log ]; then
    cp /var/log/proxy-relay/extra.log "$CASE_DIR/result/extra.log"
fi
if [ -f /var/log/proxy-relay ]; then
    cp /var/log/proxy-relay "$CASE_DIR/result/log-path"
fi
# The compensation verdict must be on disk even when stderr is unusable.
br_result=$(find /var/lib/proxy-relay/backups -type f -name result 2>/dev/null | head -n 1) || br_result=
if [ -n "$br_result" ]; then
    cp -- "$br_result" "$CASE_DIR/result/backup-result" 2>/dev/null || :
fi
# The managed inventory is what uninstall.sh trusts; a successful install must
# leave it on disk.
if [ -f /var/lib/proxy-relay/managed.list ]; then
    cp -- /var/lib/proxy-relay/managed.list "$CASE_DIR/result/managed.list" 2>/dev/null || :
fi
if [ -f /var/lib/proxy-relay/accounts ]; then
    cp -- /var/lib/proxy-relay/accounts "$CASE_DIR/result/accounts" 2>/dev/null || :
fi
# Optional second half of the account-ownership check: uninstall the tree the
# installer just made, in the same namespace, and record what happened to the
# accounts. Only a successful install is uninstalled.
acct_snapshot() { # SUFFIX
    awk -F: '$1 == "proxy-relay" { print "passwd:" $0 }' /etc/passwd >"$CASE_DIR/result/acct.$1"
    awk -F: '$1 == "proxy-relay" { print "group:" $0 }' /etc/group >>"$CASE_DIR/result/acct.$1"
}
acct_record_copy() { # SUFFIX
    if [ -f /var/lib/proxy-relay/accounts ]; then
        cp -- /var/lib/proxy-relay/accounts "$CASE_DIR/result/accounts.$1" 2>/dev/null || :
    fi
}
acct_purge() { # SUFFIX
    if sh uninstall.sh --purge-logs >"$CASE_DIR/result/un.$1.out" 2>"$CASE_DIR/result/un.$1.err"; then
        printf '0\n' >"$CASE_DIR/result/un.$1.rc"
    else
        printf '%s\n' "$?" >"$CASE_DIR/result/un.$1.rc"
    fi
}
# A uid/gid change behind the record's back, to model an account removed and
# re-created from outside between install and purge.
acct_retag() { # UID GID
    sed "s|^proxy-relay:x:[0-9]*:[0-9]*:|proxy-relay:x:$1:$2:|" -i /etc/passwd
    sed "s|^proxy-relay:x:[0-9]*:|proxy-relay:x:$2:|" -i /etc/group
}
if [ "${ACCT_UNINSTALL:-0}" = 1 ] && [ "$(cat "$CASE_DIR/result/rc")" = 0 ]; then
    if [ "${ACCT_TAMPER_IDENTITY:-0}" = 1 ]; then
        acct_retag 987 987
    fi
    acct_snapshot pre
    if [ "${ACCT_DROP_RECORD:-0}" = 1 ]; then
        rm -f /var/lib/proxy-relay/accounts
    fi
    if sh uninstall.sh --purge-logs >"$CASE_DIR/result/un.out" 2>"$CASE_DIR/result/un.err"; then
        printf '0\n' >"$CASE_DIR/result/un.rc"
    else
        printf '%s\n' "$?" >"$CASE_DIR/result/un.rc"
    fi
    acct_snapshot post
    acct_record_copy post-uninstall
fi

# The sequence the fix is about: install, --purge-logs (account removed and the
# record marked deleted), the same name re-created from outside with a
# different uid, install again, --purge-logs again. The second purge must keep
# that account and say why.
if [ "${ACCT_EXTERNAL_REBUILD:-0}" = 1 ] && [ "$(cat "$CASE_DIR/result/rc")" = 0 ]; then
    cp -- "$CASE_DIR/result/out" "$CASE_DIR/result/seq.install1.out" 2>/dev/null || :
    cp -- "$CASE_DIR/result/err" "$CASE_DIR/result/seq.install1.err" 2>/dev/null || :
    acct_record_copy install1
    acct_purge 1
    acct_snapshot purge1
    acct_record_copy purge1
    printf '%s\n' 'proxy-relay:x:987:987::/nonexistent:/usr/sbin/nologin' >> /etc/passwd
    printf '%s\n' 'proxy-relay:x:987:' >> /etc/group
    if run_install; then
        printf '0\n' >"$CASE_DIR/result/seq.rc2"
    else
        printf '%s\n' "$?" >"$CASE_DIR/result/seq.rc2"
    fi
    cp -- "$CASE_DIR/result/out" "$CASE_DIR/result/seq.install2.out" 2>/dev/null || :
    cp -- "$CASE_DIR/result/err" "$CASE_DIR/result/seq.install2.err" 2>/dev/null || :
    acct_snapshot install2
    acct_record_copy install2
    acct_purge 2
    acct_snapshot purge2
    acct_record_copy purge2
fi

# The normal sequence: install, --purge-logs (removed, record deleted), install
# again (a fresh account this time, so `created`), --purge-logs removes it.
if [ "${ACCT_REBUILD_NORMAL:-0}" = 1 ] && [ "$(cat "$CASE_DIR/result/rc")" = 0 ]; then
    acct_record_copy install1
    acct_purge 1
    acct_snapshot purge1
    acct_record_copy purge1
    if run_install; then
        printf '0\n' >"$CASE_DIR/result/seq.rc2"
    else
        printf '%s\n' "$?" >"$CASE_DIR/result/seq.rc2"
    fi
    cp -- "$CASE_DIR/result/err" "$CASE_DIR/result/seq.install2.err" 2>/dev/null || :
    acct_snapshot install2
    acct_record_copy install2
    acct_purge 2
    acct_snapshot purge2
    acct_record_copy purge2
fi
exit 0
FAKE_RUNNER
    chmod 0755 "$fault_base/run.sh"

    # ---- uninstall runner --------------------------------------------------
    # Same namespace/fake discipline as run.sh: tmpfs over /etc (a copy of the
    # host's), /opt, /var/log and /var/lib, a PATH-only fake systemctl/nft and
    # a guard that refuses to fall through to the real systemctl. It builds a
    # completed installation (files, unit, log, managed.list), applies the
    # case's mutation, then runs the real uninstall.sh.
    cat > "$fault_base/un.sh" <<'FAKE_UNINSTALL_RUNNER'
#!/bin/sh
set -eu
mount -t tmpfs tmpfs /etc
cp -a "$FAULT_ETC_COPY/." /etc/
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /var/log
mount -t tmpfs tmpfs /var/lib
mkdir -p "$CASE_DIR/nft" "$CASE_DIR/result" "$CASE_DIR/tmp"
export TMPDIR="$CASE_DIR/tmp"
export FAKE_NFT_DIR="$CASE_DIR/nft"
export FAKE_SYSTEMCTL_COUNT="$CASE_DIR/systemctl.count"
export PATH="$RUN_PATH"
sc_path=$(command -v systemctl 2>/dev/null) || {
    printf 'refusing: systemctl missing from PATH=%s\n' "$RUN_PATH" >&2
    exit 97
}
case $sc_path in
    /usr/bin/systemctl|/bin/systemctl|/usr/sbin/systemctl|/sbin/systemctl)
        printf 'refusing: systemctl resolves to the real binary %s\n' "$sc_path" >&2
        exit 97
        ;;
esac
unset sc_path

if [ "${UN_INSTALLED:-1}" = 1 ]; then
    install -d -m 0755 /opt/proxy-relay
    printf 'xray-binary\n' > /opt/proxy-relay/xray
    printf '{"log": {}}\n' > /opt/proxy-relay/config.template.json
    printf '1.1.0\n' > /opt/proxy-relay/VERSION
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "status: installed"' > /opt/proxy-relay/status.sh
    chmod 0755 /opt/proxy-relay/xray /opt/proxy-relay/status.sh
    chmod 0644 /opt/proxy-relay/config.template.json /opt/proxy-relay/VERSION

    install -d -m 0750 /etc/proxy-relay
    printf '{"port": 28443}\n' > /etc/proxy-relay/config.json
    chmod 0640 /etc/proxy-relay/config.json
    printf 'table inet proxy_relay {\n}\n' > /etc/proxy-relay/firewall.nft
    chmod 0644 /etc/proxy-relay/firewall.nft

    install -d -m 0755 /etc/systemd/system
    printf '%s\n' '[Unit]' 'Description=proxy-relay' > /etc/systemd/system/proxy-relay.service
    chmod 0644 /etc/systemd/system/proxy-relay.service

    install -d -m 0750 /var/log/proxy-relay
    : > /var/log/proxy-relay/error.log
    chmod 0640 /var/log/proxy-relay/error.log
fi

if [ "${UN_SEED_NFT:-1}" = 1 ]; then
    printf 'table inet proxy_relay {\n\tchain input {\n\t}\n}\n' > "$CASE_DIR/nft/inet.proxy_relay"
fi

if [ "${UN_MANAGED:-yes}" = yes ]; then
    install -d -m 0700 /var/lib/proxy-relay
    : > /var/lib/proxy-relay/managed.list
    chmod 0644 /var/lib/proxy-relay/managed.list
    for spec in \
        "file /opt/proxy-relay/xray" \
        "file /opt/proxy-relay/config.template.json" \
        "file /opt/proxy-relay/VERSION" \
        "file /opt/proxy-relay/status.sh" \
        "file /etc/proxy-relay/config.json" \
        "file /etc/proxy-relay/firewall.nft" \
        "file /etc/systemd/system/proxy-relay.service" \
        "log /var/log/proxy-relay/error.log"; do
        set -- $spec
        [ -e "$2" ] || continue
        printf '%s\t%s\t%s\t%s\n' "$1" "$(stat -c '%a' "$2")" \
            "$(sha256sum "$2" | cut -d' ' -f1)" "$2" >> /var/lib/proxy-relay/managed.list
    done
fi

# Files the installer never wrote: they must survive and be listed.
if [ "${UN_EXTRA_OPT:-0}" = 1 ]; then
    printf 'foreign\n' > /opt/proxy-relay/foreign.conf
    chmod 0644 /opt/proxy-relay/foreign.conf
fi
if [ "${UN_EXTRA_LOG:-0}" = 1 ]; then
    printf 'audit\n' > /var/log/proxy-relay/audit.log
    chmod 0600 /var/log/proxy-relay/audit.log
fi
# A registered file that someone edited after the install.
if [ "${UN_TAMPER:-0}" = 1 ]; then
    printf '# edited after install\n' >> /opt/proxy-relay/config.template.json
fi

cd "$CASE_DIR/pkg"
if [ "${UN_PURGE:-0}" = 1 ]; then
    set -- --purge-logs
else
    set --
fi
if sh uninstall.sh "$@" >"$CASE_DIR/result/out" 2>"$CASE_DIR/result/err"; then
    rc=0
else
    rc=$?
fi
printf '%s\n' "$rc" > "$CASE_DIR/result/rc"
{
    for p in /opt/proxy-relay /etc/proxy-relay /var/log/proxy-relay \
             /var/lib/proxy-relay /etc/systemd/system/proxy-relay.service; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            find "$p" -print | LC_ALL=C sort | while IFS= read -r f; do
                stat -c '%a %u %g %n' "$f" 2>/dev/null || :
            done
        else
            printf 'ABSENT %s\n' "$p"
        fi
    done
    if [ -f "$CASE_DIR/nft/inet.proxy_relay" ]; then
        printf 'NFT present\n'
    else
        printf 'NFT absent\n'
    fi
} > "$CASE_DIR/result/tree" 2>&1
exit 0
FAKE_UNINSTALL_RUNNER
    chmod 0755 "$fault_base/un.sh"

    fault_fail=0
    fault_ok() { printf 'ok: %s\n' "$1"; }
    fault_bad() { printf 'FAIL: %s\n' "$1" >&2; fault_fail=1; }
    fault_skip() { printf 'skip: %s\n' "$1"; }

    # Fresh per-case package copy (hard links) and fresh state.
    new_case() { # NAME
        CASE_DIR=$fault_base/$1
        if [ -f "$CASE_DIR/result/rc" ]; then
            return 0
        fi
        mkdir -p "$CASE_DIR/result" "$CASE_DIR/tmp"
        cp -al "$fixture" "$CASE_DIR/pkg" 2>/dev/null || cp -a "$fixture" "$CASE_DIR/pkg"
        return 0
    }

    run_case() { # NAME
        CASE_DIR=$fault_base/$1
        CASE_DIR="$CASE_DIR" RUN_PATH="$RUN_PATH" FAULT_PKG=$CASE_DIR/pkg \
            unshare -m --propagation private sh "$fault_base/run.sh"
    }
    case_rc() { cat "$CASE_DIR/result/rc"; }
    case_err() { cat "$CASE_DIR/result/err"; }
    tree_absent() { grep -qx "ABSENT $1" "$CASE_DIR/result/tree"; }
    tree_has() { grep -qx "$1" "$CASE_DIR/result/tree"; }
    tree_path() { awk -v p="$1" '$4 == p { found = 1 } END { exit !found }' "$CASE_DIR/result/tree"; }
    tree_gone() { ! tree_path "$1"; }
    run_ucase() { # NAME
        CASE_DIR=$fault_base/$1
        CASE_DIR="$CASE_DIR" RUN_PATH="$RUN_PATH" FAULT_PKG=$CASE_DIR/pkg \
            unshare -m --propagation private sh "$fault_base/un.sh"
    }

    RUN_PATH="$fault_base/wrap:$fault_base/bin:/usr/sbin:/usr/bin:/bin"
    export INSTALL_ARGS=
    base_env() {
        export FAKE_SS_RC=0 FAKE_IP4=ok FAKE_IP6=ok
        unset FAKE_NFT_FAIL_FROM FAKE_NFT_MALFORMED FAKE_NFT_EXPORT_RC \
            FAKE_NFT_FAIL_APPLY_N FAKE_NFT_TAMPER_APPLY_N FAKE_DAEMON_FAIL_N \
            FAKE_NFT_CHECK_RC FAKE_NFT_UNKNOWN_OBJECT FAKE_IS_ACTIVE_RC \
            FAKE_LOADSTATE FAKE_LOADSTATE_FAIL FAKE_BK_RESULT_DIR \
            FAKE_SESSION_RESULT_DIR FAKE_RM_FAIL_SENSITIVE FAKE_SHRED_FAIL \
            FAKE_ACTIVE_STATE FAKE_SUB_STATE FAKE_STATE_FAIL \
            FAKE_STOP_RC FAKE_DISABLE_RC \
            UN_INSTALLED UN_MANAGED UN_PURGE UN_EXTRA_OPT UN_EXTRA_LOG \
            UN_TAMPER UN_SEED_NFT ACCT_PREEXIST ACCT_UNINSTALL ACCT_DROP_RECORD \
            ACCT_REINSTALL ACCT_TAMPER_IDENTITY ACCT_EXTERNAL_REBUILD \
            ACCT_REBUILD_NORMAL \
            PREPARE_OLD_VERSION STATUS_RUN \
            2>/dev/null || :
        export STDERR_FULL=0 STDERR_PIPE=0 STDOUT_PIPE=0 STDOUT_FULL=0
        export SEED_RELAY_TABLE=0 SEED_NEIGHBOUR=0 PREPARE_DIRS=0 PREPARE_LOG=0 \
            LOG_DIR_IS_FILE=0 VAR_LOG_RO=0 PREPARE_BACKUP=0 \
            BACKUP_ROOT_SYMLINK=0 OPT_DIR_SYMLINK=0 ETC_CONFIG_KIND= \
            PREPARE_OLD_STATUS=0 OPT_STATUS_KIND=
    }

    # ---- the seven pre-existing scenarios, kept --------------------------
    base_env
    export FAKE_SS_RC=1
    new_case ss-fail; run_case ss-fail
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'ss -lnt failed' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay; then
        fault_ok 'ss failure is a refusal (exit 1, not committed), nothing created'
    else
        fault_bad "ss failure: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    base_env
    export FAKE_NFT_FAIL_FROM=1
    new_case nft-unknown; run_case nft-unknown
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'cannot determine whether table inet proxy_relay exists' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        tree_absent /var/lib/proxy-relay; then
        fault_ok 'structured nft query failure is unknown, refused before any write'
    else
        fault_bad "nft unknown: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    base_env
    export SEED_RELAY_TABLE=1 FAKE_NFT_FAIL_APPLY_N=2 FAKE_DAEMON_FAIL_N=1
    new_case nft-restore-fail; run_case nft-restore-fail
    if [ "$(case_rc)" -eq 4 ] &&
        grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err" &&
        ! grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err"; then
        fault_ok 'a failing one-shot nft restore is reported as unknown (exit 4)'
    else
        fault_bad "nft restore failure: rc=$(case_rc) $(head -n 6 "$CASE_DIR/result/err")"
    fi

    base_env
    RUN_PATH="$fault_base/wrap:$fault_base/bin-nonft:/usr/bin:/bin"
    if PATH="$RUN_PATH" sh -c 'command -v nft' >/dev/null 2>&1; then
        fault_skip 'nft is visible on this host even without /usr/sbin'
    else
        export SEED_RELAY_TABLE=0
        new_case no-nft; run_case no-nft
        if [ "$(case_rc)" -eq 1 ] &&
            grep -q 'missing required tool: nft' "$CASE_DIR/result/err" &&
            grep -q 'not committed' "$CASE_DIR/result/err" &&
            tree_absent /opt/proxy-relay; then
            fault_ok 'a missing nft binary is refused before anything is written'
        else
            fault_bad "no nft: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
        fi
        export SEED_RELAY_TABLE=1
        new_case no-nft-present; run_case no-nft-present
        if [ "$(case_rc)" -eq 1 ] &&
            grep -q 'missing required tool: nft' "$CASE_DIR/result/err" &&
            grep -q 'not committed' "$CASE_DIR/result/err" &&
            tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay; then
            fault_ok 'a live table without nft is refused before anything is written'
        else
            fault_bad "no nft with present table: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
        fi
    fi
    RUN_PATH="$fault_base/wrap:$fault_base/bin:/usr/sbin:/usr/bin:/bin"

    base_env
    export FAKE_DAEMON_FAIL_N=1
    new_case rollback-success; run_case rollback-success
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        ! grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err" &&
        [ ! -e "$CASE_DIR/result/opt-version" ]; then
        fault_ok 'rollback re-checked the absent table and reported exit 3 (VERSION gone with the directory)'
    else
        fault_bad "rollback success: rc=$(case_rc) $(head -n 6 "$CASE_DIR/result/err")"
    fi

    base_env
    export FAKE_DAEMON_FAIL_N=1 PREPARE_DIRS=1 PREPARE_LOG=1
    new_case rollback-meta; run_case rollback-meta
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        tree_has '711 0 0 /opt/proxy-relay' &&
        tree_has '700 0 0 /etc/proxy-relay' &&
        tree_has '701 0 0 /var/log/proxy-relay' &&
        tree_has '600 1 1 /var/log/proxy-relay/error.log'; then
        fault_ok 'rollback restored directory and log file mode/owner'
    else
        fault_bad "rollback metadata: rc=$(case_rc) $(tail -n 12 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- new: VERSION is a managed file and status.sh reports it ---------
    base_env
    export STATUS_RUN=1
    new_case install-version; run_case install-version
    if [ "$(case_rc)" -eq 0 ] &&
        tree_has '644 0 0 /opt/proxy-relay/VERSION' &&
        [ -f "$CASE_DIR/result/opt-version" ] &&
        cmp -s "$fixture/VERSION" "$CASE_DIR/result/opt-version" &&
        [ "$(cat "$CASE_DIR/result/status.rc")" -eq 3 ] &&
        grep -qx 'version:  1\.2\.1' "$CASE_DIR/result/status.out"; then
        fault_ok 'VERSION is installed 0644 root:root and status.sh reports 1.2.1'
    else
        fault_bad "install VERSION: rc=$(case_rc) version=$(cat "$CASE_DIR/result/opt-version" 2>/dev/null | tr '\n' '|') status=$(head -n 3 "$CASE_DIR/result/status.out" 2>/dev/null | tr '\n' '|') $(head -n 3 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export PREPARE_DIRS=1 PREPARE_OLD_VERSION=1 FAKE_DAEMON_FAIL_N=1
    new_case rollback-version; run_case rollback-version
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        tree_has '644 0 0 /opt/proxy-relay/VERSION' &&
        [ "$(cat "$CASE_DIR/result/opt-version")" = '0.9.9' ]; then
        fault_ok 'a pre-existing VERSION is restored byte-for-byte after a failed commit'
    else
        fault_bad "rollback VERSION: rc=$(case_rc) version=$(cat "$CASE_DIR/result/opt-version" 2>/dev/null | tr '\n' '|') $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- status.sh is a managed file, next to VERSION --------------------
    # install.sh publishes it to /opt/proxy-relay/status.sh (0755 root:root)
    # and verify_install compares bytes and mode. STATUS_RUN executes that
    # installed copy with / as the working directory, so a status.sh that
    # relies on its own location instead of the fixed path fails here.
    base_env
    export STATUS_RUN=1 PREPARE_DIRS=1
    new_case install-status; run_case install-status
    if [ "$(case_rc)" -eq 0 ] &&
        tree_has '755 0 0 /opt/proxy-relay/status.sh' &&
        [ -f "$CASE_DIR/result/opt-status.sh" ] &&
        cmp -s "$fixture/status.sh" "$CASE_DIR/result/opt-status.sh" &&
        [ "$(cat "$CASE_DIR/result/status.rc")" -eq 3 ] &&
        grep -qx 'version:  1\.2\.1' "$CASE_DIR/result/status.out"; then
        fault_ok 'status.sh is installed 0755 root:root, byte-identical, and the installed copy reports 1.2.1'
    else
        fault_bad "install status.sh: rc=$(case_rc) mode=$(grep ' /opt/proxy-relay/status.sh$' "$CASE_DIR/result/tree" | tr '\n' '|') status=$(head -n 3 "$CASE_DIR/result/status.out" 2>/dev/null | tr '\n' '|') $(head -n 3 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # publish() uses `mv -f` over a regular file, so a stale/hand-edited copy
    # is replaced, not refused. Assert exactly that: 0755 and the packaged
    # bytes win, and the result is verified as part of the install.
    base_env
    export PREPARE_OLD_STATUS=1 STATUS_RUN=1
    new_case install-status-overwrites; run_case install-status-overwrites
    if [ "$(case_rc)" -eq 0 ] &&
        tree_has '755 0 0 /opt/proxy-relay/status.sh' &&
        cmp -s "$fixture/status.sh" "$CASE_DIR/result/opt-status.sh" &&
        ! grep -q 'status: stale copy' "$CASE_DIR/result/opt-status.sh" &&
        grep -qx 'version:  1\.2\.1' "$CASE_DIR/result/status.out"; then
        fault_ok 'a hand-edited status.sh is overwritten (publish mv -f semantics), 0755 and packaged bytes win'
    else
        fault_bad "status.sh overwrite: rc=$(case_rc) mode=$(grep ' /opt/proxy-relay/status.sh$' "$CASE_DIR/result/tree" | tr '\n' '|') $(head -n 3 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # A failed commit must put the pre-install copy back byte-for-byte,
    # including its 0700 mode, like every other recorded item.
    base_env
    export PREPARE_OLD_STATUS=1 FAKE_DAEMON_FAIL_N=1
    new_case rollback-status-restore; run_case rollback-status-restore
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        tree_has '700 0 0 /opt/proxy-relay/status.sh' &&
        [ -f "$CASE_DIR/result/opt-status.sh" ] &&
        ! cmp -s "$fixture/status.sh" "$CASE_DIR/result/opt-status.sh" &&
        [ "$(sed -n '3p' "$CASE_DIR/result/opt-status.sh")" = 'printf "%s\n" "status: stale copy"' ]; then
        fault_ok 'a pre-existing status.sh is restored byte-for-byte with its 0700 mode after a failed commit'
    else
        fault_bad "rollback status.sh: rc=$(case_rc) mode=$(grep ' /opt/proxy-relay/status.sh$' "$CASE_DIR/result/tree" | tr '\n' '|') body=$(sed -n '3p' "$CASE_DIR/result/opt-status.sh" 2>/dev/null | tr '\n' '|') $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ... and when it did not exist before, the rollback removes it again
    # while the pre-existing /opt/proxy-relay directory keeps its 0711.
    base_env
    export PREPARE_DIRS=1 FAKE_DAEMON_FAIL_N=1
    new_case rollback-status-remove; run_case rollback-status-remove
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        tree_has '711 0 0 /opt/proxy-relay' &&
        ! grep -q ' /opt/proxy-relay/status.sh$' "$CASE_DIR/result/tree"; then
        fault_ok 'status.sh that did not exist before the install is removed by the rollback'
    else
        fault_bad "rollback status.sh removal: rc=$(case_rc) tree=$(grep ' /opt/proxy-relay' "$CASE_DIR/result/tree" | tr '\n' '|') $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # status.sh is in the phase-A publish-target preflight too: a directory at
    # that path is refused before anything is written.
    base_env
    export OPT_STATUS_KIND=dir
    new_case status-dir; run_case status-dir
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        grep -q '/opt/proxy-relay/status.sh exists and is not a regular file' "$CASE_DIR/result/err" &&
        tree_has '755 0 0 /opt/proxy-relay' &&
        tree_has '755 0 0 /opt/proxy-relay/status.sh' &&
        tree_absent /var/lib/proxy-relay; then
        fault_ok 'a directory at /opt/proxy-relay/status.sh is refused in phase A'
    else
        fault_bad "status.sh directory: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- new: xray -test must not touch the official log path ------------
    base_env
    new_case xray-fail
    rm -rf "$CASE_DIR/pkg"
    make_pkg "$CASE_DIR/pkg" broken
    run_case xray-fail
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'xray rejected the rendered config' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_absent /var/log/proxy-relay &&
        case_err | grep -q 'log.error redirected into the scratch directory'; then
        fault_ok 'a failing xray -test never creates the official log directory or file'
    else
        fault_bad "xray failure: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err")"
    fi

    # ---- new: log path is not usable -------------------------------------
    base_env
    export LOG_DIR_IS_FILE=1
    new_case log-dir-is-file; run_case log-dir-is-file
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'exists and is not a directory' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        [ "$(cat "$CASE_DIR/result/log-path" 2>/dev/null)" = 'not-a-directory' ]; then
        fault_ok 'a non-directory log path is refused and left untouched'
    else
        fault_bad "log path is a file: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err")"
    fi

    base_env
    export VAR_LOG_RO=1
    new_case log-parent-ro; run_case log-parent-ro
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'is not writable' "$CASE_DIR/result/err" &&
        tree_absent /var/log/proxy-relay; then
        fault_ok 'a read-only /var/log is refused with no half-created log directory'
    else
        fault_bad "read-only /var/log: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err")"
    fi

    # ---- new: other files inside an existing log directory stay untouched -
    base_env
    export PREPARE_LOG=1
    new_case log-extra-untouched; run_case log-extra-untouched
    if [ "$(case_rc)" -eq 0 ] &&
        tree_has '604 5 5 /var/log/proxy-relay/extra.log' &&
        [ "$(cat "$CASE_DIR/result/extra.log")" = 'extra-before' ] &&
        tree_has '640 990 990 /var/log/proxy-relay/error.log' &&
        [ "$(cat "$CASE_DIR/result/error.log")" = 'old-error-log' ]; then
        fault_ok 'only the log directory and log.error are managed; extra.log keeps mode/owner/content'
    else
        fault_bad "existing log directory: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err") $(grep 'extra.log' "$CASE_DIR/result/tree" | tr '\n' '|')"
    fi

    # ---- new: one-batch table replacement with --allow-cidr --------------
    base_env
    export SEED_RELAY_TABLE=1 SEED_NEIGHBOUR=1
    INSTALL_ARGS='--allow-cidr 203.0.113.0/24'
    new_case cidr-install-ok; run_case cidr-install-ok
    if [ "$(case_rc)" -eq 0 ] &&
        grep -q 'iifname "lo" accept' "$CASE_DIR/nft/inet.proxy_relay" &&
        grep -q 'ip saddr 203.0.113.0/24 tcp dport 28443 accept' "$CASE_DIR/nft/inet.proxy_relay" &&
        grep -q 'tcp dport 28443 drop' "$CASE_DIR/nft/inet.proxy_relay" &&
        grep -q 'type filter hook input priority 0; policy accept;' "$CASE_DIR/nft/ip.filter"; then
        fault_ok 'a pre-existing table is replaced in one batch, the neighbour table is untouched'
    else
        fault_bad "cidr install: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err") $(cat "$CASE_DIR/nft/inet.proxy_relay" 2>/dev/null | tr '\n' '|')"
    fi
    INSTALL_ARGS=

    # ---- new: dual-stack address collection ------------------------------
    ip_case() { # NAME EXPECTED_RC EXPECTED_MSG
        new_case "$1"; run_case "$1"
        if [ "$(case_rc)" -eq "$2" ] &&
            { [ -z "$3" ] || grep -q -- "$3" "$CASE_DIR/result/err"; }; then
            fault_ok "address collection: $1"
        else
            fault_bad "address collection $1: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err")"
        fi
    }
    base_env
    INSTALL_ARGS=--dry-run
    export FAKE_IP4=fail
    ip_case ip4-fail 1 'cannot enumerate IPv4 addresses'
    base_env
    export FAKE_IP6=fail
    ip_case ip6-fail 1 'cannot enumerate IPv6 addresses'
    base_env
    export FAKE_IP4=empty
    ip_case ip4-empty-ok 0 ''
    base_env
    export FAKE_IP4=empty FAKE_IP6=empty
    ip_case ip-both-empty 1 'no global IPv4 or IPv6 address'
    base_env
    export FAKE_IP6=interrupted
    ip_case ip-interrupted 1 'wrote to stderr'
    base_env
    export FAKE_IP6=artifact
    ip_case ip-artifact-placeholder 0 ''
    base_env
    export FAKE_IP6=badjson
    ip_case ip-bad-json 1 'malformed JSON'
    INSTALL_ARGS=

    # ---- new: first write of the commit phase followed by a failure ------
    base_env
    export FAKE_DAEMON_FAIL_N=1
    new_case backup-then-fail; run_case backup-then-fail
    case "$(case_rc)" in
        3|4)
            if grep -q 'not committed' "$CASE_DIR/result/err"; then
                fault_bad "backup-then-fail: a commit-phase failure claimed not committed"
            else
                fault_ok "backup-then-fail entered compensation (exit $(case_rc)), never exit 1"
            fi
            ;;
        *) fault_bad "backup-then-fail: rc=$(case_rc) is neither 3 nor 4" ;;
    esac

    # ---- new: a stdout write failure after a successful commit -----------
    # The installer must finish with 0 once it has committed and verified. If
    # stdout is a full device, a late printf under `set -e` must not turn the
    # run into exit 1 ("refused before commit"); it must still be installed.
    base_env
    export STDOUT_FULL=1
    new_case stdout-full; run_case stdout-full
    unset STDOUT_FULL
    if [ "$(case_rc)" -eq 0 ] &&
        ! grep -q 'not committed' "$CASE_DIR/result/err" &&
        ! grep -q 'restoring the recorded pre-install objects' "$CASE_DIR/result/err" &&
        grep -q ' /opt/proxy-relay/xray$' "$CASE_DIR/result/tree" &&
        grep -q ' /etc/proxy-relay/config.json$' "$CASE_DIR/result/tree"; then
        fault_ok 'a stdout failure after a verified commit still exits 0 with the install in place'
    else
        fault_bad "stdout full: rc=$(case_rc) $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- new: stderr unusable during a B-phase failure -------------------
    # The verdict must come from the restore checks, not from whether a log
    # line could be printed. With stderr on /dev/full every note() fails; the
    # installer must still compensate, exit 3 (or 4 if a check fails), never 1,
    # and record the verdict under the transaction backup.
    base_env
    export STDERR_FULL=1 SEED_RELAY_TABLE=1 FAKE_DAEMON_FAIL_N=1
    new_case stderr-full-rollback; run_case stderr-full-rollback
    rc=$(case_rc)
    if [ "$rc" -eq 3 ] &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        grep -q 'tcp dport 28443 drop' "$CASE_DIR/nft/inet.proxy_relay" &&
        grep -qx 'state=compensated' "$CASE_DIR/result/backup-result" &&
        grep -qx 'rc=3' "$CASE_DIR/result/backup-result"; then
        fault_ok 'a failing stderr during B-phase failure still restores files and nft, exit 3, verdict on disk'
    else
        fault_bad "stderr full rollback: rc=$rc result=$(cat "$CASE_DIR/result/backup-result" 2>/dev/null | tr '\n' '|') nft=$(cat "$CASE_DIR/nft/inet.proxy_relay" 2>/dev/null | tr '\n' '|')"
    fi

    # ---- new: stderr is a pipe whose reader already exited ---------------
    # Same failure, but the write error is EPIPE rather than ENOSPC. SIGPIPE
    # must not kill the shell before compensation runs.
    base_env
    export STDERR_PIPE=1 FAKE_DAEMON_FAIL_N=1
    new_case stderr-pipe-rollback; run_case stderr-pipe-rollback
    rc=$(case_rc)
    if { [ "$rc" -eq 3 ] || [ "$rc" -eq 4 ]; } &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        [ ! -e "$CASE_DIR/nft/inet.proxy_relay" ] &&
        grep -qx 'state=compensated' "$CASE_DIR/result/backup-result" &&
        grep -qx "rc=$rc" "$CASE_DIR/result/backup-result"; then
        fault_ok "a closed stderr pipe during B-phase failure still compensates (exit $rc)"
    else
        fault_bad "stderr pipe rollback: rc=$rc result=$(cat "$CASE_DIR/result/backup-result" 2>/dev/null | tr '\n' '|')"
    fi

    # ---- new: stdout is a pipe whose reader already exited ---------------
    # After a verified commit, a dead stdout pipe must not kill the process
    # through SIGPIPE and must not turn the exit status into non-zero.
    base_env
    export STDOUT_PIPE=1
    new_case stdout-pipe-success; run_case stdout-pipe-success
    if [ "$(case_rc)" -eq 0 ] &&
        ! grep -q 'not committed' "$CASE_DIR/result/err" &&
        ! grep -q 'compensated and checked' "$CASE_DIR/result/err" &&
        grep -q ' /opt/proxy-relay/xray$' "$CASE_DIR/result/tree" &&
        grep -q ' /etc/proxy-relay/config.json$' "$CASE_DIR/result/tree"; then
        fault_ok 'a closed stdout pipe after a verified commit still exits 0, install intact'
    else
        fault_bad "stdout pipe: rc=$(case_rc) $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- new: the documented stdin example, end to end -------------------
    # `head -c 32 /dev/urandom | base64 -w0` writes no trailing newline; that
    # exact file is piped into `--password-file -` and must complete a dry run.
    base_env
    head -c 32 /dev/urandom | base64 -w0 > "$fault_base/doc.key"
    export STDIN_FILE="$fault_base/doc.key"
    INSTALL_ARGS=--dry-run
    new_case doc-stdin-dryrun; run_case doc-stdin-dryrun
    if [ "$(case_rc)" -eq 0 ] &&
        grep -q 'dry run: proxy-relay' "$CASE_DIR/result/out"; then
        fault_ok 'documented `base64 -w0` key piped to --password-file - passes a dry run'
    else
        fault_bad "doc stdin dry run: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi
    unset STDIN_FILE
    INSTALL_ARGS=

    # ---- new: nft state verification after the rollback ------------------
    base_env
    export FAKE_DAEMON_FAIL_N=1 FAKE_NFT_FAIL_FROM=3
    new_case absent-rollback-unknown; run_case absent-rollback-unknown
    if [ "$(case_rc)" -eq 4 ] &&
        ! grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        grep -q 'nft table state is unknown' "$CASE_DIR/result/err"; then
        fault_ok 'absent table plus a failing rollback query is unknown (exit 4), no verified claim'
    else
        fault_bad "absent + rollback query error: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_DAEMON_FAIL_N=1
    new_case absent-rollback-absent; run_case absent-rollback-absent
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err"; then
        fault_ok 'absent table plus a confirmed absent rollback is exit 3'
    else
        fault_bad "absent + rollback absent: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export SEED_RELAY_TABLE=1 FAKE_DAEMON_FAIL_N=1 FAKE_NFT_TAMPER_APPLY_N=2
    new_case present-rollback-mismatch; run_case present-rollback-mismatch
    if [ "$(case_rc)" -eq 4 ] &&
        ! grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        grep -q 'the restored rules differ from the pre-install export' "$CASE_DIR/result/err"; then
        fault_ok 'a restored table with different rules is unknown (exit 4)'
    else
        fault_bad "present + tampered restore: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- new: neighbouring tables are never touched ----------------------
    base_env
    export SEED_NEIGHBOUR=1 FAKE_DAEMON_FAIL_N=1
    new_case neighbour-intact; run_case neighbour-intact
    if [ "$(case_rc)" -eq 3 ] &&
        [ -f "$CASE_DIR/nft/ip.filter" ] &&
        grep -q 'type filter hook input priority 0; policy accept;' "$CASE_DIR/nft/ip.filter" &&
        grep -q 'chain input' "$CASE_DIR/nft/ip.filter"; then
        fault_ok 'a neighbouring table survives the install and the rollback unchanged'
    else
        fault_bad "neighbour table: rc=$(case_rc) $(tail -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- the rollback queries nft itself ----------------------------------
    # The unit never reaches the nft batch (a symlink at /opt/proxy-relay makes
    # item_prepare refuse), so this is exactly "nft not attempted"; the second
    # `nft -j list tables` is the rollback's own query, and it fails.
    base_env
    export OPT_DIR_SYMLINK=1 FAKE_NFT_FAIL_FROM=2
    new_case rb-nft-query-fail; run_case rb-nft-query-fail
    if [ "$(case_rc)" -eq 4 ] &&
        grep -q 'the nftables table was never touched' "$CASE_DIR/result/err" &&
        grep -q 'cannot re-read the nftables table state' "$CASE_DIR/result/err" &&
        grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err" &&
        ! grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        ! grep -q 'rollback objects restored' "$CASE_DIR/result/err" &&
        tree_has '777 0 0 /opt/proxy-relay'; then
        fault_ok 'a rollback whose own nft query fails is unknown (exit 4), no verified claim'
    else
        fault_bad "rollback nft query: rc=$(case_rc) $(tail -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export OPT_DIR_SYMLINK=1
    new_case rb-nft-query-ok; run_case rb-nft-query-ok
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        ! grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err"; then
        fault_ok 'the same rollback with a working nft query is exit 3'
    else
        fault_bad "rollback nft query ok: rc=$(case_rc) $(tail -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- an existing backup root is a transaction object -----------------
    base_env
    export PREPARE_BACKUP=0755 FAKE_DAEMON_FAIL_N=1
    new_case backup-root-mode; run_case backup-root-mode
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err" &&
        tree_has '755 0 0 /var/lib/proxy-relay/backups'; then
        fault_ok 'an existing 0755 backup root is restored to 0755 after a rollback'
    else
        fault_bad "backup root mode: rc=$(case_rc) $(grep 'proxy-relay/backups' "$CASE_DIR/result/tree" | tr '\n' '|')"
    fi

    base_env
    export BACKUP_ROOT_SYMLINK=1
    new_case backup-root-symlink; run_case backup-root-symlink
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'is a symbolic link' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_has '755 0 0 /var/lib/backup-target' &&
        tree_absent /opt/proxy-relay; then
        fault_ok 'a symlinked backup root is refused before any write'
    else
        fault_bad "backup root symlink: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    # ---- systemctl is-active is three-state -----------------------------
    base_env
    export FAKE_IS_ACTIVE_RC=0
    INSTALL_ARGS=--dry-run
    new_case service-active; run_case service-active
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'proxy-relay.service is running' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err"; then
        fault_ok 'is-active rc=0 is a refusal (service running)'
    else
        fault_bad "service active: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    base_env
    export FAKE_IS_ACTIVE_RC=3
    new_case service-inactive; run_case service-inactive
    if [ "$(case_rc)" -eq 0 ] &&
        ! grep -q 'is running' "$CASE_DIR/result/err"; then
        fault_ok 'is-active rc=3 continues the dry run'
    else
        fault_bad "service inactive: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    base_env
    export FAKE_IS_ACTIVE_RC=5
    new_case service-unknown; run_case service-unknown
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'cannot determine whether proxy-relay.service is active' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_absent /opt/proxy-relay; then
        fault_ok 'is-active rc=5 is unknown, refused before any write'
    else
        fault_bad "service unknown: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi
    INSTALL_ARGS=

    # ---- the unit must be loaded, and only that --------------------------
    base_env
    export FAKE_LOADSTATE=
    new_case unit-loadstate-empty; run_case unit-loadstate-empty
    if [ "$(case_rc)" -eq 4 ] &&
        grep -q 'cannot read the installed unit load state' "$CASE_DIR/result/err" &&
        grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err" &&
        ! grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err"; then
        fault_ok 'an empty LoadState is a failed query, not a clean install (exit 4)'
    else
        fault_bad "empty LoadState: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_LOADSTATE_FAIL=1
    new_case unit-loadstate-query-fail; run_case unit-loadstate-query-fail
    if [ "$(case_rc)" -eq 4 ] &&
        grep -q 'cannot read the installed unit load state' "$CASE_DIR/result/err" &&
        grep -q 'cannot read the unit load state' "$CASE_DIR/result/err" &&
        grep -q 'UNKNOWN (exit 4)' "$CASE_DIR/result/err"; then
        fault_ok 'a failed LoadState query is exit 4 on both the install and the rollback side'
    else
        fault_bad "LoadState query failure: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_LOADSTATE=not-found
    new_case unit-loadstate-notfound; run_case unit-loadstate-notfound
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q "not 'loaded'" "$CASE_DIR/result/err" &&
        grep -q 'compensated and checked (exit 3)' "$CASE_DIR/result/err"; then
        fault_ok "an install that leaves the unit 'not-found' fails, then rolls back to 3"
    else
        fault_bad "LoadState not-found: rc=$(case_rc) $(tail -n 5 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- an unknown nft object is not a clean ruleset --------------------
    base_env
    export FAKE_NFT_UNKNOWN_OBJECT=1
    new_case nft-unknown-object; run_case nft-unknown-object
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'cannot interpret the nft table list' "$CASE_DIR/result/err" &&
        grep -q 'cannot determine whether table inet proxy_relay exists' "$CASE_DIR/result/err" &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        tree_absent /opt/proxy-relay && tree_absent /var/lib/proxy-relay; then
        fault_ok 'a valid JSON document with an unknown object is refused, never read as absent'
    else
        fault_bad "nft unknown object: rc=$(case_rc) $(head -n 4 "$CASE_DIR/result/err")"
    fi

    # ---- new: a published target that is not a regular file is refused -----
    # GNU mv would move the candidate *into* the directory, the config check
    # would fail, and the old compensation restored only the directory's
    # metadata while claiming success. Phase A now refuses the shape before
    # anything is written; the /etc tree must be identical afterwards.
    base_env
    export PREPARE_DIRS=1 ETC_CONFIG_KIND=dir
    new_case etc-config-dir; run_case etc-config-dir
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        grep -q 'exists and is not a regular file' "$CASE_DIR/result/err" &&
        cmp -s "$CASE_DIR/result/etc.pre" "$CASE_DIR/result/etc.post" &&
        ! grep -q 'proxy-relay-publish' "$CASE_DIR/result/etc.post" &&
        tree_has '711 0 0 /opt/proxy-relay' &&
        tree_absent /var/lib/proxy-relay; then
        fault_ok 'a directory at config.json is refused in phase A with the /etc tree unchanged'
    else
        fault_bad "config.json directory: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    base_env
    export PREPARE_DIRS=1 ETC_CONFIG_KIND=symlink
    new_case etc-config-symlink; run_case etc-config-symlink
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'not committed' "$CASE_DIR/result/err" &&
        grep -q 'is a symbolic link' "$CASE_DIR/result/err" &&
        cmp -s "$CASE_DIR/result/etc.pre" "$CASE_DIR/result/etc.post" &&
        ! grep -q 'proxy-relay-publish' "$CASE_DIR/result/etc.post" &&
        tree_has '711 0 0 /opt/proxy-relay' &&
        tree_absent /var/lib/proxy-relay; then
        fault_ok 'a symlink at config.json is refused in phase A with the /etc tree unchanged'
    else
        fault_bad "config.json symlink: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/err")"
    fi

    # ---- a kept session must not keep key material -----------------------
    # When `$BK/result` cannot be written, finalize keeps the scratch
    # directory for its result line. That directory holds the rendered config
    # and the raw `psk`; all of it except `result` must be wiped. These three
    # cases inject a directory at `$BK/result`, and optionally at
    # `$SESSION/result`, and a failing shred/rm for the sensitive files.
    session_dir() { # -> the kept scratch directory, if any
        for sd in "$CASE_DIR"/tmp/proxy-relay.*; do
            [ -d "$sd" ] || continue
            printf '%s\n' "$sd"
            return 0
        done
        return 1
    }
    session_has_key() { # DIR
        grep -rqF -- "$test_psk" "$1" 2>/dev/null
    }

    base_env
    export FAKE_DAEMON_FAIL_N=1 FAKE_BK_RESULT_DIR=1
    new_case kept-session-scrub; run_case kept-session-scrub
    sess=$(session_dir || :)
    if [ "$(case_rc)" -eq 3 ] && [ -n "$sess" ] &&
        grep -qx 'state=compensated' "$sess/result" &&
        grep -qx 'rc=3' "$sess/result" &&
        grep -qx 'cleanup=ok' "$sess/result" &&
        [ ! -e "$sess/psk" ] && [ ! -e "$sess/config.json" ] &&
        [ ! -e "$sess/config.test.json" ] && ! session_has_key "$sess"; then
        fault_ok 'a kept session keeps only result; psk/config are wiped and cleanup=ok is recorded'
    else
        fault_bad "kept session scrub: rc=$(case_rc) files=$(ls -A "${sess:-/nonexistent}" 2>/dev/null | tr '\n' '|') result=$(cat "${sess:-/nonexistent}/result" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export FAKE_DAEMON_FAIL_N=1 FAKE_BK_RESULT_DIR=1 FAKE_SESSION_RESULT_DIR=1
    new_case kept-session-noresult; run_case kept-session-noresult
    sess=$(session_dir || :)
    if [ "$(case_rc)" -eq 3 ] && [ -n "$sess" ] &&
        grep -q 'no durable result record' "$CASE_DIR/result/err" &&
        [ -d "$sess/result" ] &&
        [ ! -e "$sess/psk" ] && [ ! -e "$sess/config.json" ] &&
        [ ! -e "$sess/config.test.json" ] && ! session_has_key "$sess"; then
        fault_ok 'no writable result path: exit 3, the failure is named, and keys are still wiped'
    else
        fault_bad "kept session without result: rc=$(case_rc) files=$(ls -A "${sess:-/nonexistent}" 2>/dev/null | tr '\n' '|') err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_DAEMON_FAIL_N=1 FAKE_BK_RESULT_DIR=1 \
        FAKE_RM_FAIL_SENSITIVE=1 FAKE_SHRED_FAIL=1
    new_case kept-session-cleanup-fail; run_case kept-session-cleanup-fail
    sess=$(session_dir || :)
    if [ "$(case_rc)" -eq 3 ] && [ -n "$sess" ] &&
        grep -qx 'state=compensated' "$sess/result" &&
        grep -qx 'rc=3' "$sess/result" &&
        grep -qx 'cleanup=failed' "$sess/result" &&
        grep -q 'cleanup: scratch files that may contain the key could not all be removed' \
            "$CASE_DIR/result/err" &&
        [ -e "$sess/psk" ] && [ -e "$sess/config.json" ] &&
        ! session_has_key "$sess"; then
        fault_ok 'a failed sensitive-file removal is reported (cleanup=failed + stderr), key material is overwritten'
    else
        fault_bad "kept session cleanup failure: rc=$(case_rc) result=$(cat "${sess:-/nonexistent}/result" 2>/dev/null | tr '\n' '|') err=$(grep 'cleanup' "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- install writes the managed inventory ----------------------------
    # Reuses the install-version run above (same case directory): a verified
    # install must leave /var/lib/proxy-relay/managed.list naming exactly the
    # objects it published, with the mode it actually installed.
    base_env
    new_case install-version
    inv_ok=yes
    [ -f "$CASE_DIR/result/managed.list" ] || inv_ok=no
    if [ "$inv_ok" = yes ]; then
        awk -F'\t' '
            BEGIN {
                want["/opt/proxy-relay/xray"] = "file 755"
                want["/opt/proxy-relay/config.template.json"] = "file 644"
                want["/opt/proxy-relay/VERSION"] = "file 644"
                want["/opt/proxy-relay/status.sh"] = "file 755"
                want["/etc/proxy-relay/config.json"] = "file 640"
                want["/etc/systemd/system/proxy-relay.service"] = "file 644"
                want["/var/log/proxy-relay/error.log"] = "log 640"
            }
            NF != 4 || length($3) != 64 { bad = 1 }
            {
                if (!($4 in want) || ($1 " " $2) != want[$4]) { bad = 1 }
                delete want[$4]
                n++
            }
            END { if (n != 7 || length(want) != 0) bad = 1; exit bad }
        ' "$CASE_DIR/result/managed.list" || inv_ok=no
    fi
    if [ "$(case_rc)" -eq 0 ] && [ "$inv_ok" = yes ]; then
        fault_ok 'a verified install registers xray, template, VERSION, status.sh, config, unit and the created log in managed.list'
    else
        fault_bad "managed inventory: rc=$(case_rc) $(cat "$CASE_DIR/result/managed.list" 2>/dev/null | tr '\t\n' ': |')"
    fi

    # ---- uninstall: only registered objects -------------------------------
    # Every case runs the real uninstall.sh in the same namespace/fake setup,
    # against a completed installation built by un.sh.

    base_env
    new_case un-default; run_ucase un-default
    if [ "$(case_rc)" -eq 0 ] &&
        tree_gone /opt/proxy-relay/xray &&
        tree_gone /opt/proxy-relay/config.template.json &&
        tree_gone /opt/proxy-relay/VERSION &&
        tree_gone /opt/proxy-relay/status.sh &&
        tree_gone /etc/proxy-relay/config.json &&
        tree_gone /etc/systemd/system/proxy-relay.service &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        tree_path /var/log/proxy-relay/error.log &&
        tree_path /var/lib/proxy-relay/managed.list &&
        grep -qx 'NFT absent' "$CASE_DIR/result/tree"; then
        fault_ok 'uninstall removes every registered file and rmdirs the emptied directories, but keeps the log and the inventory'
    else
        fault_bad "uninstall default: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export UN_EXTRA_OPT=1 UN_EXTRA_LOG=1
    new_case un-foreign; run_ucase un-foreign
    if [ "$(case_rc)" -eq 0 ] &&
        tree_path /opt/proxy-relay/foreign.conf &&
        tree_path /var/log/proxy-relay/audit.log &&
        tree_path /var/log/proxy-relay/error.log &&
        tree_path /opt/proxy-relay &&
        tree_gone /opt/proxy-relay/xray &&
        grep -q '/opt/proxy-relay/foreign.conf' "$CASE_DIR/result/err" &&
        grep -q '/var/log/proxy-relay/audit.log' "$CASE_DIR/result/err"; then
        fault_ok 'foreign files in /opt/proxy-relay and the log directory survive and are listed, the directory is kept'
    else
        fault_bad "uninstall foreign files: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_STOP_RC=1 FAKE_ACTIVE_STATE=active FAKE_SUB_STATE=running
    new_case un-stop-active; run_ucase un-stop-active
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'still active after a failed stop' "$CASE_DIR/result/err" &&
        grep -q 'ActiveState=active SubState=running' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/xray &&
        tree_path /etc/proxy-relay/config.json &&
        tree_path /etc/systemd/system/proxy-relay.service &&
        grep -qx 'NFT present' "$CASE_DIR/result/tree"; then
        fault_ok 'a failed stop with ActiveState=active is refused and nothing is deleted'
    else
        fault_bad "uninstall stop active: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_STOP_RC=1 FAKE_STATE_FAIL=1
    new_case un-stop-unknown; run_ucase un-stop-unknown
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'cannot determine whether proxy-relay.service is active' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/xray &&
        tree_path /etc/systemd/system/proxy-relay.service; then
        fault_ok 'a failed stop whose ActiveState/SubState query also fails is refused (unknown is not "stopped")'
    else
        fault_bad "uninstall stop unknown: rc=$(case_rc) err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # The stop gate judges ActiveState and SubState as a pair. Only
    # inactive/failed with a non-transitional SubState may continue; a failed
    # stop with anything else must abort with every file still in place.
    stop_gate_continue() { # NAME ACTIVE SUB
        base_env
        export FAKE_STOP_RC=1 FAKE_ACTIVE_STATE="$2" FAKE_SUB_STATE="$3"
        new_case "$1"; run_ucase "$1"
        if [ "$(case_rc)" -eq 0 ] &&
            grep -q "the unit is $2/$3; continuing" "$CASE_DIR/result/err" &&
            tree_gone /opt/proxy-relay/xray &&
            tree_gone /etc/systemd/system/proxy-relay.service; then
            fault_ok "a failed stop with ActiveState=$2 SubState=$3 continues and removes the files"
        else
            fault_bad "stop gate $1: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
        fi
    }
    stop_gate_abort() { # NAME ACTIVE SUB PATTERN
        base_env
        export FAKE_STOP_RC=1 FAKE_ACTIVE_STATE="$2" FAKE_SUB_STATE="$3"
        new_case "$1"; run_ucase "$1"
        if [ "$(case_rc)" -eq 1 ] &&
            grep -q "$4" "$CASE_DIR/result/err" &&
            grep -q "ActiveState=$2 SubState=$3" "$CASE_DIR/result/err" &&
            tree_path /opt/proxy-relay/xray &&
            tree_path /etc/proxy-relay/config.json &&
            tree_path /etc/systemd/system/proxy-relay.service &&
            grep -qx 'NFT present' "$CASE_DIR/result/tree"; then
            fault_ok "a failed stop with ActiveState=$2 SubState=$3 is refused with nothing deleted"
        else
            fault_bad "stop gate $1: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
        fi
    }
    stop_gate_continue un-stop-inactive inactive dead
    stop_gate_continue un-stop-failed failed failed
    stop_gate_abort un-stop-activating activating start 'still active after a failed stop'
    stop_gate_abort un-stop-deactivating deactivating stop-sigterm 'still active after a failed stop'
    stop_gate_abort un-stop-restarting failed auto-restart 'still transitioning'

    base_env
    export FAKE_DISABLE_RC=1
    new_case un-disable-fail; run_ucase un-disable-fail
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'systemctl disable failed' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/xray &&
        tree_path /etc/proxy-relay/config.json; then
        fault_ok 'a failing systemctl disable aborts before any deletion'
    else
        fault_bad "uninstall disable fail: rc=$(case_rc) err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_DAEMON_FAIL_N=1
    new_case un-reload-fail; run_ucase un-reload-fail
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'daemon-reload failed; nothing was removed' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/xray &&
        tree_path /etc/systemd/system/proxy-relay.service; then
        fault_ok 'a failing daemon-reload aborts before any deletion'
    else
        fault_bad "uninstall reload fail: rc=$(case_rc) err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export UN_TAMPER=1
    new_case un-tamper; run_ucase un-tamper
    if [ "$(case_rc)" -eq 3 ] &&
        grep -q 'content changed' "$CASE_DIR/result/err" &&
        grep -q '/opt/proxy-relay/config.template.json' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/config.template.json &&
        tree_gone /opt/proxy-relay/xray; then
        fault_ok 'a registered file changed after the install is kept and reported (exit 3)'
    else
        fault_bad "uninstall tampered file: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export UN_PURGE=1 UN_EXTRA_LOG=1
    new_case un-purge-keeps-unregistered; run_ucase un-purge-keeps-unregistered
    if [ "$(case_rc)" -eq 0 ] &&
        tree_gone /var/log/proxy-relay/error.log &&
        tree_path /var/log/proxy-relay/audit.log &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        grep -q '/var/log/proxy-relay/audit.log' "$CASE_DIR/result/err" &&
        grep -q '/var/log/proxy-relay (not empty)' "$CASE_DIR/result/err"; then
        fault_ok '--purge-logs removes only the registered log; an unregistered log keeps the directory in place'
    else
        fault_bad "uninstall purge with foreign log: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export UN_PURGE=1
    new_case un-purge-empty; run_ucase un-purge-empty
    if [ "$(case_rc)" -eq 0 ] &&
        tree_absent /var/log/proxy-relay &&
        tree_absent /opt/proxy-relay && tree_absent /etc/proxy-relay &&
        tree_path /var/lib/proxy-relay/managed.list; then
        fault_ok '--purge-logs removes the registered log and only then rmdirs the emptied log directory'
    else
        fault_bad "uninstall purge empty: rc=$(case_rc) tree=$(tr '\n' '|' < "$CASE_DIR/result/tree") err=$(head -n 6 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    # ---- account ownership: only accounts this package created are removed --
    # Here the real installer and the real uninstaller run back to back in the
    # same mount namespace, against a seeded or an empty account database. The
    # verdict is read from /etc/passwd and /etc/group themselves. The record
    # line carries the identity, not just the state:
    #   type:name:state:install-id=HEX32[:uid=N]:gid=N
    acct_line_re() { # STATE [uid] gid  -> ERE for a user or group record line
        if [ "$#" -eq 3 ]; then
            printf '^user:proxy-relay:%s:install-id=[0-9a-f]{32}:uid=%s:gid=%s$' "$1" "$2" "$3"
        else
            printf '^group:proxy-relay:%s:install-id=[0-9a-f]{32}:gid=%s$' "$1" "$2"
        fi
    }

    base_env
    export ACCT_PREEXIST=1 ACCT_UNINSTALL=1
    new_case un-account-reused; run_case un-account-reused
    if [ "$(cat "$CASE_DIR/result/un.rc")" -eq 0 ] &&
        grep -Eq "$(acct_line_re reused 991 991)" "$CASE_DIR/result/accounts" &&
        grep -Eq "$(acct_line_re reused 991)" "$CASE_DIR/result/accounts" &&
        grep -q '^passwd:proxy-relay:' "$CASE_DIR/result/acct.pre" &&
        grep -qx 'passwd:proxy-relay:x:991:991::/nonexistent:/usr/sbin/nologin' "$CASE_DIR/result/acct.post" &&
        grep -qx 'group:proxy-relay:x:991:' "$CASE_DIR/result/acct.post" &&
        grep -qF 'keeping user proxy-relay (it existed before the installation; recorded as reused)' "$CASE_DIR/result/un.err" &&
        grep -qF 'keeping group proxy-relay (it existed before the installation; recorded as reused)' "$CASE_DIR/result/un.err"; then
        fault_ok 'accounts that pre-dated the install are recorded as reused and survive uninstall --purge-logs'
    else
        fault_bad "account reused: rc=$(cat "$CASE_DIR/result/un.rc" 2>/dev/null) acct=$(tr '\n' '|' < "$CASE_DIR/result/accounts" 2>/dev/null) post=$(tr '\n' '|' < "$CASE_DIR/result/acct.post" 2>/dev/null) err=$(head -n 6 "$CASE_DIR/result/un.err" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export ACCT_UNINSTALL=1
    new_case un-account-created; run_case un-account-created
    if [ "$(cat "$CASE_DIR/result/un.rc")" -eq 0 ] &&
        grep -Eq "$(acct_line_re created 990 990)" "$CASE_DIR/result/accounts" &&
        grep -Eq "$(acct_line_re created 990)" "$CASE_DIR/result/accounts" &&
        grep -q '^passwd:proxy-relay:' "$CASE_DIR/result/acct.pre" &&
        [ ! -s "$CASE_DIR/result/acct.post" ] &&
        grep -Eq "$(acct_line_re deleted 990 990)" "$CASE_DIR/result/accounts.post-uninstall" &&
        grep -Eq "$(acct_line_re deleted 990)" "$CASE_DIR/result/accounts.post-uninstall" &&
        grep -qF 'removed user proxy-relay (created by this installation)' "$CASE_DIR/result/un.out"; then
        fault_ok 'accounts the install created are recorded as created, removed by uninstall --purge-logs, and the record becomes deleted with the uid/gid kept'
    else
        fault_bad "account created: rc=$(cat "$CASE_DIR/result/un.rc" 2>/dev/null) acct=$(tr '\n' '|' < "$CASE_DIR/result/accounts" 2>/dev/null) after=$(tr '\n' '|' < "$CASE_DIR/result/accounts.post-uninstall" 2>/dev/null) post=$(tr '\n' '|' < "$CASE_DIR/result/acct.post" 2>/dev/null) err=$(head -n 6 "$CASE_DIR/result/un.err" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export ACCT_UNINSTALL=1 ACCT_DROP_RECORD=1
    new_case un-account-no-record; run_case un-account-no-record
    if [ "$(cat "$CASE_DIR/result/un.rc")" -eq 0 ] &&
        grep -q '^passwd:proxy-relay:' "$CASE_DIR/result/acct.post" &&
        grep -q '^group:proxy-relay:' "$CASE_DIR/result/acct.post" &&
        grep -qF 'no ownership record for it in /var/lib/proxy-relay/accounts' "$CASE_DIR/result/un.err"; then
        fault_ok 'without an account record nothing is removed: both accounts are kept and reported'
    else
        fault_bad "account no record: rc=$(cat "$CASE_DIR/result/un.rc" 2>/dev/null) post=$(tr '\n' '|' < "$CASE_DIR/result/acct.post" 2>/dev/null) err=$(head -n 6 "$CASE_DIR/result/un.err" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export ACCT_UNINSTALL=1 ACCT_REINSTALL=1
    new_case un-account-reinstall; run_case un-account-reinstall
    if [ "$(cat "$CASE_DIR/result/rc2")" -eq 0 ] &&
        [ "$(cat "$CASE_DIR/result/un.rc")" -eq 0 ] &&
        grep -Eq "$(acct_line_re created 990 990)" "$CASE_DIR/result/accounts" &&
        grep -Eq "$(acct_line_re created 990)" "$CASE_DIR/result/accounts" &&
        [ ! -s "$CASE_DIR/result/acct.post" ] &&
        grep -qF 'removed user proxy-relay (created by this installation)' "$CASE_DIR/result/un.out"; then
        fault_ok 'a re-install keeps the created ownership of an account it made (same uid:gid and install-id), so uninstall still removes it'
    else
        fault_bad "account reinstall: rc2=$(cat "$CASE_DIR/result/rc2" 2>/dev/null) rc=$(cat "$CASE_DIR/result/un.rc" 2>/dev/null) acct=$(tr '\n' '|' < "$CASE_DIR/result/accounts" 2>/dev/null) post=$(tr '\n' '|' < "$CASE_DIR/result/acct.post" 2>/dev/null) err=$(head -n 6 "$CASE_DIR/result/un.err" 2>/dev/null | tr '\n' '|')"
    fi

    # The real sequence: install -> --purge-logs removes the account and marks
    # the record `deleted` -> the same name is re-created from outside with a
    # different uid -> install again -> --purge-logs must keep it and say why.
    base_env
    export ACCT_EXTERNAL_REBUILD=1
    new_case seq-account-external-rebuild; run_case seq-account-external-rebuild
    if [ "$(cat "$CASE_DIR/result/un.1.rc")" -eq 0 ] &&
        [ ! -s "$CASE_DIR/result/acct.purge1" ] &&
        grep -Eq "$(acct_line_re deleted 990 990)" "$CASE_DIR/result/accounts.purge1" &&
        [ "$(cat "$CASE_DIR/result/seq.rc2")" -eq 0 ] &&
        grep -Eq "$(acct_line_re reused 987 987)" "$CASE_DIR/result/accounts.install2" &&
        grep -Eq "$(acct_line_re reused 987)" "$CASE_DIR/result/accounts.install2" &&
        [ "$(cat "$CASE_DIR/result/un.2.rc")" -eq 0 ] &&
        grep -qx 'passwd:proxy-relay:x:987:987::/nonexistent:/usr/sbin/nologin' "$CASE_DIR/result/acct.purge2" &&
        grep -qx 'group:proxy-relay:x:987:' "$CASE_DIR/result/acct.purge2" &&
        grep -qF 'keeping user proxy-relay (it existed before the installation; recorded as reused)' "$CASE_DIR/result/un.2.err" &&
        grep -qF 'keeping group proxy-relay (it existed before the installation; recorded as reused)' "$CASE_DIR/result/un.2.err"; then
        fault_ok 'an account re-created from outside after a purge is recorded as reused and survives the next purge --purge-logs'
    else
        fault_bad "external rebuild: un1=$(cat "$CASE_DIR/result/un.1.rc" 2>/dev/null) rc2=$(cat "$CASE_DIR/result/seq.rc2" 2>/dev/null) un2=$(cat "$CASE_DIR/result/un.2.rc" 2>/dev/null) acct1=$(tr '\n' '|' < "$CASE_DIR/result/acct.purge1" 2>/dev/null) re=$(tr '\n' '|' < "$CASE_DIR/result/accounts.purge1" 2>/dev/null) rec2=$(tr '\n' '|' < "$CASE_DIR/result/accounts.install2" 2>/dev/null) post2=$(tr '\n' '|' < "$CASE_DIR/result/acct.purge2" 2>/dev/null) err2=$(head -n 8 "$CASE_DIR/result/un.2.err" 2>/dev/null | tr '\n' '|')"
    fi

    # The unremarkable sequence: created account deleted, record `deleted`, a
    # fresh install makes its own account (`created`, new uid), and the next
    # purge removes that one too.
    base_env
    export ACCT_REBUILD_NORMAL=1
    new_case seq-account-rebuild; run_case seq-account-rebuild
    if [ "$(cat "$CASE_DIR/result/un.1.rc")" -eq 0 ] &&
        [ ! -s "$CASE_DIR/result/acct.purge1" ] &&
        grep -Eq "$(acct_line_re deleted 990 990)" "$CASE_DIR/result/accounts.purge1" &&
        [ "$(cat "$CASE_DIR/result/seq.rc2")" -eq 0 ] &&
        grep -Eq "$(acct_line_re created 990 990)" "$CASE_DIR/result/accounts.install2" &&
        [ "$(cat "$CASE_DIR/result/un.2.rc")" -eq 0 ] &&
        [ ! -s "$CASE_DIR/result/acct.purge2" ] &&
        grep -qF 'removed user proxy-relay (created by this installation)' "$CASE_DIR/result/un.2.out" &&
        grep -Eq "$(acct_line_re deleted 990 990)" "$CASE_DIR/result/accounts.purge2"; then
        fault_ok 'a fresh account made after a purge is recorded as created again and removed by the next purge --purge-logs'
    else
        fault_bad "rebuild: un1=$(cat "$CASE_DIR/result/un.1.rc" 2>/dev/null) rc2=$(cat "$CASE_DIR/result/seq.rc2" 2>/dev/null) un2=$(cat "$CASE_DIR/result/un.2.rc" 2>/dev/null) rec1=$(tr '\n' '|' < "$CASE_DIR/result/accounts.purge1" 2>/dev/null) rec2=$(tr '\n' '|' < "$CASE_DIR/result/accounts.install2" 2>/dev/null) post2=$(tr '\n' '|' < "$CASE_DIR/result/acct.purge2" 2>/dev/null) err2=$(head -n 8 "$CASE_DIR/result/un.2.err" 2>/dev/null | tr '\n' '|')"
    fi

    # The record against a live account whose uid/gid changed: the record is
    # stale, the account is not provably ours, so nothing is removed.
    base_env
    export ACCT_UNINSTALL=1 ACCT_TAMPER_IDENTITY=1
    new_case un-account-identity-changed; run_case un-account-identity-changed
    if [ "$(cat "$CASE_DIR/result/un.rc")" -eq 0 ] &&
        grep -qx 'passwd:proxy-relay:x:987:987::/nonexistent:/usr/sbin/nologin' "$CASE_DIR/result/acct.post" &&
        grep -qx 'group:proxy-relay:x:987:' "$CASE_DIR/result/acct.post" &&
        grep -qF 'live uid:gid 987:987 differs from the recorded 990:990' "$CASE_DIR/result/un.err" &&
        grep -qF 'live gid 987 differs from the recorded 990' "$CASE_DIR/result/un.err" &&
        grep -Eq "$(acct_line_re created 990 990)" "$CASE_DIR/result/accounts.post-uninstall"; then
        fault_ok 'a record whose uid/gid no longer matches the live account is kept, not acted on, and reported'
    else
        fault_bad "identity changed: rc=$(cat "$CASE_DIR/result/un.rc" 2>/dev/null) post=$(tr '\n' '|' < "$CASE_DIR/result/acct.post" 2>/dev/null) rec=$(tr '\n' '|' < "$CASE_DIR/result/accounts.post-uninstall" 2>/dev/null) err=$(head -n 8 "$CASE_DIR/result/un.err" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export UN_MANAGED=no
    new_case un-no-inventory; run_ucase un-no-inventory
    if [ "$(case_rc)" -eq 1 ] &&
        grep -q 'no managed inventory' "$CASE_DIR/result/err" &&
        tree_path /opt/proxy-relay/xray &&
        tree_path /etc/proxy-relay/config.json &&
        tree_path /etc/systemd/system/proxy-relay.service; then
        fault_ok 'without a managed inventory nothing is deleted and the run is refused'
    else
        fault_bad "uninstall without inventory: rc=$(case_rc) err=$(head -n 4 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    base_env
    export UN_INSTALLED=0 UN_MANAGED=no UN_SEED_NFT=0
    new_case un-nothing; run_ucase un-nothing
    if [ "$(case_rc)" -eq 0 ] &&
        grep -qx 'uninstall: proxy-relay is not installed (nothing to remove)' "$CASE_DIR/result/out"; then
        fault_ok 'a host without a relay installation reports that there is nothing to remove'
    else
        fault_bad "uninstall not installed: rc=$(case_rc) $(head -n 3 "$CASE_DIR/result/out" | tr '\n' '|') $(head -n 3 "$CASE_DIR/result/err" | tr '\n' '|')"
    fi

    [ "$fault_fail" -eq 0 ] || {
        printf '%s\n' 'relay package: fault-injection checks failed' >&2
        exit 1
    }
else
    printf '%s\n' 'skip: fault injection needs root and mount namespaces'
fi

printf '%s\n' 'relay package: all checks passed'
