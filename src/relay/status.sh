#!/bin/sh
# Read-only status of the relay installation.
#
#   /opt/proxy-relay/status.sh      (installed copy, preferred)
#   sh status.sh                    (directly from an unpacked package)
#
# install.sh publishes this file to /opt/proxy-relay/status.sh, so the fixed
# path below is the primary source of truth and the operator does not need the
# unpack directory. Only the version lookup falls back to the directory holding
# this script, for a package that is not installed yet.
#
# Prints: unit state, listening socket, config permissions, source filter and
# the most recent warning/error lines. It never writes, starts, stops or
# reloads anything; every command below only reads.
#
# Exit codes: 0 service active, 3 service installed but not active, 4 not
# installed. The text is printed either way.
set -eu
umask 022

CONFIG=/etc/proxy-relay/config.json
UNIT=proxy-relay.service
ETC_DIR=/etc/proxy-relay
OPT_DIR=/opt/proxy-relay
LOG=/var/log/proxy-relay/error.log

[ -d "$OPT_DIR" ] && [ -f "$CONFIG" ] || { printf '%s\n' 'proxy-relay: not installed'; exit 4; }

# VERSION comes from the install tree. Only when this script is run straight
# from an unpacked package is the copy next to it used.
version_file=$OPT_DIR/VERSION
if [ ! -f "$version_file" ]; then
    self_dir=$(CDPATH= cd -P -- "$(dirname -- "$0")" 2>/dev/null && pwd) || self_dir=
    if [ -n "$self_dir" ] && [ -f "$self_dir/VERSION" ]; then
        version_file=$self_dir/VERSION
    fi
fi
version=$(cat "$version_file" 2>/dev/null || printf 'unknown')
port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$CONFIG" | head -n 1)
[ -n "$port" ] || port=unknown

printf 'version:  %s\n' "$version"
printf 'config:   %s\n' "$CONFIG"

if command -v stat >/dev/null 2>&1; then
    printf 'config mode: %s\n' "$(stat -c '%a %U:%G' "$CONFIG" 2>/dev/null || printf 'unknown')"
fi

active=no
if command -v systemctl >/dev/null 2>&1; then
    state=$(systemctl is-active "$UNIT" 2>/dev/null || true)
    [ -n "$state" ] || state=unknown
    enabled_state=$(systemctl is-enabled "$UNIT" 2>/dev/null | head -n 1 || true)
    [ -n "$enabled_state" ] || enabled_state=disabled
    printf 'unit:     %s (%s)\n' "$state" "$enabled_state"
    if [ "$state" = active ]; then
        active=yes
    fi
else
    printf 'unit:     systemctl unavailable\n'
fi

if [ "$port" != unknown ] && command -v ss >/dev/null 2>&1; then
    listen=$(ss -H -lntp "sport = :$port" 2>/dev/null || true)
    if [ -n "$listen" ]; then
        printf 'listen:   %s\n' "$(printf '%s\n' "$listen" | head -n 1)"
    else
        printf 'listen:   nothing on tcp/%s\n' "$port"
    fi
fi

if [ -f "$ETC_DIR/firewall.nft" ]; then
    if command -v nft >/dev/null 2>&1 && nft list table inet proxy_relay >/dev/null 2>&1; then
        printf 'filter:   table inet proxy_relay present (sources limited to --allow-cidr)\n'
    else
        printf 'filter:   ruleset installed but not loaded now (the unit loads it at start)\n'
    fi
else
    printf 'filter:   none (no --allow-cidr was given)\n'
fi

printf 'recent errors:\n'
shown=no
if command -v journalctl >/dev/null 2>&1; then
    out=$(journalctl -u "$UNIT" -n 15 --no-pager -p warning 2>/dev/null || true)
    if [ -n "$out" ]; then
        printf '%s\n' "$out" | sed 's/^/  /'
        shown=yes
    fi
fi
if [ -f "$LOG" ]; then
    out=$(tail -n 10 "$LOG" 2>/dev/null || true)
    if [ -n "$out" ]; then
        printf '%s\n' "$out" | sed 's/^/  /'
        shown=yes
    fi
fi
[ "$shown" = yes ] || printf '  none\n'

if [ "$active" = yes ]; then
    exit 0
fi
exit 3
