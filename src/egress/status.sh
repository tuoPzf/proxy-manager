#!/bin/sh
# Read-only status of the egress installation.
#
#   sh status.sh
#
# Prints: version, unit state, the loopback listener, the relay profile the
# unit renders from, whether the controller configuration is readable, and the
# most recent warning/error lines. It never writes, starts, stops or reloads
# anything; every command below only reads.
#
# Health is reported per item as `ok`, `fail` or `unknown`. `unknown` means the
# query itself failed (or could not be run); it is never rendered as a definite
# "disabled"/"nothing listening"/"none". The enable state is printed exactly as
# systemd answers it: only `enabled`/`enabled-runtime` (exit 0) and `disabled`
# (exit 1) are the two definitive words; `masked`, `static`, `indirect`,
# `generated` and `transient` are printed as observed and are never rewritten to
# "disabled".
#
# A `0` exit means exactly three things together: the service is active, it is
# listening on 127.0.0.1:<port>, and the relay profile is readable. It does NOT
# prove the egress IP, the upstream authentication or the subscription chain;
# see docs/INSTALL.md §5 for the independent egress check.
#
# Exit codes:
#   0  active AND listening on 127.0.0.1:<port> AND profile readable
#   2  not installed (the fixed paths are absent)
#   3  installed, but not active (observed)
#   4  active, but the loopback listener is missing or the profile is unreadable
#   5  at least one query failed; the affected item says `unknown`
set -eu
umask 022

CONFIG=/etc/proxy-egress/config.json
OPT_DIR=/opt/proxy-egress
ETC_DIR=/etc/proxy-egress
UNIT_FILE=/etc/systemd/system/proxy-egress.service
LOG=/var/log/proxy-egress/error.log
UNIT=proxy-egress.service

[ -d "$OPT_DIR" ] && [ -f "$CONFIG" ] || { printf '%s\n' 'proxy-egress: not installed'; exit 2; }

query_failed=no
unit_state=unknown
listen_state=unknown
profile_state=unknown

if version=$(cat "$OPT_DIR/VERSION" 2>/dev/null); then
    [ -n "$version" ] || { version='unknown (query failed: VERSION is empty)'; query_failed=yes; }
else
    version='unknown (query failed: VERSION is unreadable)'
    query_failed=yes
fi
port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$CONFIG" | head -n 1)
[ -n "$port" ] || port=unknown

printf 'version:  %s\n' "$version"
printf 'config:   %s\n' "$CONFIG"

if command -v stat >/dev/null 2>&1; then
    if mode=$(stat -c '%a %U:%G' "$CONFIG" 2>/dev/null); then
        printf 'config mode: %s\n' "$mode"
    else
        printf 'config mode: unknown (query failed: stat exited non-zero)\n'
        query_failed=yes
    fi
fi

# The profile name and the controller path are not secrets; both are written
# into the unit by install.sh as Environment= lines.
profile=$(sed -n 's/^Environment=PROXY_EGRESS_PROFILE=//p' "$UNIT_FILE" 2>/dev/null | head -n 1)
ctl=$(sed -n 's/^Environment=PROXY_MANAGER_CONFIG=//p' "$UNIT_FILE" 2>/dev/null | head -n 1)
[ -n "$profile" ] || profile=unknown
[ -n "$ctl" ] || ctl=unknown
profile_detail='not checked'
if [ ! -r "$UNIT_FILE" ]; then
    # Without the unit we cannot find the profile at all: an unreadable query,
    # not a definite "profile missing".
    profile_state=unknown
    profile_detail="unit file $UNIT_FILE is not readable"
    query_failed=yes
elif [ "$profile" = unknown ] || [ "$ctl" = unknown ]; then
    # The unit is readable but does not record where the profile lives: a
    # definite installation defect, so `fail`, not `unknown`.
    profile_state=fail
    profile_detail='unit does not record the profile/controller path'
elif [ ! -r "$ctl" ]; then
    profile_state=fail
    profile_detail="controller config $ctl is not readable"
elif ! command -v jq >/dev/null 2>&1; then
    profile_state=unknown
    profile_detail='jq unavailable; cannot check the profile'
    query_failed=yes
elif jq -e --arg p "$profile" '.relay.profiles[$p] != null' "$ctl" >/dev/null 2>&1; then
    profile_state=ok
    profile_detail='controller config readable, profile present'
else
    profile_state=fail
    profile_detail='profile absent or controller config malformed'
fi
printf 'profile:  %s (%s) [%s]\n' "$profile" "$profile_detail" "$profile_state"

active=no
if command -v systemctl >/dev/null 2>&1; then
    active_rc=0
    state=$(systemctl is-active "$UNIT" 2>/dev/null) || active_rc=$?
    case $active_rc in
        0)
            if [ -z "$state" ]; then
                state='unknown (query failed: systemctl is-active produced no output)'
                unit_state=unknown
                query_failed=yes
            elif [ "$state" = active ]; then
                active=yes
                unit_state=ok
            else
                unit_state=fail
            fi
            ;;
        3)
            [ -n "$state" ] || state=inactive
            unit_state=fail
            ;;
        *)
            state=$(printf 'unknown (query failed: systemctl is-active exited %s)' "$active_rc")
            unit_state=unknown
            query_failed=yes
            ;;
    esac

    enabled_rc=0
    enabled_state=$(systemctl is-enabled "$UNIT" 2>/dev/null) || enabled_rc=$?
    case "$enabled_rc:$enabled_state" in
        0:enabled|0:enabled-runtime) : ;;
        1:disabled) : ;;
        4:not-found) : ;;
        0:?*|1:?*|4:?*)
            # masked/static/indirect/generated/transient are real answers, not
            # query failures: print them as observed. They are not "disabled",
            # so they are never reported with that word.
            :
            ;;
        *)
            enabled_state=$(printf 'unknown (query failed: systemctl is-enabled exited %s)' "$enabled_rc")
            query_failed=yes
            ;;
    esac
    printf 'unit:     %s (%s) [%s]\n' "$state" "$enabled_state" "$unit_state"
else
    printf 'unit:     unknown (query failed: systemctl unavailable) [unknown]\n'
    unit_state=unknown
    query_failed=yes
fi

# The listener must be on the loopback address the renderer pins: 0.0.0.0:port
# is NOT the same thing and must never be reported as healthy.
listen_detail='not checked'
if [ "$port" = unknown ]; then
    listen_detail='unknown (query failed: port could not be read from the config)'
    listen_state=unknown
    query_failed=yes
elif ! command -v ss >/dev/null 2>&1; then
    listen_detail='unknown (query failed: ss unavailable)'
    listen_state=unknown
    query_failed=yes
else
    ss_rc=0
    listen_out=$(ss -lnt 2>/dev/null) || ss_rc=$?
    if [ "$ss_rc" -ne 0 ]; then
        listen_detail=$(printf 'unknown (query failed: ss exited %s)' "$ss_rc")
        listen_state=unknown
        query_failed=yes
    else
        # Field 4 of `ss -lnt` is Local Address:Port. Match the loopback
        # address and the exact port; a wildcard bind is not the same listener.
        hit=$(printf '%s\n' "$listen_out" |
            awk -v p=":$port" 'NR > 1 && $4 ~ ("^127\\.0\\.0\\.1" p "$") { print $4; exit }')
        if [ -n "$hit" ]; then
            listen_state=ok
            listen_detail=$hit
        else
            listen_state=fail
            listen_detail=$(printf 'nothing listening on 127.0.0.1:%s' "$port")
        fi
    fi
fi
printf 'listen:   %s [%s]\n' "$listen_detail" "$listen_state"

printf 'checks:   unit=%s listen=%s profile=%s\n' "$unit_state" "$listen_state" "$profile_state"

printf 'recent errors:\n'
shown=no
if command -v journalctl >/dev/null 2>&1; then
    journal_rc=0
    out=$(journalctl -u "$UNIT" -n 15 --no-pager -p warning 2>/dev/null) || journal_rc=$?
    if [ "$journal_rc" -ne 0 ]; then
        printf '  unknown (query failed: journalctl exited %s)\n' "$journal_rc"
        query_failed=yes
        shown=yes
    elif [ -n "$out" ]; then
        printf '%s\n' "$out" | sed 's/^/  /'
        shown=yes
    fi
fi
if [ -f "$LOG" ]; then
    tail_rc=0
    out=$(tail -n 10 "$LOG" 2>/dev/null) || tail_rc=$?
    if [ "$tail_rc" -ne 0 ]; then
        printf '  unknown (query failed: tail exited %s)\n' "$tail_rc"
        query_failed=yes
        shown=yes
    elif [ -n "$out" ]; then
        printf '%s\n' "$out" | sed 's/^/  /'
        shown=yes
    fi
fi
[ "$shown" = yes ] || printf '  none\n'

if [ "$query_failed" = yes ]; then
    exit 5
fi
if [ "$unit_state" != ok ]; then
    exit 3
fi
if [ "$listen_state" = ok ] && [ "$profile_state" = ok ]; then
    exit 0
fi
exit 4
