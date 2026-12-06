#!/bin/sh
# DEPRECATED: superseded by core/apply-v11.sh (v1.1).
#
# The legacy transaction core has been removed: the old directory lock, the
# durable pending marker, the migration marker, the external rollback hook and
# the old inbox ready/attempted protocol are all gone. No unit or entry point
# calls this file any more: bin/apply.sh executes core/apply-v11.sh directly and
# every package ships this path only so an operator sees an explicit, stable
# error instead of a missing file.
#
# Nothing here reads, writes or moves an inbox marker; a bundle is claimed by
# the presence of its own bundle.json (core/apply-v11.sh).
printf '%s\n' 'apply: deprecated; use bin/apply.sh (core/apply-v11.sh)' >&2
exit 2
