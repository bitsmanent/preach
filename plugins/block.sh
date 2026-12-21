# block: mount a filesystem by UUID or device path.
# Definition-only plugin: block_mount ID MP [OPTS] prints the mountpoint handle;
# block_unmount MP syncs, unmounts, falls back to lazy umount and verifies.

_block_is_mounted() { findmnt -n -o TARGET --mountpoint "$1" >/dev/null 2>&1; }

_block_device() {
    local id=$1 cand i path
    local -a names

    if [[ $id == /* ]]; then
        [[ -b $id ]] || return 1
        readlink -f -- "$id"
        return 0
    fi
    names=("$id" "${id,,}" "${id^^}")
    for ((i = 0; i < ${PREACH_DEVICE_WAIT:-50}; i++)); do
        for cand in "${names[@]}"; do
            path="${PREACH_BY_UUID:-/dev/disk/by-uuid}/${cand}"
            [[ -b $path ]] || continue
            readlink -f -- "$path" && return 0
        done
        sleep 0.1
    done
    return 1
}

block_mount() {
    local id=${1:-} mp=${2:-} opts=${3:-} dev src
    local -a o=()

    [[ -n $id ]] || { log "block: missing device or UUID"; return 1; }
    [[ -n $mp ]] || { log "block: missing mountpoint"; return 1; }
    dev=$(_block_device "$id") || { log "block: device not found: ${id}"; return 1; }
    _block_is_mounted "$mp" && { log "block: mountpoint already mounted: ${mp}"; return 1; }
    mkdir -p -- "$mp" || return 1
    [[ -n $opts ]] && o=(-o "$opts")
    mount "${o[@]}" -- "$dev" "$mp" || return 1
    if ! src=$(findmnt -n -o SOURCE --mountpoint "$mp" 2>/dev/null) ||
        [[ -z $src || "$(readlink -f -- "$src")" != "$(readlink -f -- "$dev")" ]]; then
        log "block: mount verification failed: ${mp}"
        _block_umount "$mp" || true
        return 1
    fi
    printf '%s\n' "$mp"
}

# Returns 1 if the normal umount failed (even when the lazy fallback worked).
_block_umount() {
    local mp=${1:-} rc=0

    [[ -n $mp ]] || return 1
    sync || true
    umount -- "$mp" || {
        log "block: umount failed: ${mp}"
        rc=1
        umount -l -- "$mp" || log "block: lazy umount failed: ${mp}"
    }
    _block_is_mounted "$mp" && { log "block: mountpoint still mounted: ${mp}"; return 1; }
    return "$rc"
}

block_unmount() { _block_umount "$1"; }
