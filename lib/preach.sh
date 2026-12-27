#!/usr/bin/env bash
# preach core: functions only, no side effects on source.
# Internal lifecycle helpers use _preach_*; profiles see log, die, fail,
# use, mount_open and run_job.

log() { printf 'preach: %s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }
# fail MESSAGE: report on_error then exit 1 (EXIT trap cleans up).
fail() { _preach_emit on_error "$1"; die "$1"; }

# _preach_pick DIRLIST NAME EXT: first existing DIR/NAME.EXT in a colon-separated
# list; the first match wins, so a user directory shadows the distribution.
_preach_pick() {
    local d p
    local -a dirs
    IFS=: read -ra dirs <<<"$1"
    for d in ${dirs[@]+"${dirs[@]}"}; do
        [[ -n $d ]] || continue
        p=$d/$2$3
        [[ -f $p ]] && { printf '%s\n' "$p"; return 0; }
    done
    return 1
}

# list_profiles DIRLIST: effective view of the profiles, first match wins:
# a shadowed name is not listed.
list_profiles() {
    local d f b
    local -A seen=()
    local -a dirs
    IFS=: read -ra dirs <<<"${1:?usage: list_profiles DIRLIST}"
    for d in ${dirs[@]+"${dirs[@]}"}; do
        [[ -n $d && -d $d ]] || continue
        for f in "$d"/*.sh; do
            [[ -f $f ]] || continue
            b=${f##*/}
            b=${b%.sh}
            [[ -n ${seen[$b]:-} ]] || { seen[$b]=1; printf '%s\n' "$b"; }
        done
    done
}

# use NAME: load NAME.sh from PREACH_PLUGINS (definition-only module). Idempotent.
use() {
    local name=${1:?usage: use NAME} f
    [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid plugin name: $name"
    case " ${_PREACH_USED:-} " in
        *" $name "*) return 0 ;;
    esac
    f=$(_preach_pick "${PREACH_PLUGINS:?PREACH_PLUGINS is not set}" "$name" .sh) ||
        die "plugin not found: $name"
    # shellcheck source=/dev/null
    . "$f"
    _PREACH_USED="${_PREACH_USED:-}${_PREACH_USED:+ }$name"
}

# _preach_lock_file SUBJECT: lock path keyed on profile and subject, so different
# profiles do not block each other on the same UUID.
_preach_lock_file() {
    printf '%s/locks/%s/%s.lock' "${PREACH_STATE:?}" "${PREACH_PROFILE:?}" "$1"
}

_preach_ensure() {
    mkdir -p "${PREACH_STATE}/locks/${PREACH_PROFILE:?}" || return 1
    chmod 700 "${PREACH_STATE}" "${PREACH_STATE}/locks" "${PREACH_STATE}/locks/${PREACH_PROFILE}" 2>/dev/null || true
}

# Lock FILE on fd 9, waiting up to WAIT seconds (0 = try once).
# Race-free removal: every acquirer reopens the path after flock and compares
# inodes; on mismatch the inode is an orphan and we retry.
# Returns 0 taken, 1 busy, 2 open error.
_preach_lock() {
    local wait=$1 file=$2 fd

    while :; do
        exec 9>>"$file" || return 2
        if ((wait > 0)); then
            flock -w "$wait" 9 || { exec 9>&-; return 1; }
        else
            flock -n 9 || { exec 9>&-; return 1; }
        fi
        if { exec {fd}<"$file"; } 2>/dev/null; then
            if [[ "$(stat -Lc '%d:%i' /proc/self/fd/9)" == "$(stat -Lc '%d:%i' "/proc/self/fd/${fd}")" ]]; then
                exec {fd}<&-
                _PREACH_LOCK=$file
                return 0
            fi
            exec {fd}<&-
        fi
        exec 9>&-
    done
}

_preach_unlock() {
    [[ -n ${_PREACH_LOCK:-} ]] || return 0
    rm -f -- "$_PREACH_LOCK" || :
    exec 9>&-
    _PREACH_LOCK=""
}

# The lock file doubles as live state for the active add:
#   pid<TAB>PID
#   phase<TAB>PHASE
#   child<TAB>PID
#   res<TAB>DRIVER<TAB>HANDLE
_preach_state_write() {
    local item
    [[ -n ${_PREACH_LOCK:-} ]] || return 0
    {
        printf 'pid\t%s\n' "$$"
        printf 'phase\t%s\n' "${PREACH_PHASE:-}"
        printf 'child\t%s\n' "${_PREACH_CHILD:-}"
        for item in ${_PREACH_RES[@]+"${_PREACH_RES[@]}"}; do
            printf 'res\t%s\n' "$item"
        done
    } >"$_PREACH_LOCK" || :
}

_preach_state_load() {
    local file=${1:-${_PREACH_LOCK:-}} k v1 v2
    _PREACH_ST_PID="" _PREACH_ST_PHASE="" _PREACH_ST_CHILD="" _PREACH_ST_RES=()
    [[ -n $file && -r $file ]] || return 0
    while IFS=$'\t' read -r k v1 v2; do
        case $k in
            pid) _PREACH_ST_PID=$v1 ;;
            phase) _PREACH_ST_PHASE=$v1 ;;
            child) _PREACH_ST_CHILD=$v1 ;;
            res) _PREACH_ST_RES+=("$v1"$'\t'"$v2") ;;
        esac
    done <"$file"
}

_preach_set_phase() {
    PREACH_PHASE=$1
    export PREACH_PHASE
    _preach_state_write
}

# Release registered resources in reverse order. Plugins provide
# <driver>_unmount HANDLE. Returns 1 if any release failed.
_preach_release_resources() {
    local i item driver handle rc=0

    for ((i = ${#_PREACH_RES[@]} - 1; i >= 0; i--)); do
        item=${_PREACH_RES[i]}
        driver=${item%%$'\t'*}
        handle=${item#*$'\t'}
        if declare -F "${driver}_unmount" >/dev/null; then
            "${driver}_unmount" "$handle" || {
                log "release failed: $driver $handle"
                rc=1
            }
        else
            log "release plugin not loaded: $driver"
            rc=1
        fi
    done
    _PREACH_RES=()
    return "$rc"
}

# mount_open DRIVER ARGS...: call <driver>_mount ARGS..., which prints a
# single-line handle, and register it for release on every exit path.
mount_open() {
    local driver=${1:?usage: mount_open DRIVER ARGS...}
    shift
    declare -F "${driver}_mount" >/dev/null || fail "mount plugin not loaded: $driver"
    _preach_set_phase mounting
    local handle
    if ! handle=$("${driver}_mount" "$@"); then
        fail "mount failed: $driver"
    fi
    [[ -n $handle ]] || fail "mount plugin returned no handle: $driver"
    _PREACH_RES+=("${driver}"$'\t'"${handle}")
    _preach_set_phase mounted
}

# Run the job in its own session so remove can kill the whole process group.
# Records the child pid in the lock state; returns through fail on error.
run_job() {
    (( $# > 0 )) || fail "run_job: missing command"
    _preach_set_phase running
    setsid "$@" </dev/null 9>&- &
    _PREACH_CHILD=$!
    _preach_state_write
    local rc=0
    if wait "$_PREACH_CHILD"; then rc=0; else rc=$?; fi
    _PREACH_CHILD=""
    _preach_set_phase mounted
    (( rc == 0 )) || fail "command failed with status $rc"
}

# _preach_kill_group PID: TERM the job's process group, wait up to 2s, then KILL.
_preach_kill_group() {
    local pid=$1 i

    [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null || return 0
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < 20; i++)); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.1; done
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
}

_preach_cleanup() {
    set +e
    _preach_kill_group "${_PREACH_CHILD:-}"
    _PREACH_CHILD=""
    _preach_release_resources || true
    _preach_unlock
}

# Run the config hook function EVENT (if defined) detached: media and
# notifications never block the disk operation or hold its lock. The event is
# the function name; MESSAGE is passed to it as the first argument.
_preach_emit() {
    local event=$1 message=${2:-}

    declare -F "$event" >/dev/null || return 0
    export PREACH_ACTION PREACH_SUBJECT PREACH_PHASE
    export PREACH_PROFILE PREACH_PROFILE_DIR PREACH_LIB PREACH_PLUGINS PREACH_STATE PREACH_PROFILES
    setsid bash -c '
        set -Eeuo pipefail
        . "$PREACH_LIB"
        . "$PREACH_PROFILE_DIR/$PREACH_PROFILE.sh"
        if declare -F "$1" >/dev/null; then "$1" "$2"; fi
    ' _ "$event" "$message" </dev/null >/dev/null 9>&- &
}

# Fail closed: an undefined known() accepts no subjects.
_preach_known() { declare -F known >/dev/null && known "$1"; }

_preach_add() {
    local subject=$1 rc=0

    PREACH_ACTION=add PREACH_SUBJECT=$subject PREACH_PHASE=unknown
    export PREACH_ACTION PREACH_SUBJECT PREACH_PHASE
    if ! _preach_known "$subject"; then
        _preach_emit on_unknown "subject ${subject} is not allowed"
        return 0
    fi
    _preach_ensure || { log "cannot create ${PREACH_STATE}"; return 1; }

    local lockf
    lockf=$(_preach_lock_file "$subject")
    _preach_lock 0 "$lockf" || rc=$?
    case $rc in
        0) ;;
        1) log "operation already running for subject ${subject}"; return 0 ;;
        *) die "cannot open lock: ${lockf}" ;;
    esac

    _PREACH_CHILD="" _PREACH_RES=()
    _preach_set_phase waiting
    trap _preach_cleanup EXIT
    trap 'exit 130' INT TERM

    _preach_emit on_add "subject ${subject} recognized"
    if ! declare -F handle_add >/dev/null; then fail "handle_add is not defined"; fi
    if ! handle_add; then fail "add failed: ${subject}"; fi

    _preach_set_phase unmounting
    _preach_release_resources || fail "unmount failed: ${subject}"
    _preach_set_phase done
    _preach_emit on_success "subject ${subject}: completed and released"
}

_preach_remove() {
    local subject=$1 lockf rc=0 i pid phase child

    PREACH_ACTION=remove PREACH_SUBJECT=$subject PREACH_PHASE=unknown
    export PREACH_ACTION PREACH_SUBJECT PREACH_PHASE
    _preach_known "$subject" || return 0
    _preach_ensure || { log "cannot create ${PREACH_STATE}"; return 1; }
    lockf=$(_preach_lock_file "$subject")
    _PREACH_RES=()

    _preach_lock 0 "$lockf" || rc=$?
    ((rc != 2)) || die "cannot open lock: ${lockf}"

    if ((rc == 0)); then
        # Idle: release anything recorded by an add killed before cleanup.
        _preach_state_load "$_PREACH_LOCK"
        if ((${#_PREACH_ST_RES[@]})); then
            _PREACH_RES=("${_PREACH_ST_RES[@]}")
            _preach_release_resources || true
        fi
        PREACH_PHASE=idle
        export PREACH_PHASE
        _preach_unlock
        _preach_emit on_remove "subject ${subject} removed"
        return 0
    fi

    # An add is active: read pid, phase, job child and resources.
    for ((i = 0; i < 10; i++)); do
        _preach_state_load "$lockf"
        [[ -n $_PREACH_ST_PID && -n $_PREACH_ST_PHASE ]] && break
        sleep 0.02
    done
    pid=$_PREACH_ST_PID
    phase=$_PREACH_ST_PHASE

    # The add already released and is only finishing its report.
    [[ $phase == done ]] && return 0

    [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)) && { kill -TERM "$pid" 2>/dev/null || true; }
    if ! _preach_lock "${PREACH_REMOVE_GRACE:-8}" "$lockf"; then
        log "process ${pid:-?} did not stop, sending KILL"
        [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)) && { kill -KILL "$pid" 2>/dev/null || true; }
        if ! _preach_lock 5 "$lockf"; then
            PREACH_PHASE=${phase:-unknown}
            export PREACH_PHASE
            _preach_emit on_premature "subject ${subject} removed during ${phase:-unknown} phase (fallback cleanup skipped)"
            return 0
        fi
    fi

    # We own the lock now: refresh phase, child and recorded resources.
    _preach_state_load "$_PREACH_LOCK"
    [[ -n $_PREACH_ST_PHASE ]] && phase=$_PREACH_ST_PHASE
    child=$_PREACH_ST_CHILD
    _preach_kill_group "$child"
    if ((${#_PREACH_ST_RES[@]})); then
        _PREACH_RES=("${_PREACH_ST_RES[@]}")
        _preach_release_resources || true
    fi
    _preach_unlock

    if [[ -z $pid ]]; then
        # The add finished before we could observe it: not premature.
        PREACH_PHASE=idle
        export PREACH_PHASE
        _preach_emit on_remove "subject ${subject} removed"
        return 0
    fi
    PREACH_PHASE=${phase:-unknown}
    export PREACH_PHASE
    _preach_emit on_premature "subject ${subject} removed during ${phase:-unknown} phase"
}
