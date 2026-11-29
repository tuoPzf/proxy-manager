"""Single source of truth for the distributor wire contract.

This module holds every fixed vocabulary, exit code, file name and probe marker
the controller, the POSIX publishers, the Windows publisher and the manager
scripts share. It must stay importable with the standard library only:
``lib/generate.py`` imports it to produce the shell and PowerShell copies, and
``install.sh`` imports it indirectly through ``lib/config.py``.

Rules for this file:

* Protocol only. No installation path, state directory, inventory, device
  package root, schedule or any other host-specific value lives here: all of
  them are keys of ``config/config.example.json`` and are validated by
  ``config/config.schema.json``. A host value in this module would be a bug.
* Shell and PowerShell code never repeat these literals. They source the
  generated files under ``lib/generated`` instead, and ``lib/generate.py
  --check`` fails the build when those files drift from this module.
"""

SCHEMA_VERSION = 1
PACKAGE_NAME = 'proxy-distributor'

#: Snapshot identity: ``v<version>-<12 hex chars of the content hash>``.
SNAPSHOT_ID_RE = r'v[0-9]+-[0-9a-f]{12}'
SNAPSHOT_ID_HASH_LEN = 12
SNAPSHOT_CONTENT_SCHEMA = 1
VERSION_MAX_DIGITS = 9
VERSION_LIMIT = 10 ** VERSION_MAX_DIGITS
CONTROLLER_PARALLEL_MAX = 3

#: Device id, host name, source id and error token shapes used for defence in
#: depth before any value is written to a journal or a receipt.
DEVICE_ID_RE = r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}'
HOST_RE = r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}'
SOURCE_ID_RE = r'[a-z][a-z0-9_]{0,30}'
ERROR_TOKEN_RE = r'[a-z][a-z0-9-]{0,127}'
SHA256_RE = r'[0-9a-fA-F]{64}'
PLATFORMS = ('linux', 'android', 'windows')

#: Process exit codes. 10 exists only for the Windows publisher, which has
#: already committed the bundle and reports an open local cleanup.
EXIT_OK = 0
EXIT_FAILED = 1
EXIT_CONFIG = 2
EXIT_BUSY = 75
EXIT_CLEANUP = 10
EXIT_TERMINATED = 143

#: Journal status vocabulary. A run is recorded once per run id; nothing else
#: may appear in ``journal.json``.
JOURNAL_STATUSES = ('in_progress', 'success', 'degraded', 'failed', 'busy', 'terminated')
JOURNAL_MODES = ('fetch', 'apply')

#: ``last_result`` values written by the device-side agent. The publisher
#: clears ``inbox/.attempted`` only for these, and exits busy otherwise, so a
#: half-applied previous round can never be published over.
TERMINAL_APPLY = ('applied', 'applied-degraded', 'failed', 'skipped', 'disabled')

#: ``last_result`` values that let a round count as successful end to end.
ACCEPTED_APPLY = ('applied', 'applied-degraded', 'skipped')

#: ``last_result`` values the observer accepts as a final verdict. Everything
#: else keeps the wait open until the deadline; a final failure is stored as
#: ``failed`` in the receipt.
FAILED_APPLY = ('failed', 'rolled-back', 'rollback-unconfirmed',
                'pending-cleanup-unconfirmed', 'commit-cleanup-unconfirmed')
OBSERVED_APPLY = ACCEPTED_APPLY + FAILED_APPLY

#: Values the controller may store in a receipt.
RECEIPT_PUBLISH_STATUS = ('published', 'failed', 'unknown')
RECEIPT_APPLY_STATUS = ('applied', 'applied-degraded', 'skipped', 'failed', 'unknown')

#: Snapshot build failure vocabulary. ``lib/snapshot.py`` emits exactly these
#: as ``distributor: <code>``; the controller folds anything else to
#: ``internal-error``.
SNAPSHOT_ERRORS = frozenset((
    'arguments', 'devices-ref-forbidden', 'internal-error', 'invalid-devices',
    'invalid-generated-snapshot', 'invalid-measurements', 'invalid-publication',
    'invalid-rules', 'invalid-source', 'invalid-source-id', 'invalid-tag',
    'invalid-version', 'local-device-unavailable', 'merge-failed',
    'missing-directory', 'missing-version-file', 'no-eligible-nodes',
    'no-nodes', 'no-sources', 'publish', 'publish-stage', 'rank-failed',
    'sampling-fault', 'selection-failed', 'staging-failed',
    'unsafe-output-directory', 'version-exhausted', 'version-lock-failed',
    'version-write'))

#: Per-source failure buckets written by the fetch stage.
SOURCE_REASONS = frozenset(('download-failed', 'parse-failed', 'schema-invalid',
                            'shrunk', 'internal-stage-error', 'unknown'))

#: Publisher contract. A publisher may print at most one bounded token after
#: the literal; anything else is reduced to ``publish-failed`` by the
#: controller, so receipts never carry remote text.
PUBLISH_ERROR_LITERAL = 'PUBLISH-ERROR:'
PUBLISH_ERROR_TOKENS = frozenset((
    'publish-interrupted', 'restore-unconfirmed', 'stage-owner-set-failed',
    'stage-acl-invalid', 'backup-exists', 'inbox-busy', 'stage-invalid',
    'publish-failed'))
PUBLISH_ERROR_TOKEN_RE = r'(?<![A-Za-z0-9_-])PUBLISH-ERROR:([a-z][a-z0-9-]{0,47})(?![A-Za-z0-9_-])'
PUBLISH_WARN_LITERAL = 'PUBLISH-WARN:cleanup-unconfirmed'

#: Receipt/observe probe markers. The device prints one line per marker; the
#: controller parses only these, never free-form output.
RECEIPT_MARKER = 'PROXY_RECEIPT:'
RECEIPT_HASH_MARKER = 'PROXY_HASH:'
OBSERVE_TIMEOUT_S = 60
PUBLISH_TIMEOUT_S = 300
STOP_GRACE_S = 5
DISTRIBUTION_GRACE_S = 30
POLL_INTERVAL_S = 0.2
WAIT_POLL_S = 5

#: Device package layout shared by both sides. The installed package root is
#: per platform and comes from the configuration; these names are protocol.
INBOX_READY = '.ready'
INBOX_ATTEMPTED = '.attempted'
INBOX_NEW_PREFIX = '.new-'
STATE_LAST_RESULT = 'last_result'
STATE_APPLIED_RECORD = 'applied.json'
STATE_PENDING = 'pending.json'
STATUS_OPERATION_LOCK = 'operation.lock'
STATUS_LOCK_DIR = 'operation.lock.d'
#: Device-side lock helper, in the order the Android publisher probes it. The
#: current agent package ships ``lib/lock.sh``; ``DISTRIBUTOR_LOCKUTIL_RELATIVE``
#: is the publisher's own copy for packages that predate the merge. Both expose
#: ``lock_acquire PATH TMP-PARENT`` and ``lock_release PATH`` and read the
#: BusyBox binary from ``BUSYBOX_BIN``.
DEVICE_LOCK_RELATIVE = 'lib/lock.sh'
DEVICE_LOCKUTIL_RELATIVE = 'platform/android/lockutil.sh'
WINDOWS_LOCK_FILE = 'inbox.lock'
WINDOWS_PENDING_RECORD = 'publish-pending.json'
WINDOWS_DONE_RECORD = 'publish-done.json'
WINDOWS_BACKUP_MARKER = '.publisher-inbox-backup'
WINDOWS_BACKUP_MARKER_TEXT = 'proxy-package-inbox-backup-v1'

#: Bundle members, in publication order. Every publisher copies exactly these.
BUNDLE_FILES = ('snapshot.json', 'devices.json', 'rules.json')

#: ``.attempted`` handling shared by the three publishers: claim on write,
#: clear only when the device reports a terminal ``last_result``.
ATTEMPTED_CLAIM = 'claim-on-swap'
ATTEMPTED_BUSY_EXIT = EXIT_BUSY
