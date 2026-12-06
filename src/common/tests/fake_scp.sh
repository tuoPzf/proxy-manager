#!/bin/sh
# Fake scp for the stage-A tests: log argv, then copy the single local file to
# the local path behind user@host:<path>.
LOG=${FAKE_TRANSPORT_LOG:-/dev/null}
printf 'SCP' >> "$LOG"
for a in "$@"; do printf '\t%s' "$a" >> "$LOG"; done
printf '\n' >> "$LOG"
prev= last=
for a in "$@"; do prev=$last; last=$a; done
[ -n "$last" ] && [ -n "$prev" ] || exit 255
case $last in *:*) remote=${last#*:} ;; *) exit 255 ;; esac
[ -f "$prev" ] || exit 255
if [ "${FAKE_SCP_FAIL:-}" = 1 ]; then exit 255; fi
cp -f -- "$prev" "$remote" || exit 255
exit 0
