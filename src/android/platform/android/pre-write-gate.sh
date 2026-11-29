#!/system/bin/sh
# The last platform check before core/apply.sh replaces the base config.
#
# The regular path refuses a conflicting foreign Xray. The optional legacy
# transition (platform/android/legacy/migrate.sh) exports PLATFORM_MIGRATION_*
# for its own run; only in that case is the legacy stop invoked here, after the
# candidate was sampled, built and tested.
set -eu
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
conf_load "$root/config/android.conf"
conf_export
[ "$#" -eq 0 ] && [ "$adapter" = "$PACKAGE_DIR/platform/android" ] && [ "$(id -u)" = 0 ] || exit 1
migration_marker=${PLATFORM_MIGRATION_MARKER:-}
if [ -n "$migration_marker" ]; then
    [ "$migration_marker" = "$STATE/migration.json" ] || {
        printf '%s\n' 'platform-gate-migration-marker' >&2; exit 1; }
    [ -e "$STATE/migration.json" ] && [ ! -L "$STATE/migration.json" ] || {
        printf '%s\n' 'platform-gate-migration-marker-missing' >&2; exit 1; }
    gate_token=$("$JQ_BIN" -r 'if type=="object" then (.token // "") else "" end' "$STATE/migration.json" 2>/dev/null) || gate_token=
    [ -n "$gate_token" ] && [ "$gate_token" = "${PLATFORM_MIGRATION_TOKEN:-}" ] || {
        printf '%s\n' 'platform-gate-migration-token' >&2; exit 1; }
    "$ANDROID_SH" "$adapter/legacy/migrate.sh" stop-legacy >/dev/null || {
        printf '%s\n' 'platform-gate-stop-legacy-failed' >&2; exit 1; }
elif migration_pending; then
    # A marker without the exported migration authority means the transition
    # must be settled by the legacy tool; a regular apply must not replace the
    # base behind it.
    printf '%s\n' 'platform-gate-migration-pending' >&2
    exit 1
fi
xray_conflicts_clear || { printf '%s\n' 'platform-gate-conflicting-xray' >&2; exit 1; }
