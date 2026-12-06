#!/bin/sh
# DEPRECATED: superseded by core/apply-v11.sh (v1.1).
#
# The legacy transaction core has been removed: the old directory lock, the
# migration marker, the external rollback hook and the .ready/.attempted inbox
# protocol are all gone. No unit or entry point calls this file any more:
# bin/apply.sh executes core/apply-v11.sh directly. The path is kept only so an
# operator sees an explicit, stable error instead of a missing file.
printf '%s\n' 'apply: deprecated; use bin/apply.sh (core/apply-v11.sh)' >&2
exit 2
