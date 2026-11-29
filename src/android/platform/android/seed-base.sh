#!/system/bin/sh
# Seed the package base config.
#
# Two sources, one target ($CONFIG), never a foreign file:
#   * default: the legacy active generation. The legacy handoff retires and
#     deletes whole generation directories, so the package keeps its own copy
#     and rewrites the log paths into its log directory. The generation
#     directory is never written to.
#   * --skeleton: the minimal base a machine with no legacy system needs. It is
#     what lets a fresh install start the guard; the first apply then grows the
#     managed nodes and rules from the pushed snapshot.
#
# Usage: seed-base.sh [--check] [--replace]
#        seed-base.sh --skeleton [--replace]
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
conf_load "$root/config/android.conf"
conf_export

usage() {
    printf '%s\n' 'Usage: seed-base.sh [--check] [--replace]' \
        '       seed-base.sh --skeleton [--replace]' >&2
    exit 2
}
conclusion() { printf '%s\n' "$1"; }
refuse() { printf 'refused:%s\n' "$1"; exit 1; }
# Operator hints go to stderr so stdout stays the single conclusion line.
note() { printf 'seed-base: %s\n' "$*" >&2; }

check=no
replace=no
skeleton=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --check)
            if [ "$check" = yes ]; then usage; fi
            check=yes ;;
        --replace)
            if [ "$replace" = yes ]; then usage; fi
            replace=yes ;;
        --skeleton)
            if [ "$skeleton" = yes ]; then usage; fi
            skeleton=yes ;;
        *) usage ;;
    esac
    shift
done
if [ "$check" = yes ] && [ "$replace" = yes ]; then usage; fi
# --check both sources by itself; asking for a generated skeleton and a check in
# the same run is ambiguous.
if [ "$skeleton" = yes ] && [ "$check" = yes ]; then usage; fi

if [ "$(id -u)" != 0 ]; then refuse not-root; fi
private_dir "$STATE" || refuse invalid-state-directory
private_dir "$LOG_DIR" || refuse invalid-log-directory

handoff=$PHONE_ROOT/pool/state/handoff
active=$handoff/active.json

legacy_present() { regular "$active"; }

# Validates the legacy active generation end to end and sets generation,
# gen_token and runtime. It must run in this shell, not in a substitution: a
# refusal exits and its keyword has to reach stdout. Every historical refusal
# keyword is preserved - this is the same chain the package used before the
# skeleton existed.
legacy_generation() {
    # 1. active.json must be a private root-owned regular file.
    regular "$active" || refuse missing-active-generation
    [ "$(bb stat -c '%a:%u' "$active")" = '600:0' ] || refuse active-generation-not-private

    # 2. generation must be the canonical absolute path of one 32-hex token.
    generation=$("$JQ_BIN" -er '.generation | select(type == "string")' "$active" 2>/dev/null) ||
        refuse invalid-active-json
    case $generation in
        "$handoff"/generations/*) ;;
        *) refuse generation-outside-handoff ;;
    esac
    gen_token=${generation##*/}
    case $gen_token in
        ''|*[!0-9a-f]*) refuse invalid-generation-token ;;
    esac
    [ "${#gen_token}" = 32 ] || refuse invalid-generation-token
    [ "$generation" = "$handoff/generations/$gen_token" ] || refuse generation-not-canonical

    # 3. the generation is a real directory, never a symlink.
    [ -d "$generation" ] && [ ! -L "$generation" ] || refuse generation-not-directory

    # 4. descriptor must describe slot b with the package's fixed ports.
    descriptor=$generation/descriptor.json
    regular "$descriptor" || refuse missing-descriptor
    if ! "$JQ_BIN" -e --arg t "$gen_token" \
            --argjson socks "$SOCKS_PORT" --argjson http "$HTTP_PORT" \
            --argjson health "$HEALTH_PORT" --argjson tproxy "$TPROXY_PORT" '
            .schema == 1 and .token == $t and .slot == "b" and
            .ports == {socks:$socks,http:$http,health:$health,tproxy:$tproxy}
        ' "$descriptor" >/dev/null 2>&1; then
        refuse descriptor-mismatch
    fi

    # 5. logical.json must hash to the value the descriptor pinned.
    logical=$generation/logical.json
    regular "$logical" || refuse missing-logical
    digest=$(bb sha256sum "$logical") || refuse logical-hash-failed
    digest=${digest%% *}
    want=$("$JQ_BIN" -er '.logical_sha256 | select(type == "string")' "$descriptor" 2>/dev/null) ||
        refuse invalid-descriptor
    [ "$digest" = "$want" ] || refuse logical-hash-mismatch

    # 6. the recorded process must have run this generation's runtime.json.
    runtime=$generation/runtime.json
    process=$generation/process.json
    regular "$runtime" || refuse missing-runtime
    regular "$process" || refuse missing-process-record
    config_path=$("$JQ_BIN" -er '.config_path | select(type == "string")' "$process" 2>/dev/null) ||
        refuse invalid-process-record
    [ "$config_path" = "$runtime" ] || refuse process-config-mismatch
}

# Rewrite only the two log destinations; ports, inbounds and routing stay as
# the legacy runtime produced them.
rewrite() { # RUNTIME-FILE
    "$JQ_BIN" -e --arg directory "$LOG_DIR" '
        if type != "object" then error("invalid-runtime")
        elif (.log != null and (.log | type) != "object") then error("invalid-log")
        else
            (if .log.error != null and .log.error != "none"
             then .log.error = ($directory + "/error.log") else . end)
            | (if .log.access != null and .log.access != "none"
               then .log.access = ($directory + "/access.log") else . end)
        end
    ' "$1"
}

# The skeleton is deterministic: same ports and log directory produce the same
# bytes, so --check can compare a live base against it.
skeleton_json() {
    "$JQ_BIN" -n \
        --arg log "$LOG_DIR" \
        --argjson socks "$SOCKS_PORT" \
        --argjson http "$HTTP_PORT" \
        --argjson health "$HEALTH_PORT" \
        --argjson tproxy "$TPROXY_PORT" '
        def sniff: {enabled:true, destOverride:["http","tls","quic"]};
        def tproxy_in($tag; $host): {
            tag:$tag, listen:host, port:$tproxy, protocol:"dokodemo-door",
            settings:{network:"tcp,udp", followRedirect:true},
            sniffing:sniff,
            streamSettings:{sockopt:{tproxy:"tproxy"}}};
        {
          log:{loglevel:"warning",
               error:($log + "/error.log"),
               access:($log + "/access.log")},
          dns:{servers:[], hosts:{}},
          inbounds:[
            {tag:"socks", listen:"127.0.0.1", port:$socks, protocol:"socks",
             settings:{auth:"noauth", udp:true}, sniffing:sniff},
            {tag:"http", listen:"127.0.0.1", port:$http, protocol:"http"},
            {tag:"pm-health-socks", listen:"127.0.0.1", port:$health,
             protocol:"socks", settings:{auth:"noauth", udp:false}},
            tproxy_in("transparent-v4"; "127.0.0.1"),
            tproxy_in("transparent-v6"; "::1")
          ],
          outbounds:[
            {tag:"direct", protocol:"freedom", settings:{}},
            {tag:"blocked", protocol:"blackhole", settings:{}},
            # Owner rules on the device entry route DNS to this tag.
            {tag:"dns-out", protocol:"dns", settings:{}}
          ],
          routing:{rules:[]}
        }'
}

xray_test() { # CONFIG-FILE
    # Xray picks the config format from the file extension, so a staging name
    # that is not *.json is tested through a private .json copy of the bytes.
    xt_src=$1
    xt_tmp=
    case $xt_src in
        *.json) ;;
        *)
            # BusyBox mktemp accepts only a trailing X run, so the .json
            # suffix is added by a second rename.
            xt_stage=$(bb mktemp "$STATE/.xray-test.XXXXXXXX") || return 1
            xt_tmp=$xt_stage.json
            if ! bb mv -fT -- "$xt_stage" "$xt_tmp" || ! bb cp -- "$xt_src" "$xt_tmp"; then
                bb rm -f -- "$xt_stage" "$xt_tmp"
                return 1
            fi
            xt_src=$xt_tmp ;;
    esac
    XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR
    export XRAY_LOCATION_ASSET
    "$XRAY_BIN" run -test -config "$xt_src" >/dev/null 2>&1
    xt_rc=$?
    [ -z "$xt_tmp" ] || bb rm -f -- "$xt_tmp"
    return "$xt_rc"
}

# The five inbounds the runtime binds, the two baseline outbounds and the empty
# rule list: a config that fails this must never become the package base.
skeleton_verify() { # CONFIG-FILE
    "$JQ_BIN" -e \
        --argjson socks "$SOCKS_PORT" \
        --argjson http "$HTTP_PORT" \
        --argjson health "$HEALTH_PORT" \
        --argjson tproxy "$TPROXY_PORT" '
        def once(cond): [.inbounds[] | select(cond)] | length == 1;
        def once_out(cond): [.outbounds[] | select(cond)] | length == 1;
        (.inbounds | type) == "array" and (.inbounds | length) == 5 and
        once(.tag == "socks" and .listen == "127.0.0.1" and .port == $socks and
             .protocol == "socks") and
        once(.tag == "http" and .listen == "127.0.0.1" and .port == $http and
             .protocol == "http") and
        once(.tag == "pm-health-socks" and .listen == "127.0.0.1" and
             .port == $health and .protocol == "socks" and
             .settings.auth == "noauth" and .settings.udp == false) and
        once(.tag == "transparent-v4" and .listen == "127.0.0.1" and
             .port == $tproxy and .protocol == "dokodemo-door" and
             .settings.followRedirect == true and
             (.settings.network | test("tcp")) and (.settings.network | test("udp")) and
             .streamSettings.sockopt.tproxy == "tproxy") and
        once(.tag == "transparent-v6" and .listen == "::1" and
             .port == $tproxy and .protocol == "dokodemo-door" and
             .settings.followRedirect == true and
             (.settings.network | test("tcp")) and (.settings.network | test("udp")) and
             .streamSettings.sockopt.tproxy == "tproxy") and
        once_out(.tag == "direct" and .protocol == "freedom") and
        once_out(.tag == "blocked" and .protocol == "blackhole") and
        (.routing.rules | type) == "array" and (.routing.rules | length) == 0
    ' "$1" >/dev/null 2>&1
}

# Publishes one staged document. Returns 3 when the bytes already match, so the
# caller prints `unchanged` instead of rewriting an identical file.
commit_base() { # STAGED-FILE
    if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
        regular "$CONFIG" || refuse base-config-not-regular
        if bb cmp -s "$1" "$CONFIG"; then return 3; fi
        if [ "$replace" = no ]; then refuse base-config-exists; fi
        # Replacing is only allowed for a seeded package: the marker proves this
        # path belongs to the installed package rather than a foreign config.
        regular "$STATE/package-owned" || refuse replace-not-package-owned
    fi
    bb mv -fT -- "$1" "$CONFIG" || refuse publish-failed
    regular "$CONFIG" || refuse publish-verify-failed
    [ "$(bb stat -c '%a:%u' "$CONFIG")" = '600:0' ] || refuse publish-verify-failed
    bb sync 2>/dev/null || true
}

stage_file() { # sets $new; runs in this shell so a refusal keeps its keyword
    stage_token=$(bb tr -d '-' < /proc/sys/kernel/random/uuid) || refuse random-token-failed
    case $stage_token in
        ''|*[!0-9a-f]*) refuse random-token-failed ;;
    esac
    [ "${#stage_token}" = 32 ] || refuse random-token-failed
    new=$STATE/base-config.json.new-$stage_token
    absent "$new" || refuse staging-conflict
}

seed_skeleton() {
    stage_file
    trap 'bb rm -f -- "$new"' 0
    trap 'exit 1' HUP INT TERM
    skeleton_json > "$new" || refuse write-failed
    # Self-check before publish. A rejected config leaves nothing behind: the
    # staged file is removed by the trap and $CONFIG is never touched.
    xray_test "$new" || refuse skeleton-xray-test-failed
    skeleton_verify "$new" || refuse skeleton-shape-mismatch
    bb chmod 600 "$new" || refuse staging-mode-failed
    bb chown 0:0 "$new" || refuse staging-owner-failed
    [ "$(bb stat -c '%a:%u' "$new")" = '600:0' ] || refuse staging-verify-failed
    cb_rc=0
    commit_base "$new" || cb_rc=$?
    case $cb_rc in
        0) conclusion seeded ;;
        3) conclusion unchanged ;;
        *) exit 1 ;;
    esac
}

seed_legacy() {
    legacy_generation
    stage_file
    trap 'bb rm -f -- "$new"' 0
    trap 'exit 1' HUP INT TERM
    rewrite "$runtime" > "$new" || refuse write-failed
    bb chmod 600 "$new" || refuse staging-mode-failed
    bb chown 0:0 "$new" || refuse staging-owner-failed
    [ "$(bb stat -c '%a:%u' "$new")" = '600:0' ] || refuse staging-verify-failed
    cb_rc=0
    commit_base "$new" || cb_rc=$?
    case $cb_rc in
        0) conclusion seeded ;;
        3) conclusion unchanged ;;
        *) exit 1 ;;
    esac
}

check_base() {
    if legacy_present; then
        legacy_generation
        expected=$(rewrite "$runtime") || refuse invalid-runtime
        if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
            regular "$CONFIG" || refuse base-config-not-regular
            if printf '%s\n' "$expected" | bb cmp -s - "$CONFIG"; then
                base_state=same
            else
                base_state=different
            fi
        else
            base_state=absent
        fi
        conclusion "check-ok generation=$gen_token base=$base_state"
        exit 0
    fi
    # No legacy system here: the skeleton is the only source this base can have
    # come from, and there is nothing to check without a base at all.
    if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
        regular "$CONFIG" || refuse base-config-not-regular
        if skeleton_json | bb cmp -s - "$CONFIG"; then
            base_state=same
        else
            base_state=different
        fi
    else
        refuse missing-base-config
    fi
    conclusion "check-ok source=skeleton base=$base_state"
    exit 0
}

if [ "$skeleton" = yes ]; then
    seed_skeleton
    exit 0
fi
if [ "$check" = yes ]; then
    check_base
fi
if ! legacy_present; then
    note 'no legacy active generation on this machine; a new machine needs: seed-base.sh --skeleton'
    refuse missing-active-generation
fi
seed_legacy
