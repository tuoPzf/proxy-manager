#!/bin/sh
# Kernel flock exclusive lock .
#
# One transaction lock is one *file*, ``state/apply.lock``. It carries no owner
# record at all: the kernel owns the lock. That removes every stale/reclaim
# path the previous directory lock needed - there is no liveness question,
# no PID reuse, no boot id, no recovery right and no rename dance.
#
# ``pm_lock_run LOCKFILE CMD...``
#   Take an exclusive non-blocking flock on LOCKFILE and run CMD in this shell.
#   The lock is held for exactly as long as this process has the descriptor
#   open, i.e. until CMD returns or the process dies. The kernel drops the lock
#   when the last descriptor referring to that open file description is closed,
#   so a SIGKILL of the holder releases it immediately - there is nothing to
#   reap.
#
#   Return values:
#     0..255  the command's own exit status
#     75      the lock is *proven* held by a live process (contention); CMD did
#             not run and nothing was changed
#     76      no working flock implementation, an unusable lock file, or any
#             failure that is not proven contention (fail closed); CMD did not
#             run and nothing was changed. A shell that cannot hand its
#             descriptor to the flock child is the same answer, and
#             ``pm_lock_shell_init`` failing is the entry point's 76 too.
#
# Descriptor discipline: the lock lives on one fixed,
# documented descriptor, ``PM_LOCK_FD`` (9). Before ``exec 9>>`` the caller's
# own environment is checked: if descriptor 9 is already open (a launcher, a
# service manager or a parent script handed it down) the call refuses with 76
# instead of silently closing/duplicating somebody else's descriptor. Hooks and
# other child processes must be started through ``pm_run_hook``, which closes
# that descriptor in the child - otherwise a hook that starts a long-lived
# service would inherit the lock and keep it after the transaction process
# dies. The lock file is never created here: it is pre-created and verified by
# ``pm_state_init`` / ``pm_state_ensure_lock`` at install/init time, so a frozen
# device never grows a lock file as a side effect of a refused run.
#
# File-descriptor interface of a platform hook. A hook runs
# inside the transaction process tree but must never inherit the lock:
#
#   fd 0,1,2   the transaction's stdin/stdout/stderr (unchanged)
#   fd 3,4     free; inherited from the transaction process if it opened them
#   fd 5,6     reserved/unused by this contract; closed in hook children
#   fd 7,8     capability-probe descriptors (closed when no probe is running);
#              closed in hook children
#   fd 9       the exclusive transaction lock (PM_LOCK_FD); closed in hook
#              children by pm_run_hook
#
# ``pm_run_hook`` closes 5,6,7,8,9 for every child (``CMD 9>&- 8>&- ...``), so
# a hook may start a resident process without handing it the transaction lock.
# Sockets and other descriptors a hook opens itself are its own business.
# Stage B must keep using pm_run_hook for any child that may outlive the
# transaction, and must not rely on fd 5-9 being open inside a hook.
#
# Capability probe: "flock exists" and "flock can
# actually exclude a second holder on this filesystem" are different claims.
# ``pm_lock_capability DIR`` proves the second one with two descriptors on a
# temporary file under DIR; only a *proven* conflict (util-linux/BusyBox exit 1,
# i.e. EWOULDBLOCK, or a matching contention message) counts. A missing applet,
# a rejected argument, an unsupported filesystem (EINVAL/EOPNOTSUPP), a bad
# descriptor or any other error answers 76, never 75.
#
# Detection order (Android/Magisk first, then a normal Linux userland):
#   * ``busybox flock`` - present in the Magisk/BusyBox applet set;
#   * ``flock``       - util-linux / BSD userland.
# If neither is usable the transaction is refused (76). There is deliberately
# no directory-lock fallback: a lock that can be left stale is worse than a
# visible refusal.
#
# Shell capability. ``flock`` is a *child process* that is told
# which descriptor to lock, so the descriptor opened here with ``exec 9>>`` has
# to survive the ``exec`` into it. POSIX only guarantees that for descriptors
# 0,1,2: a shell is free to mark every descriptor it opens itself
# FD_CLOEXEC. Android's mksh (``/system/bin/sh``, the phone's only shell) does
# exactly that - ``exec 8>>file`` then ``sh -c 'test -e /proc/self/fd/8'`` has no
# fd 8 in the child - so ``flock -x -n 8`` answers EBADF, the capability probe
# can never be proven, and every install/apply/upgrade/uninstall is refused
# with 76. That is a property of the *shell*, not of the filesystem, and it is
# proven rather than assumed by ``pm_lock_fd_inherit``.
#
# The package's own shell does hand descriptors over: BusyBox ash (the
# ``BUSYBOX_BIN`` that the install already requires) opens ``exec 9>>file``
# without FD_CLOEXEC. ``pm_lock_shell_init`` therefore re-executes the entry
# point under that shell when - and only when - the running shell is proven to
# hide descriptors; ``pm_lock_run``/``pm_lock_capability`` still refuse with 76
# when no such shell exists, so a shell that cannot pass the descriptor is
# never papered over with a weaker lock.
#
# The shell is proven *before* the re-exec: the exec replaces
# the entry point's process, so a BusyBox that is present but unusable (not an
# executable file, no ``sh`` applet, an ``sh`` that cannot run ``-c true``)
# would leave a half-started script and no diagnostic behind. Such a shell is
# not used, ``pm_lock_shell_init`` answers 1, and the entry point refuses with
# 76 like any other unprovable lock.
#
# Testing hook: PM_LOCK_FD_INHERIT=yes|no forces the shell
# verdict so the contract can be tested on a normal POSIX shell. It is honoured
# only when PM_LOCK_TESTING=1; production entry points also ``unset`` it before
# anything else, so an inherited environment cannot pick the answer. Even when
# honoured, ``no`` can only lower the claim (refuse or re-exec), and a forged
# ``yes`` skips only this probe: pm_lock_run / pm_lock_capability still get
# EBADF from flock and answer 76, so no lock is ever taken on a promise.

# The one reserved descriptor for the transaction lock. Documented because the
# caller may otherwise hand it down already open (see pm_fd_is_open below).
PM_LOCK_FD=9
# Descriptors used by the capability probe. They are closed again before the
# probe returns and are closed for every pm_run_hook child.
PM_LOCK_PROBE_FD_A=8
PM_LOCK_PROBE_FD_B=7

# Pure boot-id reader. Not lock state: the claim record keeps pid/boot_id as
# diagnostics only. Kept here because every consumer already sources lock.sh.
pm_boot_id() {
    _pb_file=${PM_LOCK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
    if [ -n "${PM_LOCK_BOOT_ID_OVERRIDE:-}" ]; then
        case $PM_LOCK_BOOT_ID_OVERRIDE in
            ''|*[!0-9a-fA-F-]*) return 1 ;;
        esac
        printf '%s\n' "$PM_LOCK_BOOT_ID_OVERRIDE"
        return 0
    fi
    [ -r "$_pb_file" ] || return 1
    _pb=$(sed -n '1{s/[^0-9a-fA-F-]//g;p;}' "$_pb_file" 2>/dev/null) || return 1
    case $_pb in ''|*[!0-9a-fA-F-]*) return 1 ;; esac
    printf '%s\n' "$_pb"
}

# Is descriptor FD open in this shell? Linux answers from /proc; everywhere
# else a no-op write is attempted in a subshell, which fails on a closed
# descriptor without touching the file behind an open one.
pm_fd_is_open() { # FD -> 0 open, 1 closed/unknown
    _pfo_fd=${1:-}
    case $_pfo_fd in ''|*[!0-9]*) return 1 ;; esac
    if [ -d /proc/self/fd ]; then
        [ -e "/proc/self/fd/$_pfo_fd" ] && return 0
        return 1
    fi
    if ( eval "printf '' 2>/dev/null >&$_pfo_fd" ) 2>/dev/null; then
        return 0
    fi
    return 1
}

# Shell used to look at a child's descriptor table. It is a plain child
# process: the question "does a descriptor this shell opened survive exec" can
# only be answered by exec-ing something.
pm_lock_probe_shell() {
    if [ -n "${PM_LOCK_PROBE_SH:-}" ]; then printf '%s\n' "$PM_LOCK_PROBE_SH"; return 0; fi
    if [ -n "${ANDROID_SH:-}" ] && [ -x "${ANDROID_SH:-}" ]; then
        printf '%s\n' "$ANDROID_SH"
        return 0
    fi
    command -v sh 2>/dev/null || return 1
}

# Does a descriptor opened here with ``exec`` survive into a child process?
#   0  yes (the classic behaviour; fd-mode locking works)
#   1  proven no (the shell marks its own descriptors FD_CLOEXEC)
# An inconclusive probe answers 0: the capability probe below still refuses with
# 76 when the descriptor really is missing, so nothing is assumed *for* the
# lock, only the shell property is left unproven.
#
# A test may force the verdict with PM_LOCK_FD_INHERIT=yes|no, but only while
# PM_LOCK_TESTING=1: the production entry points unset the variable and a
# caller's inherited environment must not be able to choose this answer.
# ``no`` only lowers the claim (re-exec or refuse); a forced ``yes`` skips this
# probe but cannot fake the lock itself - flock still answers EBADF on a shell
# that hides the descriptor, and pm_lock_run then refuses with 76.
pm_lock_fd_inherit() {
    if [ "${PM_LOCK_TESTING:-}" = 1 ]; then
        case ${PM_LOCK_FD_INHERIT:-} in
            no|0) return 1 ;;
            yes|1) return 0 ;;
        esac
    fi
    [ -d /proc/self/fd ] || return 0
    _pfi_shell=$(pm_lock_probe_shell) || return 0
    _pfi_answer=$(
        exec 8</dev/null 2>/dev/null || exit 1
        "$_pfi_shell" -c 'if [ -e /proc/self/fd/8 ]; then echo inherit; else echo cloexec; fi' 2>/dev/null
    ) || return 0
    [ "$_pfi_answer" = cloexec ] && return 1
    return 0
}

# Make sure the running shell can hand the lock descriptor to ``flock``.
#   * already usable  -> 0
#   * re-executed once under BUSYBOX_BIN's sh -> never returns (exec)
#   * still unusable  -> 1 (the caller refuses with 76; nothing was changed)
#
# Called with the entry point's own arguments (``pm_lock_shell_init "$@"``):
# only the caller knows them, a function body never sees the script's ones.
# Only a *proven* close-on-exec shell is re-executed, and only once (the
# exported PM_LOCK_SHELL guard stops a loop if that shell does not help either).
#
# Argument and environment semantics of the re-exec:
#   exec "$bb" sh "$0" "$@"
# ``$0`` is the path the entry point was started with (PKG_SELF may override it
# for a caller that is not that file). It is passed through verbatim, so the
# *same file* is read again - never a copy, a PATH lookup or a re-quoted
# string - and the shebang does not matter because busybox is told to run it.
# ``"$@"`` is this function's positional parameter list, i.e. exactly the
# arguments the entry point handed in; a function body cannot see the caller's
# ``$@``, which is why passing them in is the caller's job. ``exec`` inherits
# the environment unchanged (POSIX), so no exported variable is lost; only
# PM_LOCK_SHELL is added (as the loop guard) and PM_LOCK_FD_INHERIT is dropped.
#
# The candidate shell is validated *before* the exec because the exec replaces
# this process: after a bad exec there is nothing left to report anything.
# Every check below must hold, otherwise 1:
#   * an executable, non-directory file;
#   * ``--list`` names the ``sh`` applet;
#   * ``<busybox> sh -c true`` actually succeeds;
#   * the script path is a readable regular file.
pm_lock_shell_init() {
    pm_lock_fd_inherit && return 0
    case ${PM_LOCK_SHELL:-} in
        busybox) return 1 ;;
    esac
    # The entry points call this before the configuration is read, so the
    # configured BUSYBOX_BIN may not be known yet: fall back to the same
    # discovery the lock uses (PATH and the fixed Magisk/KernelSU locations).
    _plsi_bb=${BUSYBOX_BIN:-${PM_BUSYBOX:-}}
    if [ -z "$_plsi_bb" ] || [ ! -x "$_plsi_bb" ]; then
        pm_lock_find_busybox || return 1
        _plsi_bb=${PM_LOCK_BB:-}
    fi
    [ -n "$_plsi_bb" ] || return 1
    [ -f "$_plsi_bb" ] && [ ! -d "$_plsi_bb" ] && [ -x "$_plsi_bb" ] || return 1
    _plsi_applets=$("$_plsi_bb" --list 2>/dev/null) || return 1
    case "
$_plsi_applets
" in
        *"
sh
"*) ;;
        *) return 1 ;;
    esac
    "$_plsi_bb" sh -c true 2>/dev/null || return 1
    _plsi_self=${PKG_SELF:-${0:-}}
    [ -n "$_plsi_self" ] && [ -f "$_plsi_self" ] && [ -r "$_plsi_self" ] || return 1
    PM_LOCK_SHELL=busybox
    export PM_LOCK_SHELL
    unset PM_LOCK_FD_INHERIT
    exec "$_plsi_bb" sh "$_plsi_self" "$@"
}

# Close the transaction/probe descriptors in a child. Every hook or other
# child process that may outlive this shell must be started through this
# wrapper: the lock must never be inherited by a resident process.
pm_run_hook() { # CMD...
    [ "$#" -gt 0 ] || return 2
    "$@" 9>&- 8>&- 7>&- 6>&- 5>&-
}

# Find a BusyBox and store its path in PM_LOCK_BB.
#   pm_lock_find_busybox          any executable BusyBox (for `busybox sh`)
#   pm_lock_find_busybox flock    ... that also provides the flock applet
# BusyBox is not on PATH outside the entry points (the phone keeps it at
# ``/data/adb/magisk/busybox``), so the configured BUSYBOX_BIN is asked first,
# then PATH, then the fixed Magisk/KernelSU/APatch locations. "busybox exists"
# is not the claim: with ``flock`` the applet list has to name flock as well.
pm_lock_find_busybox() {
    _pfb_need=${1:-}
    PM_LOCK_BB=
    for _pfb_bin in "${BUSYBOX_BIN:-}" "${PM_BUSYBOX:-}" \
        "$(command -v busybox 2>/dev/null)" \
        /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox \
        /system/xbin/busybox /system/bin/busybox /vendor/bin/busybox; do
        [ -n "$_pfb_bin" ] || continue
        [ -x "$_pfb_bin" ] || continue
        if [ "$_pfb_need" = flock ]; then
            _pfb_applets=$("$_pfb_bin" --list 2>/dev/null) || continue
            case "
$_pfb_applets
" in
                *"
flock
"*) ;;
                *) continue ;;
            esac
        fi
        PM_LOCK_BB=$_pfb_bin
        return 0
    done
    return 1
}

# Decide which flock to use. Sets PM_LOCK_IMPL to busybox|flock and PM_LOCK_BB
# (busybox path) and returns 0, or leaves them empty and returns 1 (fail
# closed). Recomputed on every call so a test (or a PATH change) is honoured
# without caching surprises.
pm_lock_detect() {
    PM_LOCK_IMPL=
    PM_LOCK_BB=
    if [ -n "${PM_LOCK_FORCE_IMPL:-}" ]; then
        case $PM_LOCK_FORCE_IMPL in
            busybox)
                pm_lock_find_busybox flock || return 1
                PM_LOCK_IMPL=busybox
                return 0
                ;;
            flock)
                command -v flock >/dev/null 2>&1 || return 1
                PM_LOCK_IMPL=flock
                return 0
                ;;
            none) return 1 ;;
        esac
    fi
    if pm_lock_find_busybox flock; then
        PM_LOCK_IMPL=busybox
        return 0
    fi
    if command -v flock >/dev/null 2>&1; then
        PM_LOCK_IMPL=flock
        return 0
    fi
    return 1
}

# Run the selected flock with the given arguments.
pm_flock() {
    case ${PM_LOCK_IMPL:-} in
        busybox)
            [ -n "${PM_LOCK_BB:-}" ] || return 1
            "$PM_LOCK_BB" flock "$@" ;;
        flock) flock "$@" ;;
        *) return 1 ;;
    esac
}

# Is (EXIT_STATUS, STDERR_TEXT) a *proven* contention answer?
#
# util-linux: ``flock -n`` exits 1 when another process holds the lock and
# prints nothing on that path. BusyBox also exits 1. Anything else - a usage
# error, "Invalid argument", "Operation not supported", "Bad file descriptor"
# - is a capability failure, not contention, and must never be reported as 75.
pm_lock_is_contention() { # RC STDERR
    _plic_rc=${1:-}
    _plic_err=$(printf '%s' "${2:-}" | tr 'A-Z' 'a-z')
    [ "$_plic_rc" = 1 ] || return 1
    case $_plic_err in
        *resource*temporarily*unavailable*|*temporarily*unavailable*|\
        *would*block*|*try*again*|*file*is*locked*|*is*locked*|\
        *already*locked*|*lock*conflict*)
            return 0 ;;
        *invalid*argument*|*not*supported*|*unsupported*|*bad*file*descriptor*|\
        *unknown*option*|*invalid*option*|*illegal*option*|*usage*|*extra*operand*)
            return 1 ;;
    esac
    # A silent exit 1 is util-linux's documented "could not acquire".
    [ -z "$_plic_err" ] && return 0
    return 1
}

pm_lock_run() { # LOCKFILE CMD...
    _plr_lock=${1:-}
    [ -n "$_plr_lock" ] || return 76
    shift
    [ "$#" -gt 0 ] || return 76
    pm_lock_detect || return 76
    # A shell that hides its descriptors from children cannot take this lock:
    # ``flock`` would receive EBADF and a "lock" nobody can prove is worse than
    # a refusal. pm_lock_shell_init (called by the entry points) is what makes
    # this true on Android; here the answer is only ever 76.
    pm_lock_fd_inherit || return 76
    case $_plr_lock in
        */*)
            # The parent must already exist: this function never creates the
            # state directory, so it cannot make a directory as a side effect.
            [ -d "${_plr_lock%/*}" ] || return 76
            ;;
    esac
    # The lock file is created by the install/init step (pm_state_init ->
    # pm_state_ensure_lock), never here: a refused or frozen run must not grow
    # a new file. A non-regular object at that path is refused as well.
    [ -f "$_plr_lock" ] && [ ! -L "$_plr_lock" ] || return 76
    # Never clobber a descriptor the caller handed down.
    if pm_fd_is_open "$PM_LOCK_FD"; then
        return 76
    fi
    # Probe writability in a subshell first: a failing ``exec 9>>`` is a
    # redirection error on a special builtin, which terminates the shell.
    if ! ( : >> "$_plr_lock" ) 2>/dev/null; then
        return 76
    fi
    exec 9>>"$_plr_lock"
    _plr_err=$(pm_flock -x -n "$PM_LOCK_FD" 2>&1)
    _plr_rc=$?
    if [ "$_plr_rc" -ne 0 ]; then
        exec 9>&- || :
        if pm_lock_is_contention "$_plr_rc" "$_plr_err"; then
            return 75
        fi
        return 76
    fi
    # The lock must be on the object the path currently names. If the file was
    # removed and re-created between init and this call, holding the old inode
    # would exclude nothing: refuse instead of running a second transaction.
    # Only a *proven* mismatch refuses; a platform where the inode identity
    # cannot be read (no /proc, a stat without -L) keeps the previous
    # behaviour instead of blocking every transaction.
    _plr_path=$(stat -c '%d:%i' -- "$_plr_lock" 2>/dev/null) || _plr_path=
    _plr_fd=$(stat -L -c '%d:%i' -- "/proc/self/fd/$PM_LOCK_FD" 2>/dev/null) || _plr_fd=
    if [ -n "$_plr_path" ] && [ -n "$_plr_fd" ] && [ "$_plr_path" != "$_plr_fd" ]; then
        exec 9>&- || :
        return 76
    fi
    "$@"
    _plr_rc=$?
    exec 9>&- || :
    return "$_plr_rc"
}

# True when some process currently holds LOCKFILE (read-only probe). Used by
# callers that want to report busy without running a transaction.
#   0 held, 1 free, 2 cannot tell (no flock / unusable file / unknown error).
pm_lock_probe() { # LOCKFILE
    _plp_lock=${1:-}
    [ -n "$_plp_lock" ] || return 2
    pm_lock_detect || return 2
    pm_lock_fd_inherit || return 2
    [ -f "$_plp_lock" ] && [ ! -L "$_plp_lock" ] || return 2
    pm_fd_is_open "$PM_LOCK_PROBE_FD_A" && return 2
    ( : >> "$_plp_lock" ) 2>/dev/null || return 2
    exec 8>>"$_plp_lock"
    _plp_err=$(pm_flock -x -n "$PM_LOCK_PROBE_FD_A" 2>&1)
    _plp_rc=$?
    if [ "$_plp_rc" -eq 0 ]; then
        _plp_path=$(stat -c '%d:%i' -- "$_plp_lock" 2>/dev/null) || _plp_path=
        _plp_fd=$(stat -L -c '%d:%i' -- "/proc/self/fd/$PM_LOCK_PROBE_FD_A" 2>/dev/null) || _plp_fd=
        exec 8>&- || :
        if [ -n "$_plp_path" ] && [ -n "$_plp_fd" ] && [ "$_plp_path" != "$_plp_fd" ]; then
            return 2   # the path names a different object: cannot tell
        fi
        return 1   # free
    fi
    exec 8>&- || :
    pm_lock_is_contention "$_plp_rc" "$_plp_err" || return 2
    return 0       # held
}

# Prove that the selected flock actually excludes a second holder on the
# filesystem behind DIR, and that it releases again.
#
#   0   capability proven (lock, contended attempt, release, re-acquire all
#       behaved)
#   76  not provable: no applet, rejected arguments, unsupported filesystem,
#       bad descriptor, an "always succeeds" implementation, or a lock that
#       cannot be taken back
#
# The probe uses a private temporary file and never the transaction lock, so it
# cannot disturb a live transaction. Both probe descriptors are closed before
# returning.
pm_lock_capability() { # DIR
    _plc_dir=${1:-}
    [ -n "$_plc_dir" ] && [ -d "$_plc_dir" ] || return 76
    pm_lock_detect || return 76
    # Same precondition as pm_lock_run: the probe opens descriptors here and
    # hands them to ``flock`` in a child, so a close-on-exec shell cannot prove
    # anything about this filesystem - it only proves something about itself,
    # and that answer is "unavailable" (76), never "contended" (75).
    pm_lock_fd_inherit || return 76
    pm_fd_is_open "$PM_LOCK_PROBE_FD_A" && return 76
    pm_fd_is_open "$PM_LOCK_PROBE_FD_B" && return 76
    _plc_file=$_plc_dir/.lock-capability-$$
    if ! : > "$_plc_file" 2>/dev/null; then
        return 76
    fi
    # (1) a first exclusive lock must succeed on a free file.
    exec 8>>"$_plc_file"
    _plc_err=$(pm_flock -x -n "$PM_LOCK_PROBE_FD_A" 2>&1)
    _plc_rc=$?
    if [ "$_plc_rc" -ne 0 ]; then
        exec 8>&- || :
        rm -f -- "$_plc_file" 2>/dev/null || :
        # Even a "contention" answer here is bogus: nothing else holds the file.
        return 76
    fi
    # (2) a second descriptor must be refused, and refused *as contention*.
    exec 7>>"$_plc_file"
    _plc_err2=$(pm_flock -x -n "$PM_LOCK_PROBE_FD_B" 2>&1)
    _plc_rc2=$?
    if [ "$_plc_rc2" -eq 0 ]; then
        # An implementation that grants a second exclusive lock excludes
        # nothing: it must never be accepted as a transaction lock.
        exec 7>&- || :
        exec 8>&- || :
        rm -f -- "$_plc_file" 2>/dev/null || :
        return 76
    fi
    exec 7>&- || :
    if ! pm_lock_is_contention "$_plc_rc2" "$_plc_err2"; then
        exec 8>&- || :
        rm -f -- "$_plc_file" 2>/dev/null || :
        return 76
    fi
    # (3) after releasing, the lock must be available again.
    exec 8>&- || :
    exec 7>>"$_plc_file"
    if ! pm_flock -x -n "$PM_LOCK_PROBE_FD_B" 2>/dev/null; then
        exec 7>&- || :
        rm -f -- "$_plc_file" 2>/dev/null || :
        return 76
    fi
    exec 7>&- || :
    rm -f -- "$_plc_file" 2>/dev/null || :
    return 0
}
