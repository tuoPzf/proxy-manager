#!/bin/sh
# Fake ssh for the stage-A tests: log argv, then run the remote command locally.
# The last argument is the command string the real ssh would hand to the remote
# shell; everything before it is connection/option noise.
LOG=${FAKE_TRANSPORT_LOG:-/dev/null}
printf 'SSH' >> "$LOG"
for a in "$@"; do printf '\t%s' "$a" >> "$LOG"; done
printf '\n' >> "$LOG"
prev= last=
for a in "$@"; do prev=$last; last=$a; done
[ -n "$last" ] || exit 255
if [ "${FAKE_SSH_FAIL:-}" = 1 ]; then exit 255; fi
# Fault injection for the device-side commit step only (the command that runs
# .publish.sh). Used to prove post-commit disconnects are committed-unknown.
case $last in
    *publish.sh*)
        # Post-commit disconnect: really run the device-side commit first (so
        # bundle.json / the marker lands), then throw the response away and
        # report a connection reset. The controller cannot prove whether the
        # commit finished, which is exactly the committed-unknown case.
        if [ "${FAKE_SSH_COMMIT_THEN_DROP:-}" = 1 ]; then
            sh -c "$last" >/dev/null 2>&1
            printf 'Connection reset by peer\n' >&2
            exit 255
        fi
        if [ -n "${FAKE_SSH_EMIT:-}" ]; then
            printf '%s\n' "$FAKE_SSH_EMIT" >&2
            exit 1
        fi
        if [ "${FAKE_SSH_FAIL_COMMIT:-}" = 1 ]; then exit 255; fi
        if [ "${FAKE_SSH_EMPTY_COMMIT:-}" = 1 ]; then exit 0; fi
        ;;
esac
exec sh -c "$last"
