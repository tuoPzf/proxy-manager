#!/bin/sh
# Offline checks for the egress package. Run from anywhere:
#
#   sh tests/run_egress_tests.sh
#
# 1. every shipped shell script parses under /bin/sh;
# 2. the template and the schema are valid JSON and the schema states the
#    method/port/password rules the installer enforces;
# 3. the renderer (sourced and as a standalone script) produces the documented
#    policy: loopback SOCKS inbound, relay outbound for 443, agent outbound for
#    every other port; Xray accepts the result; the rendered file is 0600 and
#    the key never appears on the jq command line;
# 4. fault injection (root + mount namespaces): the real installer runs
#    against disposable fake binaries with tmpfs over /etc, /opt, /var/log and
#    /var/lib. Fakes are PATH-only; the host's /etc, /opt, /var and the real
#    service are never touched. Cases cover every documented refusal, a
#    successful install (unit written, `systemctl enable --now` called), a
#    failed start (compensation, exit 3), --no-start, --dry-run, an existing
#    config restored after a rollback, uninstall (backups kept) and status.sh.
#
# The test key is a placeholder: 32 zero bytes, base64. The test host is from
# the TEST-NET-2 documentation range. No real address or key is used.
set -eu

pkg=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd)
cd "$pkg"

ok=0
fail=0
pass() { printf 'ok: %s\n' "$1"; ok=$((ok + 1)); }
no() { printf 'FAIL: %s: %s\n' "$1" "${2:-}" >&2; fail=$((fail + 1)); }
finish() {
    if [ "$fail" -ne 0 ]; then
        printf '%s\n' 'egress package: checks failed' >&2
        exit 1
    fi
    printf 'egress package: %d checks passed\n' "$ok"
    exit 0
}

# ---- 1. syntax ------------------------------------------------------------
for s in install.sh uninstall.sh status.sh lib/render.sh tests/run_egress_tests.sh; do
    if sh -n "$s"; then
        pass "syntax: $s"
    else
        no "syntax: $s"
    fi
done

# ---- 1b. the documented rollback must restore the whole set ----------------
# Regression guard for the upgrade rollback: managed.list decides what
# uninstall.sh may delete, so it must be part of the restore set; the unit must
# come back with its backed-up attributes instead of a hard-coded 0644.
if grep -qF 'cp -a "$bk/root/var/lib/proxy-egress/managed.list" "$stage_list"' docs/INSTALL.md &&
    grep -qF 'mv "$stage_list" /var/lib/proxy-egress/managed.list' docs/INSTALL.md &&
    grep -qF 'managed-list.state' docs/INSTALL.md &&
    grep -qF 'cp -a "$bk/root/etc/systemd/system/proxy-egress.service" "$stage_unit"' docs/INSTALL.md &&
    ! grep -qF 'chmod 0644 /etc/systemd/system/proxy-egress.service' docs/INSTALL.md; then
    pass 'INSTALL.md restores managed.list (or records its absence) and keeps the unit attributes'
else
    no 'INSTALL.md rollback set' 'managed.list / unit attributes missing from the documented restore'
fi

# ---- 1c. the upgrade runbook is a checklist, not a turnkey script ---------
# The backup and the restore snippets must fail fast, must not fold the live
# log/transaction-backup trees into the hash check (a single log write would
# make the check fail and invite a destructive "restore again"), and must
# replace directories by moving the current one aside instead of rm -rf.
if [ "$(grep -c '^set -eu$' docs/INSTALL.md)" -ge 2 ]; then
    pass 'INSTALL.md: both the backup and the restore snippet start with set -eu'
else
    no 'INSTALL.md: fail-fast snippets' 'expected at least two "set -eu" lines'
fi
if ! grep -q 'stat_paths' docs/INSTALL.md &&
    ! grep -nE '(/var/log/proxy-egress|backups).*(sha256sum|-type f)|(sha256sum|-type f).*(/var/log/proxy-egress|backups)' \
        docs/INSTALL.md >/dev/null; then
    pass 'INSTALL.md: the log and transaction-backup trees are never hashed recursively'
else
    no 'INSTALL.md: recursive hash of logs/backups' \
        "$(grep -nE 'stat_paths|(/var/log/proxy-egress|backups).*(sha256sum|-type f)' docs/INSTALL.md | head -n 2 | tr '\n' '|')"
fi
if grep -qF '只记目录本身属性' docs/INSTALL.md &&
    grep -qF 'cmp_tree' docs/INSTALL.md; then
    pass 'INSTALL.md: dynamic directories keep attributes only; the restore stages and compares a copy first'
else
    no 'INSTALL.md: two-manifest split' 'dynamic-directory attributes or the staged copy check is missing'
fi
if grep -qF '.rollback.' docs/INSTALL.md &&
    grep -qF 'mv "$stage_opt" /opt/proxy-egress' docs/INSTALL.md &&
    ! grep -qE 'rm -rf[[:space:]]+(/|"\$)' docs/INSTALL.md &&
    ! grep -qF 'cp -a "$bk/opt" /opt/proxy-egress' docs/INSTALL.md; then
    pass 'INSTALL.md: the restore moves the live tree to .rollback.<ts> instead of rm -rf + cp -a'
else
    no 'INSTALL.md: controlled replace' 'rm -rf + cp -a is still documented, or .rollback.<ts> is missing'
fi
if [ "$(grep -c '|| die' docs/INSTALL.md)" -ge 20 ] &&
    grep -qF '不要停服、不要安装' docs/INSTALL.md; then
    pass 'INSTALL.md: every backup step checks its status and a failed check forbids stopping the service'
else
    no 'INSTALL.md: backup rc checks' \
        "|| die lines: $(grep -c '|| die' docs/INSTALL.md), stop-forbidden hint missing"
fi
if ! grep -q 'rm -rf' docs/INSTALL.md &&
    ! grep -q '的原名' docs/INSTALL.md; then
    pass 'INSTALL.md: the recovery section never uses rm -rf and no longer says "mv back to .rollback.<ts>"'
else
    no 'INSTALL.md: recovery direction' 'rm -rf or the reversed "mv back to .rollback.<ts>" wording is still present'
fi
if grep -qF 'present' docs/INSTALL.md &&
    grep -qF 'absent' docs/INSTALL.md &&
    grep -qF 'rollback2' docs/INSTALL.md &&
    grep -qF 'state-table' docs/INSTALL.md; then
    pass 'INSTALL.md: recovery inventories present/absent/rollback2 into a state table before moving anything'
else
    no 'INSTALL.md: state table' 'present/absent/rollback2/state-table inventory is missing'
fi
if grep -qF '立即停止' docs/INSTALL.md &&
    grep -qF '人工判断' docs/INSTALL.md &&
    grep -qF '不删任何东西' docs/INSTALL.md; then
    pass 'INSTALL.md: an unclassifiable object stops the recovery and is left for manual judgement'
else
    no 'INSTALL.md: stop on unknown' 'the stop/manual-judgement clause is missing'
fi
if grep -qF 'socks5h://127.0.0.1' docs/INSTALL.md &&
    grep -qF 'api.ipify.org' docs/INSTALL.md &&
    grep -qF '不证明出口 IP' docs/INSTALL.md; then
    pass 'INSTALL.md: status.sh 0 is scoped and the restore adds an independent egress check'
else
    no 'INSTALL.md: independent egress check' 'the status.sh scope note or the independent curl check is missing'
fi

# ---- 1d. the post-restore acceptance compares instead of guessing ---------
# An exit IP that is only printed (or merely non-empty) proves nothing; the
# documented check must compare against an operator-supplied value and die.
if grep -qF 'expected_exit_ip=REPLACE_WITH_EXPECTED_EXIT_IP' docs/INSTALL.md &&
    grep -qF '[ "$got" = "$expected_exit_ip" ]' docs/INSTALL.md &&
    grep -qF 'die "exit IP $got != expected $expected_exit_ip"' docs/INSTALL.md; then
    pass 'INSTALL.md: the restore compares the exit IP with the expected value and dies on a mismatch'
else
    no 'INSTALL.md: exit IP comparison' 'expected_exit_ip or the explicit mismatch die is missing'
fi

# The subscription check must fetch a real source through the restored proxy,
# never a second ipify probe; the URL travels via a 0600 --config file.
if [ "$(grep -c 'api.ipify.org' docs/INSTALL.md)" -le 1 ] &&
    grep -qF 'sources_dir=' docs/INSTALL.md &&
    grep -qF -- '--config "$cfg"' docs/INSTALL.md &&
    grep -qF 'chmod 0600 "$cfg" "$res"' docs/INSTALL.md &&
    grep -qF '%{http_code} %{size_download}' docs/INSTALL.md; then
    pass 'INSTALL.md: the subscription check is a real 200/size>0 fetch with a 0600 config, not a second ipify call'
else
    no 'INSTALL.md: subscription fetch' 'real source fetch / 0600 config / http_code+size is missing, or ipify is still probed twice'
fi

# new-sums must be derived from the installer's planned manifest, not from the
# live managed.list (it is published only after every file is committed, so on a
# failure before publication it still describes the previous install) and not
# from a three-field MANIFEST whose paths can never match the absolute-path
# lookup.
if grep -qF "awk -F'\t'" docs/INSTALL.md &&
    grep -qF '"$bk/new-manifest" > "$bk/new-sums"' docs/INSTALL.md &&
    grep -qF '[ -s "$bk/new-manifest" ]' docs/INSTALL.md &&
    grep -qF '[ -s "$new_sums" ]' docs/INSTALL.md; then
    pass 'INSTALL.md: new-sums is converted from $bk/new-manifest and a missing plan stops the restore'
else
    no 'INSTALL.md: new-sums source' 'the new-manifest -> new-sums conversion or its required-table guard is missing'
fi

# The old runbook told operators to drop the three-field MANIFEST into new-sums;
# that table can never match the absolute-path lookup, so it must be gone.
if ! grep -qF 'MANIFEST.sha256 到 $bk/new-sums' docs/INSTALL.md &&
    ! grep -qF 'MANIFEST.sha256 > "$bk/new-sums"' docs/INSTALL.md &&
    ! grep -qF 'managed.list > "$bk/new-sums"' docs/INSTALL.md &&
    grep -qF 'new-sums 由它转换而来' docs/INSTALL.md; then
    pass 'INSTALL.md: new-sums no longer comes from the three-field MANIFEST or the live managed.list'
else
    no 'INSTALL.md: stale MANIFEST instruction' 'the MANIFEST/live-list -> new-sums wording is still documented'
fi

# The inventory must walk the whole managed trees so a stray file or a
# rollback copy cannot slip past; anything outside both hash lists is extra.
if grep -qF 'find /opt/proxy-egress ! -type d' docs/INSTALL.md &&
    grep -qF 'find /etc/proxy-egress ! -type d' docs/INSTALL.md &&
    grep -qF 'not in old or new hash list' docs/INSTALL.md &&
    grep -qF 'extra' docs/INSTALL.md &&
    grep -qF 'die "an object is neither old nor new' docs/INSTALL.md; then
    pass 'INSTALL.md: the state table covers the whole trees, marks unknown objects extra, and stops'
else
    no 'INSTALL.md: whole-tree inventory' 'the tree walk, the extra marking or the stop-on-unknown die is missing'
fi

# Regression: the whole-set restore must not put managed.list into the
# old/new state table. The new hash table is derived from that very file, so
# the list is never in it and the table would always print `neither` and stop.
# Restore of the list is driven by managed-list.state; the table only covers
# the objects the list names and the known package trees.
if grep -qF '$2 != "/var/lib/proxy-egress/managed.list"' docs/INSTALL.md &&
    ! grep -qF "printf '%s\n' /var/lib/proxy-egress/managed.list" docs/INSTALL.md &&
    grep -qF '清单文件本身不进状态表' docs/INSTALL.md &&
    grep -qF 'managed-list.state' docs/INSTALL.md; then
    pass 'INSTALL.md: managed.list is restored from managed-list.state and kept out of the old/new state table'
else
    no 'INSTALL.md: managed.list self-hash paradox' \
        'the list is still inventoried for old/new hashes, or the managed-list.state rule is missing'
fi

# The rendered config has the same problem: after a key rotation its old hash
# never matches and its new hash does not exist (dynamic rows carry none), so
# the table must classify it explicitly instead of printing `neither`.
if grep -qF 'present\tdynamic' docs/INSTALL.md &&
    grep -qF 'rendered at start; no old/new verdict' docs/INSTALL.md; then
    pass 'INSTALL.md: the rendered config is marked dynamic in the state table, not compared as old/new'
else
    no 'INSTALL.md: dynamic config in the state table' 'config.json is still classified by old/new hashes'
fi

# new-sums must carry only `file` rows: `dynamic` rows have no fixed digest,
# and a `$3` that is an owner would be compared as if it were a hash.
if grep -qF '$1 == "file" { print $3 "  " $4 }' docs/INSTALL.md &&
    ! grep -qF '$1 != "dir"' docs/INSTALL.md; then
    pass 'INSTALL.md: new-sums is built from file rows only (dynamic rows carry no digest)'
else
    no 'INSTALL.md: new-sums row filter' 'the conversion still includes non-file rows'
fi

# ---- 1d2. the manual rollback point and the installer plan are wired ------
# $bk is built by the operator in the backup step; new-manifest is only ever
# written inside the installer's transaction directory
# (/var/lib/proxy-egress/backups/<UTC>.<rand>). Without an explicit
# "locate this install" step the documented restore dies at
# [ -s "$bk/new-manifest" ] even though the plan exists. The step must name
# both paths, take the transaction from the install output (or the newest dir
# after a manual time check), copy the plan into $bk, compare it, and refuse to
# guess when the transaction cannot be identified.
if grep -qF '0a) 定位本次安装的事务目录' docs/INSTALL.md &&
    grep -qF 'backup:  /var/lib/proxy-egress/backups' docs/INSTALL.md &&
    grep -qF 'ls -1dt /var/lib/proxy-egress/backups/*/' docs/INSTALL.md &&
    grep -qF 'cp -p "$txn/new-manifest" "$bk/new-manifest"' docs/INSTALL.md &&
    grep -qF 'cmp -s "$txn/new-manifest" "$bk/new-manifest"' docs/INSTALL.md &&
    grep -qF 'no new-manifest in $txn' docs/INSTALL.md &&
    grep -qF '不可确认是哪次事务时不要猜' docs/INSTALL.md; then
    pass 'INSTALL.md: the restore locates this install transaction, copies its new-manifest into $bk and cmp-checks it'
else
    no 'INSTALL.md: transaction wiring' \
        'the transaction lookup, the $bk/new-manifest cp+cmp, or the no-guessing rule is missing'
fi
txn_cp_line=$(grep -nF 'cp -p "$txn/new-manifest" "$bk/new-manifest"' docs/INSTALL.md |
    cut -d: -f1 | head -n 1) || txn_cp_line=
txn_guard_line=$(grep -nF '[ -s "$bk/new-manifest" ]' docs/INSTALL.md |
    cut -d: -f1 | head -n 1) || txn_guard_line=
if [ -n "$txn_cp_line" ] && [ -n "$txn_guard_line" ] &&
    [ "$txn_cp_line" -lt "$txn_guard_line" ]; then
    pass 'INSTALL.md: the plan is copied into $bk before the state table requires it'
else
    no 'INSTALL.md: transaction ordering' \
        "cp line=${txn_cp_line:-missing} guard line=${txn_guard_line:-missing}"
fi

# A clean host has no /etc/proxy-egress/config.json to copy: the dynamic backup
# and its cmp must sit inside `run_set = present`. Both are checked inside the
# backup snippet only (the restore's 6b cmp runs after an old-set restore and is
# not part of this guard).
if grep -qF '首次安装不进入旧运行集恢复' docs/INSTALL.md &&
    grep -qF '不要执行下面的整集恢复' docs/INSTALL.md &&
    grep -qF 'previous run set: absent (first install)' docs/INSTALL.md &&
    awk '
        /^bk=\/root\/egress-upgrade-/ { inb = 1 }
        inb && /cp -p \/etc\/proxy-egress\/config\.json/ {
            cptotal++
            if (p1 ~ /run_set/ || p2 ~ /run_set/) cpok++
        }
        inb && /cmp -s/ && /config\.json/ && /\/etc\/proxy-egress\// {
            cmptotal++
            if (p1 ~ /run_set/ || p2 ~ /run_set/) cmpok++
        }
        inb && /backup verified/ { inb = 0 }
        inb && /REPLACE_ME/ { inb = 0 }
        { p2 = p1; p1 = $0 }
        END {
            exit (cptotal > 0 && cptotal == cpok && cmptotal > 0 && cmptotal == cmpok) ? 0 : 1
        }
    ' docs/INSTALL.md; then
    pass 'INSTALL.md: the dynamic config backup and its cmp run only when an old run set exists, and first install is its own branch'
else
    no 'INSTALL.md: first install branch' \
        'the old-set-only config backup guard or the explicit first-install rollback branch is missing'
fi

# ---- 1d3. new-sums is generated by a command, not described in a comment ---
# The runbook used to die at [ -s "$new_sums" ] on a fresh rollback point: the
# awk line only appeared as a comment and in the failure message. The command
# must be executable, must come after the plan is copied into $bk, and must run
# before the state-table inventory reads new-sums.
sum_gen_line=$(grep -n 'new-manifest" > "$bk/new-sums"' docs/INSTALL.md |
    cut -d: -f1 | head -n 1) || sum_gen_line=
sum_gen_text=$(sed -n "${sum_gen_line}p" docs/INSTALL.md 2>/dev/null || :)
sum_commented=$(grep -cE '^#[[:space:]]*awk.*new-manifest" > "\$bk/new-sums"' docs/INSTALL.md || :)
sum_inventory_line=$(grep -nF 'table=$bk/state-table.' docs/INSTALL.md |
    cut -d: -f1 | head -n 1) || sum_inventory_line=
sum_guard_line=$(grep -nF "die 'new-sums is empty'" docs/INSTALL.md |
    cut -d: -f1 | head -n 1) || sum_guard_line=
if [ -n "$sum_gen_line" ] &&
    [ "${sum_commented:-1}" -eq 0 ] &&
    printf '%s\n' "$sum_gen_text" | grep -q 'awk' &&
    [ -n "$sum_guard_line" ] &&
    [ -n "$sum_inventory_line" ] &&
    [ "$sum_gen_line" -lt "$sum_guard_line" ] &&
    [ "$sum_gen_line" -lt "$sum_inventory_line" ] &&
    grep -qF 'new-sums has a malformed line' docs/INSTALL.md &&
    grep -qF '64 hex' docs/INSTALL.md; then
    pass 'INSTALL.md: new-sums is produced by an executable awk line before the inventory, and its rows are format-checked'
else
    no 'INSTALL.md: new-sums generation' \
        "gen line=${sum_gen_line:-missing} guard line=${sum_guard_line:-missing} commented=${sum_commented:-?} text=$(printf '%s' "$sum_gen_text" | cut -c1-40)"
fi

# ---- 1d4. the first-install rollback is driven by the transaction pre-state -
# new-manifest is a plan: it also lists /var/log/proxy-egress (which may
# pre-date the install) and it never lists the dynamic config or managed.list.
# The documented first-install branch must therefore judge each object by
# items/<label>.state (kind=none) plus attempted, and must cover the dynamic
# config, managed.list, the log directory and the enable state explicitly.
fi_region=$(awk '
    /^#### 首次安装分支$/ { on = 1; next }
    on && /^\*\*整集恢复/ { exit }
    on
' docs/INSTALL.md)
fi_missing=
for needle in '$txn/items' '.state' 'attempted' 'kind=none' 'dynamic' \
    'managed.list' '/var/log/proxy-egress' 'rmdir' '--check' \
    'systemctl disable' 'LoadState' '保留并转人工'; do
    printf '%s\n' "$fi_region" | grep -qF -- "$needle" || fi_missing="$fi_missing $needle"
done
if [ -z "$fi_missing" ] &&
    printf '%s\n' "$fi_region" | grep -qF 'items/<label>.state' &&
    printf '%s\n' "$fi_region" | grep -qF 'attempted'; then
    pass 'INSTALL.md: the first-install rollback judges ownership by items/*.state + attempted and covers dynamic/managed.list/log/enable'
else
    no 'INSTALL.md: first-install pre-state' "missing in the first-install branch:$fi_missing"
fi

# ---- 1d5. the plan alone is no longer the first-install ownership rule -----
if ! grep -qF '按 `new-manifest` 逐一删除' docs/INSTALL.md &&
    ! grep -qF '`new-manifest` 的 `file` 行与 `dir` 行列出的对象逐个删除' docs/INSTALL.md &&
    ! grep -qF '第 2 步的归属判据只有' docs/INSTALL.md &&
    grep -qF '不是“把 `new-manifest` 列出的对象删一遍”' docs/INSTALL.md &&
    grep -qF '是**计划**清单' docs/INSTALL.md; then
    pass 'INSTALL.md: no longer claims "delete every new-manifest row" is the first-install rollback basis'
else
    no 'INSTALL.md: plan-only first install' \
        'the plan is still documented as the only first-install ownership rule'
fi

# ---- 1e. the uninstall ownership rule for the rendered config -------------
# The old text promised a digest comparison for every managed file; the runtime
# rewrites config.json, so the documented rule must be the renderer's --check.
if grep -qF 'render.sh --check' docs/INSTALL.md &&
    grep -qF '正常卸载不需要 `--force`' docs/INSTALL.md &&
    grep -qF '保留并报告' docs/INSTALL.md; then
    pass 'INSTALL.md: the rendered config is proven by render.sh --check, not a fixed digest'
else
    no 'INSTALL.md: dynamic ownership rule' 'the --check rule or the keep-and-report clause is missing'
fi

# ---- 1f. config.json is a dynamic object, not part of the static hash list -
# ExecStartPre re-renders the file on every start, so requiring the old digest
# with `sha256sum -c` after the restore fails for every rotated key. The sums
# block must not include it; it is backed up as $bk/config.json, its restored
# copy is compared before the start, and a fresh render is the post-start
# verdict.
if ! awk '/^: > "\$bk\/sums"/ { on = 1 }
         /^# 6\) 静态运行集属性/ { on = 0 }
         on' docs/INSTALL.md | grep -q 'config.json' &&
    ! grep -qF 'sum_one "$bk/root/etc/proxy-egress/config.json"' docs/INSTALL.md &&
    grep -qF 'cp -p /etc/proxy-egress/config.json "$bk/config.json"' docs/INSTALL.md &&
    grep -qF 'cmp -s "$bk/config.json" /etc/proxy-egress/config.json' docs/INSTALL.md &&
    grep -qF 'sh /opt/proxy-egress/lib/render.sh --check /etc/proxy-egress/config.json ||' docs/INSTALL.md; then
    pass 'INSTALL.md: config.json is a dynamic object outside $bk/sums, compared with cmp before and --check after the start'
else
    no 'INSTALL.md: dynamic config in the backup' \
        'config.json is still hashed with the static set, or the cmp/--check restore steps are missing'
fi

if grep -qF '备份后密钥被轮换' docs/INSTALL.md &&
    grep -qF '不是回滚失败' docs/INSTALL.md; then
    pass 'INSTALL.md: a rotated key after the backup is documented as expected, not a failed restore'
else
    no 'INSTALL.md: rotation semantics' 'the rotated-key-after-backup paragraph is missing'
fi

# ---- 2. template and schema ----------------------------------------------
for f in config/egress.template.json schema/egress.schema.json; do
    if jq -e . "$f" >/dev/null 2>&1; then
        pass "valid JSON: $f"
    else
        no "valid JSON: $f"
    fi
done

schema=schema/egress.schema.json
required=$(jq -r '.required | sort | join(",")' "$schema" 2>/dev/null || :)
if [ "$required" = 'host,method,password,port' ]; then
    pass 'schema: requires host, port, method and password'
else
    no 'schema: required list' "got $required"
fi
if [ "$(jq -r '.properties.method.const' "$schema")" = '2022-blake3-aes-256-gcm' ]; then
    pass 'schema: method is pinned to 2022-blake3-aes-256-gcm'
else
    no 'schema: method const'
fi
pattern=$(jq -r '.properties.password.pattern' "$schema")
if printf '%s\n' 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' | grep -Eq "$pattern" &&
    ! printf '%s\n' 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' | grep -Eq "$pattern"; then
    pass 'schema: the password pattern accepts 44 base64 characters and rejects 43'
else
    no 'schema: password pattern' "pattern=$pattern"
fi
if [ "$(jq -r '.properties.port.minimum' "$schema")" = 1 ] &&
    [ "$(jq -r '.properties.port.maximum' "$schema")" = 65535 ]; then
    pass 'schema: port is bounded to 1..65535'
else
    no 'schema: port bounds'
fi

# ---- 3. renderer ----------------------------------------------------------
case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) printf 'skip: unsupported architecture %s\n' "$(uname -m)"; exit 0 ;;
esac
if [ -x "$pkg/vendor/egress/$arch/xray" ]; then
    vendor_xray=$pkg/vendor/egress/$arch/xray
elif [ -x "$pkg/../../vendor/linux/$arch/xray" ]; then
    vendor_xray=$pkg/../../vendor/linux/$arch/xray
else
    printf 'missing Xray binary: neither vendor/egress/%s/xray nor ../../vendor/linux/%s/xray\n' \
        "$arch" "$arch" >&2
    exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/proxy-egress-test.XXXXXX")
trap '[ -n "${EGRESS_TEST_KEEP:-}" ] || rm -rf "$tmp"' EXIT HUP INT TERM
umask 077

test_key='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
mkdir -p "$tmp/ctl"
cat > "$tmp/ctl/ok.json" <<EOF
{"relay":{"profiles":{"relay":{"host":"198.51.100.10","port":18443,
 "protocol":"shadowsocks","method":"2022-blake3-aes-256-gcm",
 "password":"$test_key","network":"tcp"}}}}
EOF
cat > "$tmp/ctl/noprofile.json" <<EOF
{"relay":{"profiles":{"other":{"host":"198.51.100.11","port":18443,
 "method":"2022-blake3-aes-256-gcm","password":"$test_key"}}}}
EOF
cat > "$tmp/ctl/badmethod.json" <<EOF
{"relay":{"profiles":{"relay":{"host":"198.51.100.10","port":18443,
 "method":"aes-256-gcm","password":"$test_key"}}}}
EOF
cat > "$tmp/ctl/shortpw.json" <<EOF
{"relay":{"profiles":{"relay":{"host":"198.51.100.10","port":18443,
 "method":"2022-blake3-aes-256-gcm","password":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}}}}
EOF

# 44 characters, but not base64: length alone must not be accepted.
cat > "$tmp/ctl/nonb64.json" <<EOF
{"relay":{"profiles":{"relay":{"host":"198.51.100.10","port":18443,
  "method":"2022-blake3-aes-256-gcm","password":"============================================"}}}}
EOF

. "$pkg/lib/render.sh"

render_case() { # LABEL CTL RC
    if egress_render_config "$pkg/config/egress.template.json" "$2" relay 20808 \
        127.0.0.1 10808 "$tmp/error.log" >"$tmp/render-$1.json" 2>"$tmp/render-$1.err"; then
        rc=0
    else
        rc=$?
    fi
    [ "$rc" -eq "$3" ] || no "render $1" "rc=$rc $(head -n 1 "$tmp/render-$1.err")"
}
render_case ok "$tmp/ctl/ok.json" 0
render_case noprofile "$tmp/ctl/noprofile.json" 5
render_case badmethod "$tmp/ctl/badmethod.json" 5
render_case shortpw "$tmp/ctl/shortpw.json" 5
render_case nonb64 "$tmp/ctl/nonb64.json" 5
if [ "$(jq -r '.outbounds[0].tag + " " + .outbounds[0].settings.servers[0].address' "$tmp/render-ok.json" 2>/dev/null)" = 'relay 198.51.100.10' ]; then
    pass 'renderer: the relay outbound is built from the named profile'
else
    no 'renderer: relay outbound'
fi
if jq -e '.inbounds[0].listen == "127.0.0.1" and .inbounds[0].protocol == "socks"
          and .inbounds[0].settings.udp == false
          and .outbounds[1].settings.servers[0].address == "127.0.0.1"
          and .outbounds[1].settings.servers[0].port == 10808
          and .routing.rules[0].outboundTag == "agent"' "$tmp/render-ok.json" >/dev/null 2>&1; then
    pass 'renderer: loopback SOCKS inbound and the 443/other-port split'
else
    no 'renderer: policy shape'
fi
if ! grep -Eq '@[A-Z_]+@' "$tmp/render-ok.json"; then
    pass 'renderer: no placeholder is left in the output'
else
    no 'renderer: placeholder left' "$(grep -Eo '@[A-Z_]+@' "$tmp/render-ok.json" | head -n 1)"
fi
if "$vendor_xray" run -test -c "$tmp/render-ok.json" >"$tmp/xray.log" 2>&1; then
    pass 'xray -test: rendered config accepted'
else
    no 'xray -test: rendered config' "$(head -n 2 "$tmp/xray.log" | tr '\n' '|')"
fi
if [ "$(jq -r '.relay.profiles.relay.password' "$tmp/ctl/ok.json")" = "$test_key" ] &&
    [ "$(jq -r '.outbounds[0].settings.servers[0].password' "$tmp/render-ok.json")" = "$test_key" ]; then
    pass 'renderer: the key is carried through unchanged'
else
    no 'renderer: key substitution'
fi

# The runtime path (the script itself) must write 0600 and must not put the key
# on the jq command line. A jq wrapper records every argument.
mkdir -p "$tmp/wrap" "$tmp/rt"
real_jq=$(command -v jq)
cat > "$tmp/wrap/jq" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "\$FAKE_JQ_ARGV"
exec "$real_jq" "\$@"
EOF
chmod 0755 "$tmp/wrap/jq"
if env PATH="$tmp/wrap:$PATH" FAKE_JQ_ARGV="$tmp/jq.argv" \
    PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/ok.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" \
    PROXY_EGRESS_XRAY="$vendor_xray" \
    PROXY_EGRESS_PROFILE=relay PROXY_EGRESS_PORT=20808 \
    PROXY_EGRESS_AGENT=127.0.0.1:10808 \
    sh "$pkg/lib/render.sh" >"$tmp/rt.out" 2>"$tmp/rt.err"; then
    if [ "$(stat -c '%a' "$tmp/rt/config.json")" = 600 ] &&
        grep -qF "$test_key" "$tmp/rt/config.json" &&
        [ -s "$tmp/jq.argv" ] &&
        ! grep -qF "$test_key" "$tmp/jq.argv"; then
        pass 'runtime renderer: config is 0600 and the key is never a command-line argument'
    else
        no 'runtime renderer: mode/argv' "mode=$(stat -c '%a' "$tmp/rt/config.json" 2>/dev/null) keys_in_argv=$(grep -cF "$test_key" "$tmp/jq.argv" 2>/dev/null || :)"
    fi
else
    no 'runtime renderer' "$(head -n 2 "$tmp/rt.err" | tr '\n' '|')"
fi
# A failed render must leave the previous config (bytes and mode) untouched.
before=$(sha256sum "$tmp/rt/config.json" | cut -d' ' -f1)
before_mode=$(stat -c '%a' "$tmp/rt/config.json")
if env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/noprofile.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" PROXY_EGRESS_PROFILE=relay \
    PROXY_EGRESS_XRAY="$vendor_xray" \
    sh "$pkg/lib/render.sh" >/dev/null 2>&1; then
    no 'runtime renderer: absent profile is refused'
elif [ "$(sha256sum "$tmp/rt/config.json" | cut -d' ' -f1)" = "$before" ] &&
    [ "$(stat -c '%a' "$tmp/rt/config.json")" = "$before_mode" ]; then
    pass 'runtime renderer: an absent profile fails without replacing the config'
else
    no 'runtime renderer: existing config preserved'
fi

# 44 chars but not base64: refused before the file is replaced.
if env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/nonb64.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" PROXY_EGRESS_PROFILE=relay \
    PROXY_EGRESS_XRAY="$vendor_xray" \
    sh "$pkg/lib/render.sh" >/dev/null 2>"$tmp/rt-nonb64.err"; then
    no 'runtime renderer: a 44-character non-base64 password is refused'
elif [ "$(sha256sum "$tmp/rt/config.json" | cut -d' ' -f1)" = "$before" ] &&
    [ "$(stat -c '%a' "$tmp/rt/config.json")" = "$before_mode" ] &&
    grep -q '44 base64 characters encoding 32 bytes' "$tmp/rt-nonb64.err"; then
    pass 'runtime renderer: a 44-character non-base64 password fails and leaves the old config intact'
else
    no 'runtime renderer: non-base64 password' "$(head -n 2 "$tmp/rt-nonb64.err" | tr '\n' '|')"
fi

# A symlinked destination directory is refused: the config carries the key.
mkdir -p "$tmp/rt-real"
ln -s "$tmp/rt-real" "$tmp/rt-link"
if env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/ok.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt-link/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" PROXY_EGRESS_PROFILE=relay \
    PROXY_EGRESS_XRAY="$vendor_xray" \
    sh "$pkg/lib/render.sh" >/dev/null 2>"$tmp/rt-link.err"; then
    no 'runtime renderer: a symlinked destination directory is refused'
elif [ ! -e "$tmp/rt-real/config.json" ] &&
    grep -q 'is a symbolic link' "$tmp/rt-link.err"; then
    pass 'runtime renderer: a symlinked destination directory is refused before writing'
else
    no 'runtime renderer: symlinked destination' "$(head -n 2 "$tmp/rt-link.err" | tr '\n' '|')"
fi

# A configuration the binary rejects must also leave the old file intact.
cat > "$tmp/fake-reject-xray" <<'EOF'
#!/bin/sh
printf '%s\n' 'fake xray: rejecting on purpose' >&2
exit 1
EOF
chmod 0755 "$tmp/fake-reject-xray"
if env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/ok.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" PROXY_EGRESS_PROFILE=relay \
    PROXY_EGRESS_XRAY="$tmp/fake-reject-xray" \
    sh "$pkg/lib/render.sh" >/dev/null 2>"$tmp/rt-xray.err"; then
    no 'runtime renderer: xray rejection is refused'
elif [ "$(sha256sum "$tmp/rt/config.json" | cut -d' ' -f1)" = "$before" ] &&
    [ "$(stat -c '%a' "$tmp/rt/config.json")" = "$before_mode" ] &&
    grep -q 'xray rejected' "$tmp/rt-xray.err"; then
    pass 'runtime renderer: an xray-rejected config fails and leaves the old config intact'
else
    no 'runtime renderer: xray rejection' "$(head -n 2 "$tmp/rt-xray.err" | tr '\n' '|')"
fi

# ... and a later valid render still replaces it atomically with 0600.
if env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$tmp/ctl/ok.json" \
    PROXY_EGRESS_CONFIG="$tmp/rt/config.json" \
    PROXY_EGRESS_LOG="$tmp/rt/error.log" PROXY_EGRESS_PROFILE=relay \
    PROXY_EGRESS_PORT=20809 PROXY_EGRESS_AGENT=127.0.0.1:10808 \
    PROXY_EGRESS_XRAY="$vendor_xray" \
    sh "$pkg/lib/render.sh" >/dev/null 2>&1; then
    if [ "$(stat -c '%a' "$tmp/rt/config.json")" = 600 ] &&
        [ "$(sha256sum "$tmp/rt/config.json" | cut -d' ' -f1)" != "$before" ] &&
        [ "$(jq -r '.inbounds[0].port' "$tmp/rt/config.json")" = 20809 ]; then
        pass 'runtime renderer: a later valid render replaces the config atomically at 0600'
    else
        no 'runtime renderer: replacement' "mode=$(stat -c '%a' "$tmp/rt/config.json" 2>/dev/null)"
    fi
else
    no 'runtime renderer: valid replacement'
fi

# ---- 3b. render.sh --check: the read-only ownership verdict ---------------
# uninstall.sh uses this to decide whether a `dynamic` object is still the
# renderer's product. It must pass for a fresh render (including after a key
# rotation, which is just another fresh render), fail for an operator edit, and
# write nothing.
mkdir -p "$tmp/chk"
rotated_key='BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
cat > "$tmp/ctl/rotated.json" <<EOF
{"relay":{"profiles":{"relay":{"host":"198.51.100.12","port":18443,
  "protocol":"shadowsocks","method":"2022-blake3-aes-256-gcm",
  "password":"$rotated_key","network":"tcp"}}}}
EOF
render_chk() { # CTL OUT PORT
    env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
        PROXY_MANAGER_CONFIG="$1" PROXY_EGRESS_CONFIG="$2" \
        PROXY_EGRESS_LOG="$tmp/chk/error.log" PROXY_EGRESS_PROFILE=relay \
        PROXY_EGRESS_PORT="$3" PROXY_EGRESS_AGENT=127.0.0.1:10808 \
        PROXY_EGRESS_XRAY="$vendor_xray" \
        sh "$pkg/lib/render.sh"
}
check_rc() { # FILE CTL
    env PROXY_EGRESS_TEMPLATE="$pkg/config/egress.template.json" \
        PROXY_MANAGER_CONFIG="$2" PROXY_EGRESS_PROFILE=relay \
        PROXY_EGRESS_PORT=20808 PROXY_EGRESS_AGENT=127.0.0.1:10808 \
        PROXY_EGRESS_LOG="$tmp/chk/error.log" \
        sh "$pkg/lib/render.sh" --check "$1" >/dev/null 2>"$tmp/chk/check.err"
}
if render_chk "$tmp/ctl/ok.json" "$tmp/chk/config.json" 20808 >/dev/null 2>&1 &&
    check_rc "$tmp/chk/config.json" "$tmp/ctl/ok.json"; then
    pass 'render.sh --check: a fresh render of the recorded inputs is recognised'
else
    no 'render --check: fresh render' "$(head -n 2 "$tmp/chk/check.err" 2>/dev/null | tr '\n' '|')"
fi

# Rotation: the config is re-rendered from the rotated controller file, exactly
# as the unit's ExecStartPre does on restart. --check against the current
# controller file must still pass, i.e. rotation is not an ownership loss.
if render_chk "$tmp/ctl/rotated.json" "$tmp/chk/config.json" 20808 >/dev/null 2>&1 &&
    grep -qF "$rotated_key" "$tmp/chk/config.json" &&
    check_rc "$tmp/chk/config.json" "$tmp/ctl/rotated.json"; then
    pass 'render.sh --check: a config re-rendered after a relay-key rotation is still recognised'
else
    no 'render --check: rotation' "$(head -n 2 "$tmp/chk/check.err" 2>/dev/null | tr '\n' '|')"
fi

# A passing check is read-only.
chk_before=$(sha256sum "$tmp/chk/config.json" | cut -d' ' -f1) || chk_before=
chk_mode_before=$(stat -c '%a' "$tmp/chk/config.json") || chk_mode_before=
check_rc "$tmp/chk/config.json" "$tmp/ctl/rotated.json" || :
if [ "$(sha256sum "$tmp/chk/config.json" | cut -d' ' -f1)" = "$chk_before" ] &&
    [ "$(stat -c '%a' "$tmp/chk/config.json")" = "$chk_mode_before" ]; then
    pass 'render.sh --check: the verdict does not write to the checked file'
else
    no 'render --check: read-only' 'the checked file changed'
fi

# An operator edit — even a single junk line — is not the renderer's product.
printf 'garbage-line\n' >> "$tmp/chk/config.json"
if check_rc "$tmp/chk/config.json" "$tmp/ctl/rotated.json"; then
    no 'render --check: an edited file is not recognised' 'check passed on a hand-edited config'
elif grep -q 'differs from a fresh render' "$tmp/chk/check.err"; then
    pass 'render.sh --check: an operator-edited file is refused with a readable reason'
else
    no 'render --check: edited file' "$(head -n 2 "$tmp/chk/check.err" | tr '\n' '|')"
fi

if check_rc "$tmp/chk/does-not-exist.json" "$tmp/ctl/rotated.json"; then
    no 'render --check: a missing file is refused' 'check passed on a missing file'
else
    pass 'render.sh --check: a missing file is refused'
fi

if check_rc "$tmp/chk/config.json" "$tmp/ctl/noprofile.json"; then
    no 'render --check: unrenderable inputs' 'check passed although the profile is absent'
else
    pass 'render.sh --check: inputs that cannot be rendered are refused, never guessed'
fi

# ---- 3c. render.sh --check compares bytes, not command-substitution text ---
# A trailing newline is part of the file. `want=$(render)` / `have=$(cat file)`
# strips it from both sides, so an edit that only adds or removes the final
# newline was accepted; uninstall.sh could then delete an operator-modified
# config. The verdict must be a byte comparison.
nl_base=$tmp/chk/nl.json
if render_chk "$tmp/ctl/ok.json" "$nl_base" 20808 >/dev/null 2>&1 &&
    cp -p "$nl_base" "$tmp/chk/nl.orig" 2>/dev/null; then
    printf '\n' >> "$nl_base"
    if check_rc "$nl_base" "$tmp/ctl/ok.json"; then
        no 'render --check: an added trailing newline is a mismatch' \
            'check accepted a file with one extra newline'
    elif grep -q 'differs from a fresh render' "$tmp/chk/check.err"; then
        pass 'render.sh --check: an added trailing newline is refused'
    else
        no 'render --check: added newline' "$(head -n 2 "$tmp/chk/check.err" | tr '\n' '|')"
    fi
    nl_size=$(wc -c < "$tmp/chk/nl.orig")
    if dd if="$tmp/chk/nl.orig" of="$nl_base" bs=1 count=$((nl_size - 1)) 2>/dev/null; then
        if check_rc "$nl_base" "$tmp/ctl/ok.json"; then
            no 'render --check: a removed trailing newline is a mismatch' \
                'check accepted a file without the final newline'
        elif grep -q 'differs from a fresh render' "$tmp/chk/check.err"; then
            pass 'render.sh --check: a removed trailing newline is refused'
        else
            no 'render --check: removed newline' "$(head -n 2 "$tmp/chk/check.err" | tr '\n' '|')"
        fi
    else
        no 'render --check: newline fixture' 'cannot strip the final byte'
    fi
    cp -p "$tmp/chk/nl.orig" "$nl_base"
    if check_rc "$nl_base" "$tmp/ctl/ok.json"; then
        pass 'render.sh --check: the identical bytes (final newline included) still match'
    else
        no 'render --check: identical bytes' "$(head -n 2 "$tmp/chk/check.err" | tr '\n' '|')"
    fi
else
    no 'render --check: newline fixture' 'cannot render the base config'
fi

# ---- package must not carry a real endpoint ------------------------------
# No production address is known to this package, so instead of a denylist of
# one IP it asserts a rule: every IPv4 literal in the runtime files is loopback
# or from a documentation range (RFC 5737). The provider name is refused too.
leaks=0
for f in install.sh uninstall.sh status.sh lib/render.sh \
         config/egress.template.json systemd/proxy-egress.service.in \
         schema/egress.schema.json docs/INSTALL.md VERSION; do
    for ip in $(grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' "$f" 2>/dev/null || :); do
        case $ip in
            127.0.0.1|0.0.0.0|192.0.2.*|198.51.100.*|203.0.113.*) ;;
            *) leaks=$((leaks + 1)); printf '  %s: %s\n' "$f" "$ip" >&2 ;;
        esac
    done
done
if grep -rqiF 'racknerd' install.sh uninstall.sh status.sh lib config systemd schema docs VERSION 2>/dev/null; then
    leaks=$((leaks + 1))
fi
if [ "$leaks" -eq 0 ]; then
    pass 'package: every IPv4 literal is loopback or documentation-range, no provider name'
else
    no 'package: real endpoint text present'
fi

# ---- 4. fault injection ---------------------------------------------------
if [ "$(id -u)" -eq 0 ] && command -v unshare >/dev/null 2>&1 &&
    unshare -m true 2>/dev/null; then
    fb=$tmp/fault
    mkdir -p "$fb/bin" "$fb/etc" "$fb/cases"

    # The package copy the installer runs from; the manifest is regenerated so
    # the fixture is self-consistent even without vendor/.
    make_pkg() { # DEST [broken]
        rm -rf "$1"
        mkdir -p "$1"
        (cd "$pkg" && find . -mindepth 1 -maxdepth 1 -exec cp -a {} "$1/" \;)
        mkdir -p "$1/vendor/egress/$arch"
        if [ "${2:-}" = broken ]; then
            printf '%s\n' '#!/bin/sh' 'printf "%s\n" "fake xray: failing on purpose" >&2' 'exit 1' \
                >"$1/vendor/egress/$arch/xray"
        else
            cp -p "$vendor_xray" "$1/vendor/egress/$arch/xray"
        fi
        chmod 0755 "$1/vendor/egress/$arch/xray"
        (
            cd "$1" || exit 1
            find . -type f ! -name MANIFEST.sha256 -print | sed 's|^\./||' | LC_ALL=C sort >"$tmp/.files"
            : >"$tmp/.manifest"
            while IFS= read -r rel; do
                sha256sum -- "$rel" | cut -d' ' -f1 >/dev/null 2>&1 || exit 1
                printf '%s %s %s\n' "$(sha256sum -- "$rel" | cut -d' ' -f1)" \
                    "$(stat -c '%a' -- "$rel")" "$rel" >>"$tmp/.manifest" || exit 1
            done <"$tmp/.files"
            cp "$tmp/.manifest" MANIFEST.sha256
        )
    }
    make_pkg "$fb/pkg"

    cat > "$fb/bin/ss" <<'FAKE_SS'
#!/bin/sh
if [ "${FAKE_SS_RC:-0}" -ne 0 ]; then
    printf '%s\n' 'ss: cannot open netlink socket: Permission denied' >&2
    exit "$FAKE_SS_RC"
fi
case " $* " in
    *" -lnt "*)
        printf '%s\n' 'State Recv-Q Send-Q Local Address:Port Peer Address:Port'
        [ -n "${FAKE_SS_LISTEN:-}" ] && printf '%s\n' "$FAKE_SS_LISTEN"
        exit 0
        ;;
esac
[ -n "${FAKE_SS_NOW:-}" ] && printf '%s\n' "$FAKE_SS_NOW"
exit 0
FAKE_SS

    cat > "$fb/bin/systemctl" <<'FAKE_SYSTEMCTL'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}" 2>/dev/null || :
state_dir=${FAKE_STATE_DIR:-/nonexistent}
enabled_file=$state_dir/enabled
pid_file=$state_dir/pid
case ${1:-} in
    is-active)
        if [ -f "$pid_file" ]; then
            printf '%s\n' 'active'
            exit 0
        fi
        case "${FAKE_IS_ACTIVE_RC:-3}" in
            0) printf '%s\n' 'active'; exit 0 ;;
            3) printf '%s\n' 'inactive'; exit 3 ;;
            *) printf '%s\n' 'Failed to query unit state' >&2; exit "${FAKE_IS_ACTIVE_RC:-3}" ;;
        esac
        ;;
    is-enabled)
        if [ "${FAKE_IS_ENABLED_RC:-0}" -ne 0 ]; then
            printf '%s\n' 'Failed to get unit file state' >&2
            exit "$FAKE_IS_ENABLED_RC"
        fi
        cur=disabled
        [ -f "$enabled_file" ] && cur=$(cat "$enabled_file")
        case $cur in
            enabled) printf '%s\n' 'enabled'; exit 0 ;;
            enabled-runtime) printf '%s\n' 'enabled-runtime'; exit 0 ;;
            disabled) printf '%s\n' 'disabled'; exit 1 ;;
            not-found) printf '%s\n' 'not-found'; exit 4 ;;
            *) printf '%s\n' "$cur"; exit 1 ;;
        esac
        ;;
    daemon-reload) exit "${FAKE_DAEMON_RC:-0}" ;;
    enable)
        enable_result=${FAKE_ENABLE_RESULT:-enabled}
        case " $* " in
            *" --now "*)
                [ -d "$state_dir" ] && printf '%s\n' "$enable_result" >"$enabled_file"
                [ -n "${FAKE_PARTIAL_START:-}" ] && : >"$pid_file"
                if [ "${FAKE_START_FAIL:-0}" = 1 ]; then
                    printf '%s\n' 'Job for proxy-egress.service failed because the control process exited with error code.' >&2
                    exit 1
                fi
                # A successful start runs Xray, which opens its log.error file.
                if [ -d /var/log/proxy-egress ] && [ ! -e /var/log/proxy-egress/error.log ]; then
                    : > /var/log/proxy-egress/error.log
                fi
                ;;
            *)
                [ -d "$state_dir" ] && printf '%s\n' "$enable_result" >"$enabled_file"
                ;;
        esac
        exit 0
        ;;
    disable)
        if [ "${FAKE_DISABLE_RC:-0}" -ne 0 ]; then
            exit "$FAKE_DISABLE_RC"
        fi
        if [ -d "$state_dir" ]; then
            printf '%s\n' "${FAKE_DISABLE_RESULT:-disabled}" >"$enabled_file"
        fi
        exit 0
        ;;
    stop)
        if [ "${FAKE_STOP_RC:-0}" -ne 0 ]; then
            exit "$FAKE_STOP_RC"
        fi
        rm -f "$pid_file" 2>/dev/null || :
        exit 0
        ;;
    show)
        if [ -f /etc/systemd/system/proxy-egress.service ]; then
            printf '%s\n' 'loaded'
        else
            printf '%s\n' 'not-found'
        fi
        exit 0
        ;;
    *) exit 0 ;;
esac
FAKE_SYSTEMCTL

    cat > "$fb/bin/journalctl" <<'FAKE_JOURNAL'
#!/bin/sh
if [ "${FAKE_JOURNAL_RC:-0}" -ne 0 ]; then
    printf '%s\n' 'journalctl: failed to open the journal' >&2
    exit "$FAKE_JOURNAL_RC"
fi
[ -n "${FAKE_JOURNAL_LINE:-}" ] && printf '%s\n' "$FAKE_JOURNAL_LINE"
exit 0
FAKE_JOURNAL

    cat > "$fb/bin/systemd-analyze" <<'FAKE_ANALYZE'
#!/bin/sh
exit 0
FAKE_ANALYZE
    chmod 0755 "$fb/bin/ss" "$fb/bin/systemctl" "$fb/bin/journalctl" "$fb/bin/systemd-analyze"

    for c in awk sed base64 install stat cmp mktemp date find sort tr uname id \
             chmod chown cp mv rm mkdir rmdir dirname grep head wc cat sha256sum \
             dd shred cut tail; do
        p=$(command -v "$c" 2>/dev/null) || continue
        # Resolve alternatives: the namespace replaces /etc, so a symlink that
        # goes through /etc/alternatives (awk on Debian) would dangle there.
        p=$(readlink -f -- "$p" 2>/dev/null || printf '%s' "$p")
        ln -s "$p" "$fb/bin/$c" 2>/dev/null || :
    done
    cp -a "$fb/bin" "$fb/binjq"
    ln -s "$real_jq" "$fb/binjq/jq"

    cat > "$fb/run.sh" <<'RUNNER'
#!/bin/sh
set -eu
cp /etc/passwd /etc/group "$CASE_DIR/"
mount -t tmpfs tmpfs /etc
mkdir -p /etc/systemd/system /etc/proxy-manager
cp "$CASE_DIR/passwd" "$CASE_DIR/group" /etc/
cp "$CTL_FILE" /etc/proxy-manager/config.json
chmod 0600 /etc/proxy-manager/config.json
mount -t tmpfs tmpfs /opt
# /var is mounted whole so an ancestor of /var/lib can be replaced with a
# symlink (the "ancestor chain" cases) without touching the real /var.
mount -t tmpfs tmpfs /var
if [ "${LOG_DIR_SYMLINK:-0}" = 1 ]; then
    mkdir -p /var/real-log
    printf 'external-marker\n' > /var/real-log/marker
    chmod 0700 /var/real-log
    ln -s /var/real-log /var/log
else
    mkdir -p /var/log
fi
if [ "${VAR_LIB_SYMLINK:-0}" = 1 ]; then
    mkdir -p /var/real-lib
    printf 'external-marker\n' > /var/real-lib/marker
    chmod 0700 /var/real-lib
    ln -s /var/real-lib /var/lib
else
    mkdir -p /var/lib
fi
mkdir -p "$CASE_DIR/tmp"
state=$CASE_DIR/result/fake-state
mkdir -p "$state"
if [ "${FAKE_INIT_ENABLED_EMPTY:-0}" = 1 ]; then
    : > "$state/enabled"
else
    printf '%s\n' "${FAKE_INIT_ENABLED:-disabled}" > "$state/enabled"
fi
export FAKE_STATE_DIR="$state"
if [ "${PREPARE_LOG_FILE:-0}" = 1 ]; then
    mkdir -p /var/log/proxy-egress
    chmod 0700 /var/log/proxy-egress
    printf 'handmade-log\n' > /var/log/proxy-egress/error.log
    chmod "${PREPARE_LOG_MODE:-0640}" /var/log/proxy-egress/error.log
fi
if [ "${PREPARE_ETC_CONFIG:-0}" = 1 ]; then
    mkdir -p /etc/proxy-egress
    printf 'old-config\n' > /etc/proxy-egress/config.json
    chmod 0640 /etc/proxy-egress/config.json
fi
if [ "${BACKUP_ROOT_SYMLINK:-0}" = 1 ]; then
    mkdir -p /var/lib/proxy-egress /var/lib/real-backups
    chmod 0700 /var/lib/proxy-egress /var/lib/real-backups
    printf 'external-marker\n' > /var/lib/real-backups/marker
    ln -s /var/lib/real-backups /var/lib/proxy-egress/backups
fi
if [ "${MANAGED_LIST_KIND:-}" = dir ]; then
    mkdir -p /var/lib/proxy-egress/managed.list
elif [ "${MANAGED_LIST_KIND:-}" = symlink ]; then
    mkdir -p /var/lib/proxy-egress /var/lib/real-list
    printf 'external-marker\n' > /var/lib/real-list/marker
    ln -s /var/lib/real-list/marker /var/lib/proxy-egress/managed.list
fi
if [ "${OPT_DIR_SYMLINK:-0}" = 1 ]; then
    mkdir -p /opt/real-opt
    chmod 0755 /opt/real-opt
    ln -s /opt/real-opt /opt/proxy-egress
fi
if [ "${OPT_LIB_SYMLINK:-0}" = 1 ]; then
    mkdir -p /opt/proxy-egress /opt/real-lib
    printf 'external-marker\n' > /opt/real-lib/marker
    chmod 0755 /opt/proxy-egress /opt/real-lib
    ln -s /opt/real-lib /opt/proxy-egress/lib
fi
if [ "${ETC_DIR_SYMLINK:-0}" = 1 ]; then
    mkdir -p /etc/real-etc
    printf 'external-marker\n' > /etc/real-etc/marker
    ln -s /etc/real-etc /etc/proxy-egress
fi
export PATH="$RUN_PATH"
# Hard guard: every mutating query must resolve to the fake bin. If PATH ever
# loses the prefix (or the fake is missing), a bare `systemctl stop` would hit
# the real systemd and stop the production unit. Refuse instead of running.
sc_path=$(command -v systemctl 2>/dev/null) || {
    printf 'refusing: systemctl missing from PATH=%s\n' "$RUN_PATH" >&2
    exit 97
}
case $sc_path in
    "$RUN_PATH"/*) ;;
    *)
        printf 'refusing: systemctl resolves to %s, not the fake bin %s\n' \
            "$sc_path" "$RUN_PATH" >&2
        exit 97
        ;;
esac
unset sc_path
export TMPDIR="$CASE_DIR/tmp"
export FAKE_SYSTEMCTL_LOG="$CASE_DIR/systemctl.log"
: > "$FAKE_SYSTEMCTL_LOG"
cd "$FAULT_PKG"
if /bin/sh install.sh $INSTALL_ARGS >"$CASE_DIR/result/out" 2>"$CASE_DIR/result/err"; then
    rc=0
else
    rc=$?
fi
printf '%s\n' "$rc" > "$CASE_DIR/result/rc"
# Post-install enable state, as systemd would report it now.
if systemctl is-enabled proxy-egress.service >"$CASE_DIR/result/post-enabled" 2>/dev/null; then
    printf '0\n' > "$CASE_DIR/result/post-enabled.rc"
else
    printf '%s\n' "$?" > "$CASE_DIR/result/post-enabled.rc"
fi
if [ "${STATUS_ACTIVE:-0}" = 1 ]; then : > "$state/pid"; fi
# Applied after install so the installer's own port-in-use check still sees a
# free port; only status.sh (run later) observes the fake listener.
if [ "${STATUS_SS_LISTEN:-}" != '' ]; then export FAKE_SS_LISTEN="$STATUS_SS_LISTEN"; fi
if [ "${STATUS_FAIL_ACTIVE:-0}" = 1 ]; then export FAKE_IS_ACTIVE_RC=5; fi
if [ "${STATUS_FAIL_ENABLED:-0}" = 1 ]; then export FAKE_IS_ENABLED_RC=5; fi
if [ "${STATUS_FAIL_SS:-0}" = 1 ]; then export FAKE_SS_RC=1; fi
if [ "${STATUS_FAIL_JOURNAL:-0}" = 1 ]; then export FAKE_JOURNAL_RC=1; fi
if [ "${UNINSTALL_AFTER:-0}" = 1 ]; then
    [ "${EXTRA_OPT_FILE:-0}" = 1 ] && : > /opt/proxy-egress/keep.me
    [ "${TAMPER_CONFIG:-0}" = 1 ] &&
        printf 'garbage-line\n' >> /etc/proxy-egress/config.json
    [ "${TAMPER_TEMPLATE:-0}" = 1 ] &&
        printf '\n' >> /opt/proxy-egress/config/egress.template.json
    [ "${CHMOD_CONFIG:-0}" = 1 ] &&
        chmod 0644 /etc/proxy-egress/config.json
    [ "${REMOVE_MANAGED_LIST:-0}" = 1 ] && rm -f /var/lib/proxy-egress/managed.list
    if [ "${EXTRA_LOG_FILE:-0}" = 1 ] && [ -d /var/log/proxy-egress ]; then
        : > /var/log/proxy-egress/other.log
    fi
    if [ "${EXTRA_MANAGED_LOG:-0}" = 1 ] && [ -d /var/log/proxy-egress ]; then
        : > /var/log/proxy-egress/error.log
    fi
    [ "${UNINSTALL_ACTIVE:-0}" = 1 ] && : > "$state/pid"
    if [ "${ROTATE_RELAY:-0}" = 1 ]; then
        # Rotate the controller key and re-render exactly like the unit's
        # ExecStartPre does on the next start. The rendered file must be the
        # new one; any failure is reported so the case does not silently test
        # the old bytes.
        cp "$ROTATE_CTL" /etc/proxy-manager/config.json &&
            chmod 0600 /etc/proxy-manager/config.json &&
            PROXY_EGRESS_TEMPLATE=/opt/proxy-egress/config/egress.template.json \
            PROXY_MANAGER_CONFIG=/etc/proxy-manager/config.json \
            PROXY_EGRESS_PROFILE=relay PROXY_EGRESS_PORT=20808 \
            PROXY_EGRESS_AGENT=127.0.0.1:10808 \
            PROXY_EGRESS_LOG=/var/log/proxy-egress/error.log \
            PROXY_EGRESS_XRAY=/opt/proxy-egress/xray \
            /bin/sh /opt/proxy-egress/lib/render.sh \
            >"$CASE_DIR/result/render-after-rotation.out" \
            2>"$CASE_DIR/result/render-after-rotation.err" ||
            printf '%s\n' 'rotation render failed' >"$CASE_DIR/result/render-after-rotation.failed"
        cp -p /etc/proxy-egress/config.json \
            "$CASE_DIR/result/config.rotated.json" 2>/dev/null || :
    fi
    if /bin/sh uninstall.sh $UNINSTALL_ARGS >"$CASE_DIR/result/uninstall.out" 2>"$CASE_DIR/result/uninstall.err"; then
        urc=0
    else
        urc=$?
    fi
    printf '%s\n' "$urc" > "$CASE_DIR/result/uninstall.rc"
fi
if [ "${STATUS_SET_ENABLED:-}" != '' ]; then
    printf '%s\n' "$STATUS_SET_ENABLED" > "$state/enabled"
fi
if [ "${STATUS_RUN:-0}" = 1 ]; then
    if /bin/sh "$FAULT_PKG/status.sh" >"$CASE_DIR/result/status.out" 2>"$CASE_DIR/result/status.err"; then
        printf '0\n' > "$CASE_DIR/result/status.rc"
    else
        printf '%s\n' "$?" > "$CASE_DIR/result/status.rc"
    fi
fi
if [ -f /etc/systemd/system/proxy-egress.service ]; then
    cp /etc/systemd/system/proxy-egress.service "$CASE_DIR/result/unit"
fi
if [ -f /etc/proxy-egress/config.json ]; then
    cp /etc/proxy-egress/config.json "$CASE_DIR/result/config.json"
fi
if [ -f /var/log/proxy-egress/error.log ]; then
    cp -p /var/log/proxy-egress/error.log "$CASE_DIR/result/error.log" 2>/dev/null || :
fi
if [ -f /var/lib/proxy-egress/managed.list ]; then
    cp -p /var/lib/proxy-egress/managed.list "$CASE_DIR/result/managed.list" 2>/dev/null || :
fi
if [ -f /opt/proxy-egress/VERSION ]; then
    cp /opt/proxy-egress/VERSION "$CASE_DIR/result/opt-version"
fi
{
    for p in /opt/proxy-egress /etc/proxy-egress /var/log/proxy-egress /var/lib/proxy-egress; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            find "$p" -print | while IFS= read -r f; do
                stat -c '%a %u %g %n' "$f" 2>/dev/null || :
            done
        else
            printf 'ABSENT %s\n' "$p"
        fi
    done
    if [ -e /etc/systemd/system/proxy-egress.service ]; then
        stat -c '%a %u %g %n' /etc/systemd/system/proxy-egress.service
    else
        printf 'ABSENT %s\n' /etc/systemd/system/proxy-egress.service
    fi
    for p in /opt/real-lib /etc/real-etc /var/real-lib /var/lib/real-backups /var/real-log; do
        if [ -e "$p" ]; then
            find "$p" -print | while IFS= read -r f; do
                stat -c '%a %u %g %n' "$f" 2>/dev/null || :
            done
        fi
    done
} > "$CASE_DIR/result/tree" 2>&1
mkdir -p "$CASE_DIR/result/backups"
cp -a /var/lib/proxy-egress/backups/. "$CASE_DIR/result/backups/" 2>/dev/null || :
exit 0
RUNNER
    chmod 0755 "$fb/run.sh"

    new_case() { # NAME [CTL]
        CASE_DIR=$fb/cases/$1
        [ -f "$CASE_DIR/result/rc" ] && return 0
        mkdir -p "$CASE_DIR/result" "$CASE_DIR/tmp"
        cp -al "$fb/pkg" "$CASE_DIR/pkg" 2>/dev/null || cp -a "$fb/pkg" "$CASE_DIR/pkg"
        return 0
    }
    run_case() { # NAME [CTL]
        CASE_DIR=$fb/cases/$1
        CTL_FILE=${2:-$tmp/ctl/ok.json}
        CASE_DIR="$CASE_DIR" CTL_FILE="$CTL_FILE" RUN_PATH="$RUN_PATH" \
            FAULT_PKG="$CASE_DIR/pkg" unshare -m --propagation private sh "$fb/run.sh"
    }
    case_rc() { cat "$fb/cases/$1/result/rc"; }
    case_err() { cat "$fb/cases/$1/result/err"; }
    tree_absent() { grep -qx "ABSENT $2" "$fb/cases/$1/result/tree"; }
    tree_has() { grep -qx "$2" "$fb/cases/$1/result/tree"; }
    syslog_has() { grep -qx -- "$2" "$fb/cases/$1/systemctl.log"; }

    base_env() {
        export FAKE_SS_RC=0 FAKE_SS_LISTEN= FAKE_SS_NOW=
        unset FAKE_IS_ACTIVE_RC FAKE_DAEMON_RC FAKE_START_FAIL FAKE_DISABLE_RC \
            FAKE_IS_ENABLED_RC FAKE_STOP_RC FAKE_PARTIAL_START FAKE_INIT_ENABLED \
            FAKE_INIT_ENABLED_EMPTY FAKE_ENABLE_RESULT \
            PREPARE_ETC_CONFIG PREPARE_LOG_FILE PREPARE_LOG_MODE \
            OPT_DIR_SYMLINK OPT_LIB_SYMLINK ETC_DIR_SYMLINK LOG_DIR_SYMLINK \
            VAR_LIB_SYMLINK BACKUP_ROOT_SYMLINK FAKE_DISABLE_RESULT \
            MANAGED_LIST_KIND \
            UNINSTALL_AFTER STATUS_RUN STATUS_ACTIVE STATUS_SS_LISTEN STATUS_FAIL_ACTIVE \
            STATUS_FAIL_ENABLED STATUS_FAIL_SS STATUS_FAIL_JOURNAL STATUS_SET_ENABLED \
            EXTRA_OPT_FILE TAMPER_CONFIG REMOVE_MANAGED_LIST EXTRA_LOG_FILE \
            EXTRA_MANAGED_LOG UNINSTALL_ACTIVE FAKE_JOURNAL_RC FAKE_JOURNAL_LINE \
            TAMPER_TEMPLATE ROTATE_RELAY ROTATE_CTL CHMOD_CONFIG \
            2>/dev/null || :
        export INSTALL_ARGS=
        export UNINSTALL_ARGS=
        RUN_PATH="$fb/binjq"
        export RUN_PATH
    }

    # -- refusals ----------------------------------------------------------
    base_env
    export FAKE_SS_RC=1
    new_case ss-fail; run_case ss-fail
    if [ "$(case_rc ss-fail)" -eq 1 ] &&
        case_err ss-fail | grep -q 'ss -lnt failed' &&
        case_err ss-fail | grep -q 'not committed' &&
        tree_absent ss-fail /opt/proxy-egress &&
        tree_absent ss-fail /etc/proxy-egress; then
        pass 'ss failure is a refusal (exit 1, not committed), nothing created'
    else
        no 'ss failure' "rc=$(case_rc ss-fail) $(head -n 3 "$fb/cases/ss-fail/result/err" | tr '\n' '|')"
    fi
    # The message must carry the real status: `if ! ss ...` reports 0 because
    # $? is the status of the negation, not of `ss`.
    if case_err ss-fail | grep -q 'ss -lnt failed (exit 1)'; then
        pass 'the ss failure message reports the real exit status, not the negated 0'
    else
        no 'ss exit status in message' "$(head -n 1 "$fb/cases/ss-fail/result/err")"
    fi

    base_env
    RUN_PATH="$fb/bin"; export RUN_PATH
    new_case no-jq; run_case no-jq
    if [ "$(case_rc no-jq)" -eq 1 ] &&
        case_err no-jq | grep -q 'missing required tool: jq' &&
        tree_absent no-jq /opt/proxy-egress; then
        pass 'a missing jq is refused before anything is written'
    else
        no 'no jq' "rc=$(case_rc no-jq) $(head -n 2 "$fb/cases/no-jq/result/err" | tr '\n' '|')"
    fi

    base_env
    new_case profile-absent; run_case profile-absent "$tmp/ctl/noprofile.json"
    if [ "$(case_rc profile-absent)" -eq 1 ] &&
        case_err profile-absent | grep -q "relay profile 'relay' is absent" &&
        tree_absent profile-absent /opt/proxy-egress &&
        tree_absent profile-absent /etc/proxy-egress &&
        tree_absent profile-absent /var/lib/proxy-egress; then
        pass 'an absent relay profile is refused with no change'
    else
        no 'profile absent' "rc=$(case_rc profile-absent) $(head -n 2 "$fb/cases/profile-absent/result/err" | tr '\n' '|')"
    fi

    base_env
    new_case bad-method; run_case bad-method "$tmp/ctl/badmethod.json"
    if [ "$(case_rc bad-method)" -eq 1 ] &&
        case_err bad-method | grep -q 'method'; then
        pass 'an unsupported method is refused (exit 1)'
    else
        no 'bad method' "rc=$(case_rc bad-method) $(head -n 2 "$fb/cases/bad-method/result/err" | tr '\n' '|')"
    fi

    base_env
    new_case bad-password; run_case bad-password "$tmp/ctl/shortpw.json"
    if [ "$(case_rc bad-password)" -eq 1 ] &&
        case_err bad-password | grep -q 'password must be 44'; then
        pass 'a password that is not 44 base64 characters is refused (exit 1)'
    else
        no 'bad password' "rc=$(case_rc bad-password) $(head -n 2 "$fb/cases/bad-password/result/err" | tr '\n' '|')"
    fi

    base_env
    INSTALL_ARGS='--port 70000'; export INSTALL_ARGS
    new_case bad-port; run_case bad-port
    if [ "$(case_rc bad-port)" -eq 1 ] &&
        case_err bad-port | grep -q 'port must be <= 65535'; then
        pass 'an out-of-range port is refused (exit 1)'
    else
        no 'bad port' "rc=$(case_rc bad-port) $(head -n 2 "$fb/cases/bad-port/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:20808 0.0.0.0:*'
    new_case port-busy; run_case port-busy
    if [ "$(case_rc port-busy)" -eq 1 ] &&
        case_err port-busy | grep -q 'port 20808 is already in use' &&
        tree_absent port-busy /opt/proxy-egress; then
        pass 'a busy port is refused before any write'
    else
        no 'port busy' "rc=$(case_rc port-busy) $(head -n 2 "$fb/cases/port-busy/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_IS_ACTIVE_RC=5
    new_case active-unknown; run_case active-unknown
    if [ "$(case_rc active-unknown)" -eq 1 ] &&
        case_err active-unknown | grep -q 'cannot determine whether proxy-egress.service is active' &&
        tree_absent active-unknown /opt/proxy-egress; then
        pass 'an is-active query failure is unknown, refused before any write'
    else
        no 'is-active unknown' "rc=$(case_rc active-unknown) $(head -n 2 "$fb/cases/active-unknown/result/err" | tr '\n' '|')"
    fi

    # -- is-enabled baseline: only exact disabled/enabled/not-found is restorable
    base_env
    export FAKE_INIT_ENABLED=not-found
    new_case install-clean-host; run_case install-clean-host
    if [ "$(case_rc install-clean-host)" -eq 0 ] &&
        tree_has install-clean-host '644 0 0 /etc/systemd/system/proxy-egress.service' &&
        syslog_has install-clean-host 'enable --now proxy-egress.service'; then
        pass 'a clean host (is-enabled: not-found, exit 4, unit absent) installs normally'
    else
        no 'install clean host' "rc=$(case_rc install-clean-host) $(head -n 3 "$fb/cases/install-clean-host/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_INIT_ENABLED_EMPTY=1
    new_case install-clean-host-legacy; run_case install-clean-host-legacy
    if [ "$(case_rc install-clean-host-legacy)" -eq 0 ] &&
        tree_has install-clean-host-legacy '644 0 0 /etc/systemd/system/proxy-egress.service'; then
        pass 'a clean host with an empty is-enabled answer (exit 1) still installs'
    else
        no 'install clean host legacy' "rc=$(case_rc install-clean-host-legacy) $(head -n 3 "$fb/cases/install-clean-host-legacy/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_INIT_ENABLED=not-found FAKE_START_FAIL=1
    new_case start-fail-clean-host; run_case start-fail-clean-host
    if [ "$(case_rc start-fail-clean-host)" -eq 3 ] &&
        syslog_has start-fail-clean-host 'disable proxy-egress.service' &&
        tree_absent start-fail-clean-host /etc/systemd/system/proxy-egress.service &&
        ! case_err start-fail-clean-host | grep -q 'UNKNOWN (exit 4)'; then
        pass 'a failed start on a clean host removes the unit file and reports exit 3'
    else
        no 'start fail clean host' "rc=$(case_rc start-fail-clean-host) $(tail -n 5 "$fb/cases/start-fail-clean-host/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_INIT_ENABLED=masked
    new_case enabled-masked; run_case enabled-masked
    if [ "$(case_rc enabled-masked)" -eq 1 ] &&
        case_err enabled-masked | grep -q 'cannot determine whether proxy-egress.service is enabled' &&
        case_err enabled-masked | grep -q "printed 'masked'" &&
        tree_absent enabled-masked /opt/proxy-egress &&
        tree_absent enabled-masked /var/lib/proxy-egress; then
        pass 'a masked unit (is-enabled exit 1) is not read as disabled: phase A refuses'
    else
        no 'enabled masked' "rc=$(case_rc enabled-masked) $(head -n 3 "$fb/cases/enabled-masked/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_IS_ENABLED_RC=7
    new_case enabled-query-fail; run_case enabled-query-fail
    if [ "$(case_rc enabled-query-fail)" -eq 1 ] &&
        case_err enabled-query-fail | grep -q 'cannot determine whether proxy-egress.service is enabled' &&
        case_err enabled-query-fail | grep -q '<empty>' &&
        tree_absent enabled-query-fail /opt/proxy-egress; then
        pass 'an empty is-enabled answer with exit 7 is refused, not treated as disabled'
    else
        no 'enabled query fail' "rc=$(case_rc enabled-query-fail) $(head -n 3 "$fb/cases/enabled-query-fail/result/err" | tr '\n' '|')"
    fi

    # `enabled-runtime` exits 0 but is "enabled for this boot only"; a plain
    # `systemctl enable` in the compensation would make it permanent. Phase A
    # must refuse and tell the operator how to express a permanent baseline.
    base_env
    export FAKE_INIT_ENABLED=enabled-runtime
    new_case enabled-runtime; run_case enabled-runtime
    if [ "$(case_rc enabled-runtime)" -eq 1 ] &&
        case_err enabled-runtime | grep -q "printed 'enabled-runtime'" &&
        case_err enabled-runtime | grep -q 'systemctl disable proxy-egress.service' &&
        case_err enabled-runtime | grep -q 'systemctl enable proxy-egress.service' &&
        tree_absent enabled-runtime /opt/proxy-egress &&
        tree_absent enabled-runtime /var/lib/proxy-egress; then
        pass 'enabled-runtime (per-boot enable) is refused in phase A with a disable-then-enable hint'
    else
        no 'enabled runtime' "rc=$(case_rc enabled-runtime) $(head -n 3 "$fb/cases/enabled-runtime/result/err" | tr '\n' '|')"
    fi

    # masked-runtime is a transient masked state: also not restorable.
    base_env
    export FAKE_INIT_ENABLED=masked-runtime
    new_case masked-runtime; run_case masked-runtime
    if [ "$(case_rc masked-runtime)" -eq 1 ] &&
        case_err masked-runtime | grep -q "printed 'masked-runtime'" &&
        case_err masked-runtime | grep -q 'systemctl disable proxy-egress.service' &&
        tree_absent masked-runtime /opt/proxy-egress &&
        tree_absent masked-runtime /var/lib/proxy-egress; then
        pass 'masked-runtime is refused in phase A, not silently restored'
    else
        no 'masked runtime' "rc=$(case_rc masked-runtime) $(head -n 3 "$fb/cases/masked-runtime/result/err" | tr '\n' '|')"
    fi

    # The compensation check must match the recorded word exactly: an `enabled`
    # baseline answered with `enabled-runtime` after the restore is a mismatch
    # (exit 4), never a clean exit 3.
    base_env
    export FAKE_INIT_ENABLED=enabled FAKE_START_FAIL=1 FAKE_ENABLE_RESULT=enabled-runtime
    new_case rollback-enabled-runtime; run_case rollback-enabled-runtime
    if [ "$(case_rc rollback-enabled-runtime)" -eq 4 ] &&
        case_err rollback-enabled-runtime | grep -q "unit enable state is 'enabled-runtime'" &&
        case_err rollback-enabled-runtime | grep -q "expected 'enabled'" &&
        case_err rollback-enabled-runtime | grep -q 'UNKNOWN (exit 4)'; then
        pass 'a compensation that leaves is-enabled at enabled-runtime is exit 4, not a clean exit 3'
    else
        no 'rollback enabled runtime' "rc=$(case_rc rollback-enabled-runtime) $(tail -n 6 "$fb/cases/rollback-enabled-runtime/result/err" | tr '\n' '|')"
    fi
    base_env
    export FAKE_START_FAIL=1 FAKE_DISABLE_RESULT=masked
    new_case rollback-enabled-masked; run_case rollback-enabled-masked
    if [ "$(case_rc rollback-enabled-masked)" -eq 4 ] &&
        case_err rollback-enabled-masked | grep -q "unit enable state is 'masked'" &&
        case_err rollback-enabled-masked | grep -q 'UNKNOWN (exit 4)'; then
        pass 'a compensation that leaves is-enabled at masked is exit 4, not a clean exit 3'
    else
        no 'rollback enabled masked' "rc=$(case_rc rollback-enabled-masked) $(tail -n 5 "$fb/cases/rollback-enabled-masked/result/err" | tr '\n' '|')"
    fi

    base_env
    export FAKE_IS_ACTIVE_RC=0
    new_case service-running; run_case service-running
    if [ "$(case_rc service-running)" -eq 1 ] &&
        case_err service-running | grep -q 'is running' &&
        tree_absent service-running /opt/proxy-egress; then
        pass 'a running service is refused before any write'
    else
        no 'service running' "rc=$(case_rc service-running) $(head -n 3 "$fb/cases/service-running/result/err" | tr '\n' '|')"
    fi

    base_env
    new_case xray-fail
    rm -rf "$fb/cases/xray-fail/pkg"
    make_pkg "$fb/cases/xray-fail/pkg" broken
    run_case xray-fail
    if [ "$(case_rc xray-fail)" -eq 1 ] &&
        case_err xray-fail | grep -q 'xray rejected the rendered config' &&
        tree_absent xray-fail /opt/proxy-egress &&
        tree_absent xray-fail /var/log/proxy-egress; then
        pass 'a failing xray -test never creates /opt or the official log directory'
    else
        no 'xray fail' "rc=$(case_rc xray-fail) $(head -n 4 "$fb/cases/xray-fail/result/err" | tr '\n' '|')"
    fi

    base_env
    export OPT_DIR_SYMLINK=1
    new_case opt-symlink; run_case opt-symlink
    if [ "$(case_rc opt-symlink)" -eq 1 ] &&
        case_err opt-symlink | grep -q 'is a symbolic link' &&
        tree_absent opt-symlink /etc/proxy-egress; then
        pass 'a symlinked /opt/proxy-egress is refused before any write'
    else
        no 'opt symlink' "rc=$(case_rc opt-symlink) $(head -n 2 "$fb/cases/opt-symlink/result/err" | tr '\n' '|')"
    fi

    base_env
    export OPT_LIB_SYMLINK=1
    new_case opt-lib-symlink; run_case opt-lib-symlink
    if [ "$(case_rc opt-lib-symlink)" -eq 1 ] &&
        case_err opt-lib-symlink | grep -q '/opt/proxy-egress/lib is a symbolic link' &&
        grep -q ' /opt/real-lib/marker$' "$fb/cases/opt-lib-symlink/result/tree" &&
        tree_absent opt-lib-symlink /etc/proxy-egress; then
        pass 'a symlinked /opt/proxy-egress/lib is refused and the external directory is untouched'
    else
        no 'opt lib symlink' "rc=$(case_rc opt-lib-symlink) $(head -n 2 "$fb/cases/opt-lib-symlink/result/err" | tr '\n' '|')"
    fi

    base_env
    export ETC_DIR_SYMLINK=1
    new_case etc-symlink; run_case etc-symlink
    if [ "$(case_rc etc-symlink)" -eq 1 ] &&
        case_err etc-symlink | grep -q '/etc/proxy-egress is a symbolic link' &&
        grep -q ' /etc/real-etc/marker$' "$fb/cases/etc-symlink/result/tree"; then
        pass 'a symlinked /etc/proxy-egress is refused and the external directory is untouched'
    else
        no 'etc symlink' "rc=$(case_rc etc-symlink) $(head -n 2 "$fb/cases/etc-symlink/result/err" | tr '\n' '|')"
    fi

    # The log directory chain is checked like every other write target: a
    # symlinked /var/log must stop phase A before the directory is created.
    base_env
    export LOG_DIR_SYMLINK=1
    new_case log-ancestor-symlink; run_case log-ancestor-symlink
    if [ "$(case_rc log-ancestor-symlink)" -eq 1 ] &&
        case_err log-ancestor-symlink | grep -q '/var/log is a symbolic link' &&
        grep -q ' /var/real-log/marker$' "$fb/cases/log-ancestor-symlink/result/tree" &&
        ! grep -q ' /var/real-log/proxy-egress' "$fb/cases/log-ancestor-symlink/result/tree"; then
        pass 'a symlinked /var/log ancestor of the log directory is refused; nothing is written through it'
    else
        no 'log ancestor symlink' "rc=$(case_rc log-ancestor-symlink) $(head -n 3 "$fb/cases/log-ancestor-symlink/result/err" | tr '\n' '|')"
    fi

    # The backup root's ancestors are checked like any other write target: a
    # symlink at /var/lib must stop phase A before anything is created.
    base_env
    export VAR_LIB_SYMLINK=1
    new_case backup-ancestor-symlink; run_case backup-ancestor-symlink
    if [ "$(case_rc backup-ancestor-symlink)" -eq 1 ] &&
        case_err backup-ancestor-symlink | grep -q '/var/lib is a symbolic link' &&
        grep -q ' /var/real-lib/marker$' "$fb/cases/backup-ancestor-symlink/result/tree" &&
        ! grep -q ' /var/real-lib/proxy-egress' "$fb/cases/backup-ancestor-symlink/result/tree" &&
        tree_absent backup-ancestor-symlink /opt/proxy-egress; then
        pass 'a symlinked /var/lib ancestor of the backup root is refused; the external directory gains nothing'
    else
        no 'backup ancestor symlink' "rc=$(case_rc backup-ancestor-symlink) $(head -n 3 "$fb/cases/backup-ancestor-symlink/result/err" | tr '\n' '|')"
    fi

    base_env
    export BACKUP_ROOT_SYMLINK=1
    new_case backup-root-symlink; run_case backup-root-symlink
    if [ "$(case_rc backup-root-symlink)" -eq 1 ] &&
        case_err backup-root-symlink | grep -q '/var/lib/proxy-egress/backups is a symbolic link' &&
        grep -q ' /var/lib/real-backups/marker$' "$fb/cases/backup-root-symlink/result/tree" &&
        ! grep -q ' /var/lib/real-backups/[0-9]' "$fb/cases/backup-root-symlink/result/tree"; then
        pass 'a symlinked backups directory is refused and no transaction backup is written through it'
    else
        no 'backup root symlink' "rc=$(case_rc backup-root-symlink) $(head -n 3 "$fb/cases/backup-root-symlink/result/err" | tr '\n' '|')"
    fi

    # managed.list is a publication target of its own: a directory or a symlink
    # there must be refused in phase A, where "not committed" is literally true,
    # not discovered by item_prepare after mutation=yes.
    for kind in dir symlink; do
        base_env
        export MANAGED_LIST_KIND=$kind
        ml_case=managed-list-$kind
        new_case "$ml_case"; run_case "$ml_case"
        if [ "$(case_rc "$ml_case")" -eq 1 ] &&
            case_err "$ml_case" | grep -q '/var/lib/proxy-egress/managed.list' &&
            case_err "$ml_case" | grep -q 'not committed' &&
            tree_absent "$ml_case" /opt/proxy-egress &&
            tree_absent "$ml_case" /etc/proxy-egress; then
            pass "an existing managed.list that is a $kind is refused in phase A"
        else
            no "managed.list $kind" "rc=$(case_rc "$ml_case") $(head -n 3 "$fb/cases/$ml_case/result/err" | tr '\n' '|')"
        fi
    done

    # -- success -----------------------------------------------------------
    base_env
    export STATUS_RUN=1
    new_case install-ok; run_case install-ok
    if [ "$(case_rc install-ok)" -eq 0 ] &&
        tree_has install-ok '644 0 0 /etc/systemd/system/proxy-egress.service' &&
        tree_has install-ok '600 0 0 /etc/proxy-egress/config.json' &&
        tree_has install-ok '755 0 0 /opt/proxy-egress/xray' &&
        tree_has install-ok '755 0 0 /opt/proxy-egress/lib/render.sh' &&
        tree_has install-ok '644 0 0 /opt/proxy-egress/config/egress.template.json' &&
        tree_has install-ok '644 0 0 /opt/proxy-egress/VERSION' &&
        tree_has install-ok '700 0 0 /var/log/proxy-egress' &&
        syslog_has install-ok 'enable --now proxy-egress.service'; then
        pass 'install succeeds, writes the unit/config/binary and calls systemctl enable --now'
    else
        no 'install ok' "rc=$(case_rc install-ok) $(head -n 4 "$fb/cases/install-ok/result/err" | tr '\n' '|')"
    fi
    if [ "$(cat "$fb/cases/install-ok/result/status.rc" 2>/dev/null)" -eq 3 ] &&
        grep -qx 'version:  1\.1\.0' "$fb/cases/install-ok/result/status.out" &&
        grep -q 'profile:  relay (controller config readable, profile present)' \
            "$fb/cases/install-ok/result/status.out"; then
        pass 'status.sh reports the version, the profile and exit 3 while inactive'
    else
        no 'status output' "rc=$(cat "$fb/cases/install-ok/result/status.rc" 2>/dev/null) $(head -n 4 "$fb/cases/install-ok/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi
    if grep -q 'ExecStart=/opt/proxy-egress/xray run -c /etc/proxy-egress/config.json' \
        "$fb/cases/install-ok/result/unit" 2>/dev/null &&
        grep -q '^Environment=PROXY_EGRESS_PROFILE=relay$' \
        "$fb/cases/install-ok/result/unit" 2>/dev/null; then
        pass 'the installed unit points at the installed binary and config'
    else
        no 'unit content'
    fi
    nm_ok=$(find "$fb/cases/install-ok/result/backups" -type f -name new-manifest 2>/dev/null | head -n 1) || nm_ok=
    if [ -n "$nm_ok" ] && cmp -s "$nm_ok" "$fb/cases/install-ok/result/managed.list"; then
        pass 'a successful install leaves $BK/new-manifest byte-identical to the published managed.list'
    else
        no 'planned manifest vs published list' "new-manifest=${nm_ok:-missing}"
    fi
    # The operator-facing restore needs the exact transaction path; the success
    # output must print it next to the backup directory.
    plan_line=$(grep -E '^  plan:    .*/new-manifest$' "$fb/cases/install-ok/result/out" 2>/dev/null |
        head -n 1) || plan_line=
    plan_path=${plan_line#  plan:    }
    plan_rel=${plan_path#/var/lib/proxy-egress/backups/}
    if [ -n "$plan_line" ] && [ "$plan_rel" != "$plan_path" ] &&
        [ -f "$fb/cases/install-ok/result/backups/$plan_rel" ] &&
        cmp -s "$fb/cases/install-ok/result/backups/$plan_rel" "$nm_ok"; then
        pass 'a successful install prints "plan: <transaction>/new-manifest" and that file is the plan'
    else
        no 'install plan output' "line=${plan_line:-missing}"
    fi

    # -- planned manifest survives a pre-publication failure ---------------
    # managed.list is published only after every managed file is committed. A
    # failure before that point (here: a failing daemon-reload) must still leave
    # $BK/new-manifest, because the live list is absent on a clean host and
    # describes the previous install on an upgrade. The state table derives
    # new-sums from the plan, never from that stale/missing list.
    base_env
    export FAKE_DAEMON_RC=1
    new_case manifest-before-publish; run_case manifest-before-publish
    nm_file=$(find "$fb/cases/manifest-before-publish/result/backups" \
        -type f -name new-manifest 2>/dev/null | head -n 1) || nm_file=
    if [ -n "$nm_file" ] && [ "$(case_rc manifest-before-publish)" -ne 0 ] &&
        [ ! -e "$fb/cases/manifest-before-publish/result/managed.list" ]; then
        pass '$BK/new-manifest exists after a failure before managed.list is published'
    else
        no 'planned manifest before publication' \
            "rc=$(case_rc manifest-before-publish) new-manifest=${nm_file:-missing}"
    fi
    nm_xray=$(sha256sum "$fb/cases/manifest-before-publish/pkg/vendor/egress/$arch/xray" |
        cut -d' ' -f1) || nm_xray=
    if [ -n "$nm_file" ] && [ -n "$nm_xray" ] &&
        awk -F'\t' -v want="$nm_xray" '
            BEGIN { bad = 0; files = 0; dynamic = 0 }
            NF == 0 { bad = 1 }
            $1 == "file" {
                files++
                if (NF != 4 || $2 !~ /^[0-7]+$/ || length($3) != 64 ||
                    $3 !~ /^[0-9a-f]+$/ || $4 !~ /^\//) bad = 1
            }
            $1 == "dynamic" { dynamic++; if (NF != 12) bad = 1 }
            $1 == "dir" { if (NF != 4) bad = 1 }
            $1 != "file" && $1 != "dynamic" && $1 != "dir" && $1 != "log" { bad = 1 }
            END { exit (bad || files < 5 || dynamic != 1) ? 1 : 0 }
        ' "$nm_file" &&
        awk -F'\t' -v want="$nm_xray" '
            $1 == "file" && $2 == "755" && $3 == want && $4 == "/opt/proxy-egress/xray" { found = 1 }
            END { exit !found }
        ' "$nm_file"; then
        pass '$BK/new-manifest is a valid managed list whose file rows carry the staged digests'
    else
        no 'planned manifest format' "$(head -n 4 "${nm_file:-/dev/null}" 2>/dev/null | tr '\n' '|')"
    fi

    # -- failed start ------------------------------------------------------
    base_env
    export FAKE_START_FAIL=1
    new_case start-fail; run_case start-fail
    if [ "$(case_rc start-fail)" -eq 3 ] &&
        case_err start-fail | grep -q 'compensated and checked (exit 3)' &&
        ! case_err start-fail | grep -q 'UNKNOWN (exit 4)' &&
        tree_absent start-fail /opt/proxy-egress &&
        tree_absent start-fail /etc/proxy-egress &&
        tree_absent start-fail /etc/systemd/system/proxy-egress.service &&
        syslog_has start-fail 'disable proxy-egress.service' &&
        [ "$(cat "$fb/cases/start-fail/result/post-enabled" 2>/dev/null)" = disabled ] &&
        [ "$(cat "$fb/cases/start-fail/result/post-enabled.rc" 2>/dev/null)" -eq 1 ] &&
        [ ! -e "$fb/cases/start-fail/result/fake-state/pid" ]; then
        pass 'a failed start compensates every target, restores disabled and reports exit 3'
    else
        no 'start fail' "rc=$(case_rc start-fail) $(tail -n 6 "$fb/cases/start-fail/result/err" | tr '\n' '|')"
    fi
    fail_plan=$(grep -E '^install: plan: .*/new-manifest$' "$fb/cases/start-fail/result/err" 2>/dev/null |
        head -n 1) || fail_plan=
    fail_path=${fail_plan#install: plan: }
    fail_rel=${fail_path#/var/lib/proxy-egress/backups/}
    if [ -n "$fail_plan" ] && [ "$fail_rel" != "$fail_path" ] &&
        [ -f "$fb/cases/start-fail/result/backups/$fail_rel" ]; then
        pass 'a compensated failure prints the transaction plan path the restore needs'
    else
        no 'failure plan output' "line=${fail_plan:-missing}"
    fi

    # A unit that was enabled before the run and whose start failed *after*
    # systemd had already started the process: the compensation must stop the
    # process and leave the unit enabled.
    base_env
    export FAKE_START_FAIL=1 FAKE_PARTIAL_START=1 FAKE_INIT_ENABLED=enabled
    new_case start-fail-enabled; run_case start-fail-enabled
    if [ "$(case_rc start-fail-enabled)" -eq 3 ] &&
        case_err start-fail-enabled | grep -q 'compensated and checked (exit 3)' &&
        syslog_has start-fail-enabled 'stop proxy-egress.service' &&
        syslog_has start-fail-enabled 'enable proxy-egress.service' &&
        [ "$(cat "$fb/cases/start-fail-enabled/result/post-enabled" 2>/dev/null)" = enabled ] &&
        [ "$(cat "$fb/cases/start-fail-enabled/result/post-enabled.rc" 2>/dev/null)" -eq 0 ] &&
        [ ! -e "$fb/cases/start-fail-enabled/result/fake-state/pid" ]; then
        pass 'a failed start on a previously enabled unit stops the process, keeps it enabled and reports exit 3'
    else
        no 'start fail enabled' "rc=$(case_rc start-fail-enabled) post=$(cat "$fb/cases/start-fail-enabled/result/post-enabled" 2>/dev/null) $(tail -n 6 "$fb/cases/start-fail-enabled/result/err" | tr '\n' '|')"
    fi

    # Restoring the disabled baseline fails: the state cannot be verified, so
    # the installer must report 4 instead of a clean 3.
    base_env
    export FAKE_START_FAIL=1 FAKE_DISABLE_RC=1
    new_case start-fail-disable; run_case start-fail-disable
    if [ "$(case_rc start-fail-disable)" -eq 4 ] &&
        case_err start-fail-disable | grep -q 'systemctl disable proxy-egress.service failed' &&
        case_err start-fail-disable | grep -q 'UNKNOWN (exit 4)'; then
        pass 'a failing disable during compensation is reported as exit 4, not a clean rollback'
    else
        no 'start fail disable' "rc=$(case_rc start-fail-disable) $(tail -n 6 "$fb/cases/start-fail-disable/result/err" | tr '\n' '|')"
    fi

    base_env
    export PREPARE_ETC_CONFIG=1 FAKE_START_FAIL=1
    new_case rollback-config; run_case rollback-config
    if [ "$(case_rc rollback-config)" -eq 3 ] &&
        [ "$(cat "$fb/cases/rollback-config/result/config.json" 2>/dev/null)" = 'old-config' ] &&
        tree_has rollback-config '640 0 0 /etc/proxy-egress/config.json' &&
        tree_absent rollback-config /opt/proxy-egress; then
        pass 'an existing config.json is restored byte-for-byte with its mode after a rollback'
    else
        no 'rollback config' "rc=$(case_rc rollback-config) mode=$(grep 'etc/proxy-egress/config.json' "$fb/cases/rollback-config/result/tree" 2>/dev/null | tr '\n' '|') content=$(cat "$fb/cases/rollback-config/result/config.json" 2>/dev/null | tr '\n' '|')"
    fi

    # -- --no-start --------------------------------------------------------
    base_env
    INSTALL_ARGS=--no-start; export INSTALL_ARGS
    new_case no-start; run_case no-start
    if [ "$(case_rc no-start)" -eq 0 ] &&
        ! grep -q -- '--now' "$fb/cases/no-start/systemctl.log" &&
        tree_has no-start '644 0 0 /etc/systemd/system/proxy-egress.service'; then
        pass '--no-start installs without enabling or starting the service'
    else
        no 'no-start' "rc=$(case_rc no-start) log=$(cat "$fb/cases/no-start/systemctl.log" 2>/dev/null | tr '\n' '|')"
    fi

    # -- dry run -----------------------------------------------------------
    base_env
    INSTALL_ARGS=--dry-run; export INSTALL_ARGS
    new_case dry-run; run_case dry-run
    if [ "$(case_rc dry-run)" -eq 0 ] &&
        grep -q 'dry run: proxy-egress 1.1.0 would be installed' \
            "$fb/cases/dry-run/result/out" &&
        grep -q '"password": "<redacted>"' "$fb/cases/dry-run/result/out" &&
        tree_absent dry-run /opt/proxy-egress &&
        tree_absent dry-run /etc/proxy-egress &&
        tree_absent dry-run /var/lib/proxy-egress; then
        pass '--dry-run prints the plan with the key redacted and writes nothing'
    else
        no 'dry run' "rc=$(case_rc dry-run) $(head -n 3 "$fb/cases/dry-run/result/out" 2>/dev/null | tr '\n' '|')"
    fi

    # -- uninstall ---------------------------------------------------------
    base_env
    export UNINSTALL_AFTER=1
    new_case uninstall; run_case uninstall
    if [ "$(case_rc uninstall)" -eq 0 ] &&
        [ "$(cat "$fb/cases/uninstall/result/uninstall.rc")" -eq 0 ] &&
        tree_absent uninstall /opt/proxy-egress &&
        tree_absent uninstall /etc/proxy-egress &&
        tree_absent uninstall /etc/systemd/system/proxy-egress.service &&
        tree_has uninstall '700 0 0 /var/lib/proxy-egress/backups' &&
        [ -n "$(ls -A "$fb/cases/uninstall/result/backups" 2>/dev/null)" ] &&
        grep -q 'transaction backups' "$fb/cases/uninstall/result/uninstall.out"; then
        pass 'uninstall removes unit/config/bin, keeps the backup directory and lists it'
    else
        no 'uninstall' "rc=$(case_rc uninstall) urc=$(cat "$fb/cases/uninstall/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall/result/uninstall.out" 2>/dev/null | tr '\n' '|')"
    fi

    # A file that is not in the managed list keeps the directory alive and is
    # reported, never deleted.
    base_env
    export UNINSTALL_AFTER=1 EXTRA_OPT_FILE=1
    new_case uninstall-unknown; run_case uninstall-unknown
    if [ "$(cat "$fb/cases/uninstall-unknown/result/uninstall.rc")" -eq 0 ] &&
        grep -q ' /opt/proxy-egress/keep.me$' "$fb/cases/uninstall-unknown/result/tree" &&
        grep -q '/opt/proxy-egress/keep.me' "$fb/cases/uninstall-unknown/result/uninstall.err" &&
        tree_absent uninstall-unknown /etc/systemd/system/proxy-egress.service; then
        pass 'uninstall keeps an unknown file in a managed directory and reports it'
    else
        no 'uninstall unknown' "urc=$(cat "$fb/cases/uninstall-unknown/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-unknown/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # A hand-made installation has no managed list: refuse and change nothing.
    base_env
    export UNINSTALL_AFTER=1 REMOVE_MANAGED_LIST=1
    new_case uninstall-no-list; run_case uninstall-no-list
    if [ "$(cat "$fb/cases/uninstall-no-list/result/uninstall.rc")" -eq 1 ] &&
        grep -q 'no valid managed list' "$fb/cases/uninstall-no-list/result/uninstall.err" &&
        tree_has uninstall-no-list '755 0 0 /opt/proxy-egress/xray' &&
        tree_has uninstall-no-list '600 0 0 /etc/proxy-egress/config.json'; then
        pass 'a missing managed list makes uninstall refuse and touch nothing'
    else
        no 'uninstall no list' "urc=$(cat "$fb/cases/uninstall-no-list/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-no-list/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # The rendered config is rewritten by the runtime, so a hand edit is not
    # provable as ours. It must be kept and reported — never silently deleted —
    # and it must not abort the removal of the rest of the package.
    base_env
    export UNINSTALL_AFTER=1 TAMPER_CONFIG=1
    new_case uninstall-config-edited; run_case uninstall-config-edited
    if [ "$(cat "$fb/cases/uninstall-config-edited/result/uninstall.rc")" -eq 4 ] &&
        grep -q 'kept /etc/proxy-egress/config.json' \
            "$fb/cases/uninstall-config-edited/result/uninstall.err" &&
        grep -q 'operator edit' "$fb/cases/uninstall-config-edited/result/uninstall.err" &&
        grep -q 'garbage-line' "$fb/cases/uninstall-config-edited/result/config.json" &&
        tree_has uninstall-config-edited '600 0 0 /etc/proxy-egress/config.json' &&
        tree_absent uninstall-config-edited /etc/systemd/system/proxy-egress.service &&
        tree_absent uninstall-config-edited /opt/proxy-egress; then
        pass 'uninstall keeps an operator-edited rendered config, reports it, and still removes the rest'
    else
        no 'uninstall config edited' "urc=$(cat "$fb/cases/uninstall-config-edited/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-config-edited/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # A rendered config whose mode/owner no longer match the record is not
    # provably ours either: keep and report, do not delete.
    base_env
    export UNINSTALL_AFTER=1 CHMOD_CONFIG=1
    new_case uninstall-config-mode; run_case uninstall-config-mode
    if [ "$(cat "$fb/cases/uninstall-config-mode/result/uninstall.rc")" -eq 4 ] &&
        grep -q 'its mode is 644, not 600' \
            "$fb/cases/uninstall-config-mode/result/uninstall.err" &&
        tree_has uninstall-config-mode '644 0 0 /etc/proxy-egress/config.json'; then
        pass 'uninstall keeps a rendered config whose mode no longer matches the record'
    else
        no 'uninstall config mode' "urc=$(cat "$fb/cases/uninstall-config-mode/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-config-mode/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # A `file` row is still strict: a changed template is a refusal before
    # anything is stopped or removed.
    base_env
    export UNINSTALL_AFTER=1 TAMPER_TEMPLATE=1
    new_case uninstall-file-tampered; run_case uninstall-file-tampered
    if [ "$(cat "$fb/cases/uninstall-file-tampered/result/uninstall.rc")" -eq 1 ] &&
        grep -q 'content does not match the managed digest' \
            "$fb/cases/uninstall-file-tampered/result/uninstall.err" &&
        tree_has uninstall-file-tampered '755 0 0 /opt/proxy-egress/xray' &&
        tree_has uninstall-file-tampered '600 0 0 /etc/proxy-egress/config.json'; then
        pass 'a changed `file` row (template) still refuses the uninstall before changing anything'
    else
        no 'uninstall file tampered' "urc=$(cat "$fb/cases/uninstall-file-tampered/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-file-tampered/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # The reported bug: rotate the relay key, restart (the runtime re-renders
    # config.json), then uninstall. A fixed digest would now refuse and demand
    # --force; the renderer's --check must accept the file and remove it.
    base_env
    export UNINSTALL_AFTER=1 ROTATE_RELAY=1
    export ROTATE_CTL="$tmp/ctl/rotated.json"
    new_case uninstall-rotated; run_case uninstall-rotated
    if [ "$(cat "$fb/cases/uninstall-rotated/result/uninstall.rc")" -eq 0 ] &&
        [ ! -e "$fb/cases/uninstall-rotated/result/render-after-rotation.failed" ] &&
        ! grep -q 'does not match' \
            "$fb/cases/uninstall-rotated/result/uninstall.err" &&
        grep -qF "$rotated_key" \
            "$fb/cases/uninstall-rotated/result/config.rotated.json" 2>/dev/null &&
        tree_absent uninstall-rotated /etc/proxy-egress &&
        tree_absent uninstall-rotated /opt/proxy-egress; then
        pass 'uninstall succeeds without --force after the relay key was rotated and the config re-rendered'
    else
        no 'uninstall rotated' "urc=$(cat "$fb/cases/uninstall-rotated/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-rotated/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # managed.list format: the rendered config is a 12-field dynamic row with
    # the mode/owner/renderer/rule/inputs and no digest; every file row keeps
    # the 4-field sha256 record.
    base_env
    new_case managed-list-format; run_case managed-list-format
    mlf=$fb/cases/managed-list-format/result/managed.list
    if [ "$(case_rc managed-list-format)" -eq 0 ] &&
        [ -f "$mlf" ] &&
        awk -F '\t' '
            $1 == "dynamic" {
                n++
                if (NF != 12) bad = 1
                if ($2 != "600") bad = 1
                if ($3 != "0:0") bad = 1
                if ($4 != "/etc/proxy-egress/config.json") bad = 1
                if ($5 != "/opt/proxy-egress/lib/render.sh") bad = 1
                if ($6 != "render-config-v1") bad = 1
                if ($7 != "relay") bad = 1
                if ($8 != "20808") bad = 1
                if ($9 != "127.0.0.1:10808") bad = 1
                if ($10 != "/etc/proxy-manager/config.json") bad = 1
                if ($11 != "/opt/proxy-egress/config/egress.template.json") bad = 1
                if ($12 != "/var/log/proxy-egress/error.log") bad = 1
            }
            $1 == "file" {
                files++
                if (NF != 4) bad = 1
                if ($3 !~ /^[0-9a-f]{64}$/) bad = 1
            }
            $1 == "dynamic" && $4 == "/etc/proxy-egress/config.json" && $3 ~ /^[0-9a-f]{64}$/ { bad = 1 }
            END { if (n != 1 || files != 5 || bad) exit 1 }
        ' "$mlf"; then
        pass 'managed.list: one 12-field dynamic row for the rendered config, 4-field sha256 rows for files'
    else
        no 'managed.list format' \
            "$(sed -n '/^dynamic/p;/^file/p' "$mlf" 2>/dev/null | tr '\n' '|')"
    fi

    # --purge-logs removes only the log this install created, not the directory
    # tree, and keeps an unknown log file.
    base_env
    export UNINSTALL_AFTER=1 EXTRA_LOG_FILE=1
    export UNINSTALL_ARGS=--purge-logs
    new_case uninstall-purge; run_case uninstall-purge
    if [ "$(cat "$fb/cases/uninstall-purge/result/uninstall.rc")" -eq 0 ] &&
        grep -q ' /var/log/proxy-egress/other.log$' "$fb/cases/uninstall-purge/result/tree" &&
        ! grep -q ' /var/log/proxy-egress/error.log$' "$fb/cases/uninstall-purge/result/tree" &&
        grep -q '/var/log/proxy-egress/other.log' "$fb/cases/uninstall-purge/result/uninstall.err"; then
        pass '--purge-logs removes the log created by this install but keeps an unknown log file'
    else
        no 'uninstall purge' "urc=$(cat "$fb/cases/uninstall-purge/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-purge/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # A hand-made error.log that existed before the install is not claimed: it
    # must not be in managed.list and --purge-logs must leave bytes and mode.
    base_env
    export PREPARE_LOG_FILE=1
    export UNINSTALL_AFTER=1 UNINSTALL_ARGS=--purge-logs
    new_case log-existing; run_case log-existing
    if [ "$(case_rc log-existing)" -eq 0 ] &&
        grep -q 'existing file, not managed' "$fb/cases/log-existing/result/out" &&
        [ "$(cat "$fb/cases/log-existing/result/uninstall.rc")" -eq 0 ] &&
        tree_has log-existing '640 0 0 /var/log/proxy-egress/error.log' &&
        [ "$(cat "$fb/cases/log-existing/result/error.log" 2>/dev/null)" = 'handmade-log' ] &&
        [ -z "$(awk -F '\t' '$1 == "log"' "$fb/cases/log-existing/result/managed.list" 2>/dev/null)" ]; then
        pass 'an existing error.log is not listed as managed and survives --purge-logs with its bytes and mode'
    else
        no 'log existing' "rc=$(case_rc log-existing) urc=$(cat "$fb/cases/log-existing/result/uninstall.rc" 2>/dev/null) $(grep 'error.log' "$fb/cases/log-existing/result/managed.list" 2>/dev/null | tr '\n' '|')"
    fi

    # --manage-existing-log is the explicit takeover: the file is listed and
    # --purge-logs removes it.
    base_env
    export PREPARE_LOG_FILE=1
    export INSTALL_ARGS='--manage-existing-log --no-start'
    export UNINSTALL_AFTER=1 UNINSTALL_ARGS=--purge-logs
    new_case log-managed-flag; run_case log-managed-flag
    if [ "$(case_rc log-managed-flag)" -eq 0 ] &&
        grep -q 'taking over the existing log' "$fb/cases/log-managed-flag/result/err" &&
        grep -q 'log	-	-	/var/log/proxy-egress/error.log' "$fb/cases/log-managed-flag/result/managed.list" &&
        [ "$(cat "$fb/cases/log-managed-flag/result/uninstall.rc")" -eq 0 ] &&
        tree_absent log-managed-flag /var/log/proxy-egress; then
        pass '--manage-existing-log records the existing log and --purge-logs then removes it'
    else
        no 'log managed flag' "rc=$(case_rc log-managed-flag) urc=$(cat "$fb/cases/log-managed-flag/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/log-managed-flag/result/err" 2>/dev/null | tail -n 3 | tr '\n' '|')"
    fi

    # A stop failure that leaves the unit active aborts the uninstall.
    base_env
    export UNINSTALL_AFTER=1 UNINSTALL_ACTIVE=1 FAKE_STOP_RC=1
    new_case uninstall-stop-fail; run_case uninstall-stop-fail
    if [ "$(cat "$fb/cases/uninstall-stop-fail/result/uninstall.rc")" -eq 4 ] &&
        grep -q 'systemctl stop proxy-egress.service failed and the unit is still active' \
            "$fb/cases/uninstall-stop-fail/result/uninstall.err" &&
        tree_has uninstall-stop-fail '755 0 0 /opt/proxy-egress/xray' &&
        tree_has uninstall-stop-fail '600 0 0 /etc/proxy-egress/config.json'; then
        pass 'a failed stop aborts uninstall with exit 4 and leaves every object in place'
    else
        no 'uninstall stop fail' "urc=$(cat "$fb/cases/uninstall-stop-fail/result/uninstall.rc" 2>/dev/null) $(cat "$fb/cases/uninstall-stop-fail/result/uninstall.err" 2>/dev/null | tr '\n' '|')"
    fi

    # -- status.sh exit codes: 0 active+listen+profile, 3 inactive,
    #    4 active-but-degraded, 5 query failed ------------------------------
    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_ACTIVE=1
    export STATUS_SS_LISTEN='LISTEN 0 4096 127.0.0.1:20808 0.0.0.0:*'
    new_case status-active; run_case status-active
    if [ "$(cat "$fb/cases/status-active/result/status.rc")" -eq 0 ] &&
        grep -q '^unit:     active (disabled) \[ok\]$' "$fb/cases/status-active/result/status.out" &&
        grep -q '^checks:   unit=ok listen=ok profile=ok$' "$fb/cases/status-active/result/status.out"; then
        pass 'status.sh exit 0 only when active, loopback listener present and profile readable'
    else
        no 'status active' "rc=$(cat "$fb/cases/status-active/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-active/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1
    new_case status-inactive; run_case status-inactive
    if [ "$(cat "$fb/cases/status-inactive/result/status.rc")" -eq 3 ] &&
        grep -q '^checks:   unit=fail listen=fail profile=ok$' "$fb/cases/status-inactive/result/status.out"; then
        pass 'status.sh exits 3 when the unit is confirmed inactive'
    else
        no 'status inactive' "rc=$(cat "$fb/cases/status-inactive/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-inactive/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_ACTIVE=1
    new_case status-listen-missing; run_case status-listen-missing
    if [ "$(cat "$fb/cases/status-listen-missing/result/status.rc")" -eq 4 ] &&
        grep -q '^listen:   nothing listening on 127.0.0.1:20808 \[fail\]$' "$fb/cases/status-listen-missing/result/status.out" &&
        grep -q '^checks:   unit=ok listen=fail profile=ok$' "$fb/cases/status-listen-missing/result/status.out"; then
        pass 'status.sh exits 4 when active but the loopback listener is missing'
    else
        no 'status listen missing' "rc=$(cat "$fb/cases/status-listen-missing/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-listen-missing/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_FAIL_ACTIVE=1
    new_case status-active-fail; run_case status-active-fail
    if [ "$(cat "$fb/cases/status-active-fail/result/status.rc")" -eq 5 ] &&
        grep -q 'unknown (query failed: systemctl is-active exited 5)' \
            "$fb/cases/status-active-fail/result/status.out" &&
        grep -q '^checks:   unit=unknown ' "$fb/cases/status-active-fail/result/status.out"; then
        pass 'a failing is-active query prints unknown and exits 5'
    else
        no 'status active fail' "rc=$(cat "$fb/cases/status-active-fail/result/status.rc" 2>/dev/null) $(head -n 5 "$fb/cases/status-active-fail/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_FAIL_ENABLED=1
    new_case status-enabled-fail; run_case status-enabled-fail
    if [ "$(cat "$fb/cases/status-enabled-fail/result/status.rc")" -eq 5 ] &&
        grep -q 'unknown (query failed: systemctl is-enabled exited 5)' \
            "$fb/cases/status-enabled-fail/result/status.out"; then
        pass 'a failing is-enabled query prints unknown and exits 5'
    else
        no 'status enabled fail' "rc=$(cat "$fb/cases/status-enabled-fail/result/status.rc" 2>/dev/null) $(head -n 5 "$fb/cases/status-enabled-fail/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_SET_ENABLED=static
    new_case status-static; run_case status-static
    if [ "$(cat "$fb/cases/status-static/result/status.rc")" -eq 3 ] &&
        grep -q '^unit:     inactive (static) \[fail\]$' "$fb/cases/status-static/result/status.out"; then
        pass 'status.sh prints a static unit as static, not as a failed query'
    else
        no 'status static' "rc=$(cat "$fb/cases/status-static/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-static/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_SET_ENABLED=masked
    new_case status-masked; run_case status-masked
    if [ "$(cat "$fb/cases/status-masked/result/status.rc")" -eq 3 ] &&
        grep -q '^unit:     inactive (masked) \[fail\]$' "$fb/cases/status-masked/result/status.out"; then
        pass 'status.sh prints a masked unit as masked, not as disabled'
    else
        no 'status masked' "rc=$(cat "$fb/cases/status-masked/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-masked/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_FAIL_SS=1
    new_case status-ss-fail; run_case status-ss-fail
    if [ "$(cat "$fb/cases/status-ss-fail/result/status.rc")" -eq 5 ] &&
        grep -q 'unknown (query failed: ss exited 1)' \
            "$fb/cases/status-ss-fail/result/status.out" &&
        grep -q '^checks:   unit=fail listen=unknown profile=ok$' \
            "$fb/cases/status-ss-fail/result/status.out"; then
        pass 'a failing ss query prints unknown and exits 5'
    else
        no 'status ss fail' "rc=$(cat "$fb/cases/status-ss-fail/result/status.rc" 2>/dev/null) $(head -n 6 "$fb/cases/status-ss-fail/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    base_env
    export INSTALL_ARGS=--no-start STATUS_RUN=1 STATUS_FAIL_JOURNAL=1
    new_case status-journal-fail; run_case status-journal-fail
    if [ "$(cat "$fb/cases/status-journal-fail/result/status.rc")" -eq 5 ] &&
        grep -q 'unknown (query failed: journalctl exited 1)' \
            "$fb/cases/status-journal-fail/result/status.out"; then
        pass 'a failing journalctl query prints unknown and exits 5'
    else
        no 'status journal fail' "rc=$(cat "$fb/cases/status-journal-fail/result/status.rc" 2>/dev/null) $(head -n 8 "$fb/cases/status-journal-fail/result/status.out" 2>/dev/null | tr '\n' '|')"
    fi

    [ "$fail" -eq 0 ] || {
        printf '%s\n' 'egress package: fault-injection checks failed' >&2
        exit 1
    }
else
    printf '%s\n' 'skip: fault injection needs root and mount namespaces'
fi

# ---- 5. the documented first-install rollback, run on a fake tree ---------
# The runbook's first-install branch deletes an object only when the transaction
# records kind=none *and* attempted. new-manifest alone would also remove
# /var/log/proxy-egress (it carries a `dir` row for it) even when that directory
# pre-dates the install. The snippets are extracted from docs/INSTALL.md and run
# with `root=` pointing at a fake tree, so the test exercises the printed text
# rather than a copy of it.
block() { # SENTINEL — print the first ```sh block after the matching heading
    awk -v pat="$1" '
        $0 ~ pat { seen = 1 }
        seen && /^```sh$/ { on = 1; next }
        on && /^```$/ { exit }
        on { print }
    ' docs/INSTALL.md
}
fstate() { # TXN LABEL KIND MODE UID GID PATH
    printf '%s\t%s\t%s\t%s\t%s\n' "$3" "$4" "$5" "$6" "$7" > "$1/items/$2.state"
}

fi_case() { # NAME LOG_KIND(dir|none)
    rf=$tmp/fi-$1
    froot=$rf/root
    ftxn=$froot/var/lib/proxy-egress/backups/20261206T041500Z.ABCDEF
    fbk=$rf/bk
    rm -rf "$rf"
    mkdir -p "$froot/opt/proxy-egress/lib" "$froot/opt/proxy-egress/config" \
        "$froot/etc/proxy-egress" "$froot/etc/systemd/system" \
        "$froot/etc/proxy-manager" "$froot/var/log" "$froot/var/lib" \
        "$ftxn/items" "$fbk/root" "$rf/bin" "$rf/run" "$rf/tmp"

    cp -p lib/render.sh "$froot/opt/proxy-egress/lib/render.sh"
    cp -p config/egress.template.json "$froot/opt/proxy-egress/config/egress.template.json"
    printf '1.1.0\n' > "$froot/opt/proxy-egress/VERSION"
    printf '#!/bin/sh\nexit 0\n' > "$froot/opt/proxy-egress/xray"
    printf '[Unit]\nDescription=fake\n' > "$froot/etc/systemd/system/proxy-egress.service"
    chmod 0755 "$froot/opt/proxy-egress/xray" "$froot/opt/proxy-egress/lib/render.sh"
    chmod 0644 "$froot/opt/proxy-egress/config/egress.template.json" \
        "$froot/opt/proxy-egress/VERSION" "$froot/etc/systemd/system/proxy-egress.service"
    cp -p "$tmp/ctl/ok.json" "$froot/etc/proxy-manager/config.json"
    chmod 0600 "$froot/etc/proxy-manager/config.json"
    printf '#!/bin/sh\nexit 0\n' > "$rf/bin/xray-stub"
    chmod 0755 "$rf/bin/xray-stub"
    # The rendered config this run wrote, produced by the real renderer.
    PROXY_EGRESS_TEMPLATE="$froot/opt/proxy-egress/config/egress.template.json" \
    PROXY_MANAGER_CONFIG="$froot/etc/proxy-manager/config.json" \
    PROXY_EGRESS_CONFIG="$froot/etc/proxy-egress/config.json" \
    PROXY_EGRESS_PROFILE=relay PROXY_EGRESS_PORT=20808 \
    PROXY_EGRESS_AGENT=127.0.0.1:10808 \
    PROXY_EGRESS_LOG="$froot/var/log/proxy-egress/error.log" \
    PROXY_EGRESS_XRAY="$rf/bin/xray-stub" \
    sh lib/render.sh >"$rf/render.out" 2>"$rf/render.err" || printf 'failed\n' > "$rf/render.failed"

    # The log directory and error.log: either they pre-date this run (dir) or
    # this run created both (none, with a `log` row in the plan).
    if [ "$2" = dir ]; then
        mkdir -p "$froot/var/log/proxy-egress"
        chmod 0700 "$froot/var/log/proxy-egress"
    else
        mkdir -p "$froot/var/log/proxy-egress"
        chmod 0700 "$froot/var/log/proxy-egress"
        printf 'xray started by this run\n' > "$froot/var/log/proxy-egress/error.log"
        chmod 0600 "$froot/var/log/proxy-egress/error.log"
    fi

    mm=$ftxn/new-manifest
    : > "$mm"
    printf 'file\t755\t%s\t%s\n' \
        "$(sha256sum -- "$froot/opt/proxy-egress/xray" | cut -d' ' -f1)" \
        /opt/proxy-egress/xray >> "$mm"
    printf 'file\t755\t%s\t%s\n' \
        "$(sha256sum -- "$froot/opt/proxy-egress/lib/render.sh" | cut -d' ' -f1)" \
        /opt/proxy-egress/lib/render.sh >> "$mm"
    printf 'file\t644\t%s\t%s\n' \
        "$(sha256sum -- "$froot/opt/proxy-egress/config/egress.template.json" | cut -d' ' -f1)" \
        /opt/proxy-egress/config/egress.template.json >> "$mm"
    printf 'file\t644\t%s\t%s\n' \
        "$(sha256sum -- "$froot/opt/proxy-egress/VERSION" | cut -d' ' -f1)" \
        /opt/proxy-egress/VERSION >> "$mm"
    printf 'dynamic\t600\t0:0\t%s\t%s\trender-config-v1\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        /etc/proxy-egress/config.json /opt/proxy-egress/lib/render.sh relay 20808 \
        127.0.0.1:10808 /etc/proxy-manager/config.json \
        /opt/proxy-egress/config/egress.template.json /var/log/proxy-egress/error.log >> "$mm"
    printf 'file\t644\t%s\t%s\n' \
        "$(sha256sum -- "$froot/etc/systemd/system/proxy-egress.service" | cut -d' ' -f1)" \
        /etc/systemd/system/proxy-egress.service >> "$mm"
    if [ "$2" = none ]; then
        printf 'log\t-\t-\t%s\n' /var/log/proxy-egress/error.log >> "$mm"
    fi
    printf 'dir\t755\t-\t%s\n' /opt/proxy-egress/lib >> "$mm"
    printf 'dir\t755\t-\t%s\n' /opt/proxy-egress/config >> "$mm"
    printf 'dir\t755\t-\t%s\n' /opt/proxy-egress >> "$mm"
    printf 'dir\t700\t-\t%s\n' /etc/proxy-egress >> "$mm"
    printf 'dir\t700\t-\t%s\n' /var/log/proxy-egress >> "$mm"
    cp -p "$mm" "$froot/var/lib/proxy-egress/managed.list"
    chmod 0600 "$froot/var/lib/proxy-egress/managed.list"
    printf 'absent\n' > "$fbk/managed-list.state"

    fstate "$ftxn" managed_list none - - - /var/lib/proxy-egress/managed.list
    fstate "$ftxn" backup_root none - - - /var/lib/proxy-egress/backups
    fstate "$ftxn" opt_dir none - - - /opt/proxy-egress
    fstate "$ftxn" opt_lib none - - - /opt/proxy-egress/lib
    fstate "$ftxn" opt_config none - - - /opt/proxy-egress/config
    fstate "$ftxn" opt_xray none - - - /opt/proxy-egress/xray
    fstate "$ftxn" opt_render none - - - /opt/proxy-egress/lib/render.sh
    fstate "$ftxn" opt_template none - - - /opt/proxy-egress/config/egress.template.json
    fstate "$ftxn" version none - - - /opt/proxy-egress/VERSION
    fstate "$ftxn" etc_dir none - - - /etc/proxy-egress
    fstate "$ftxn" etc_config none - - - /etc/proxy-egress/config.json
    if [ "$2" = dir ]; then
        fstate "$ftxn" log_dir dir 700 0 0 /var/log/proxy-egress
    else
        fstate "$ftxn" log_dir none - - - /var/log/proxy-egress
    fi
    fstate "$ftxn" unit none - - - /etc/systemd/system/proxy-egress.service
    printf '%s\n' managed_list backup_root opt_dir opt_lib opt_config opt_xray \
        opt_render opt_template version etc_dir etc_config log_dir unit > "$ftxn/attempted"
    printf 'var_created=yes\nroot_created=yes\n' > "$ftxn/pre"

    cat > "$rf/bin/systemctl" <<'FAKE_RO_SYSTEMCTL'
#!/bin/sh
case ${1:-} in
    disable) exit 0 ;;
    daemon-reload) exit 0 ;;
    show)
        if [ -e "${FAKE_UNIT_PATH:-/nonexistent}" ]; then
            printf 'loaded\n'
        else
            printf 'not-found\n'
        fi
        exit 0
        ;;
    is-enabled)
        if [ -e "${FAKE_UNIT_PATH:-/nonexistent}" ]; then
            printf 'enabled\n'; exit 0
        fi
        printf 'not-found\n'; exit 4
        ;;
esac
exit 0
FAKE_RO_SYSTEMCTL
    chmod 0755 "$rf/bin/systemctl"
    printf '#!/bin/sh\nexit 2\n' > "$rf/run/status.sh"

    {
        block '^#### 恢复前先定位本次事务'
        block '^#### 首次安装分支'
    } | sed -e "s|^bk=/root/egress-upgrade-REPLACE_ME.*|bk=$fbk|" \
        -e "s|^txn=REPLACE_WITH_TRANSACTION_DIR.*|txn=$ftxn|" \
        -e "s|^install_txn_utc=REPLACE_WITH_UTC_OF_THIS_INSTALL.*|install_txn_utc=20261206T041500Z|" \
        -e "s|^root= *\#.*|root=$froot|" > "$rf/rollback.sh"

    ro_rc=0
    ( cd "$rf/run" && PATH="$rf/bin:$PATH" TMPDIR="$rf/tmp" \
        FAKE_UNIT_PATH="$froot/etc/systemd/system/proxy-egress.service" \
        sh "$rf/rollback.sh" >"$rf/out" 2>"$rf/err" ) || ro_rc=$?
    printf '%s\n' "$ro_rc" > "$rf/rc"

    # Objects this run created must be gone in both cases.
    left=
    for p in "$froot/opt/proxy-egress" "$froot/etc/proxy-egress" \
             "$froot/etc/systemd/system/proxy-egress.service" \
             "$froot/var/lib/proxy-egress/managed.list"; do
        if [ -e "$p" ] || [ -L "$p" ]; then left="$left ${p#"$froot"}"; fi
    done
    printf '%s\n' "$left" > "$rf/left"
}

if command -v jq >/dev/null 2>&1; then
    fi_case preexisting dir
    fi_case created none

    rf=$tmp/fi-preexisting
    froot=$rf/root
    ftxn=$froot/var/lib/proxy-egress/backups/20261206T041500Z.ABCDEF
    kept=no
    if [ -d "$froot/var/log/proxy-egress" ] &&
        [ -z "$(ls -A "$froot/var/log/proxy-egress" 2>/dev/null)" ]; then
        kept=yes
    fi
    if [ "$(cat "$rf/rc")" -eq 0 ] && [ "$kept" = yes ] &&
        [ -s "$ftxn/new-manifest" ] &&
        grep -qF 'keep (existed before): /var/log/proxy-egress' "$rf/out" &&
        [ -z "$(cat "$rf/left")" ] && [ -d "$ftxn" ]; then
        pass 'docs first-install rollback: keeps a pre-existing /var/log/proxy-egress and removes only what this run created'
    else
        no 'docs first-install rollback (pre-existing log)' \
            "rc=$(cat "$rf/rc") kept=$kept still_present=$(tr '\n' ' ' < "$rf/left") err=$(head -n 2 "$rf/err" | tr '\n' '|')"
    fi

    rf=$tmp/fi-created
    froot=$rf/root
    if [ "$(cat "$rf/rc")" -eq 0 ] &&
        [ ! -e "$froot/var/log/proxy-egress" ] &&
        [ ! -e "$froot/var/log/proxy-egress/error.log" ] &&
        grep -qF 'removed (log this run created): /var/log/proxy-egress/error.log' "$rf/out" &&
        grep -qF 'removed: /var/log/proxy-egress' "$rf/out" &&
        [ -z "$(cat "$rf/left")" ]; then
        pass 'docs first-install rollback: removes the log file first, then the log directory this run created'
    else
        no 'docs first-install rollback (created log)' \
            "rc=$(cat "$rf/rc") still_present=$(tr '\n' ' ' < "$rf/left") log=$(sed -n '/log/p' "$rf/out" | tr '\n' '|')"
    fi
else
    printf '%s\n' 'skip: the first-install rollback harness needs jq'
fi

finish
