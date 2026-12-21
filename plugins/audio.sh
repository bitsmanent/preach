# audio: play a file through AUDIO_PLAYER, serialized by a state-dir lock.
# Definition-only plugin; configure AUDIO_*, VOLUME_GET and VOLUME_SET in the config.

audio_play() {
    local file=${1:-} fd=8 saved=""

    [[ -n $file ]] || return 0
    [[ -r $file ]] || { log "audio file not readable: ${file}"; return 0; }
    ((${#AUDIO_PLAYER[@]})) || { log "audio player not configured"; return 0; }
    mkdir -p "$PREACH_STATE" || return 0
    exec {fd}>>"$PREACH_STATE/audio.lock" || { log "cannot open audio lock"; return 0; }
    if ! flock "$fd"; then
        log "cannot lock audio"
        exec {fd}>&-
        return 0
    fi

    ((${#VOLUME_GET[@]})) && saved=$("${VOLUME_GET[@]}" 2>/dev/null) || saved=""
    ((${#VOLUME_SET[@]})) && "${VOLUME_SET[@]}" "${AUDIO_VOLUME}" || true
    timeout --signal=TERM "${AUDIO_MAX_SECONDS}" "${AUDIO_PLAYER[@]}" "$file" {fd}>&- >/dev/null 2>&1 ||
        log "audio playback failed: ${file}"
    [[ -n $saved ]] && ((${#VOLUME_SET[@]})) && { "${VOLUME_SET[@]}" "$saved" || true; }

    flock -u "$fd" 2>/dev/null || true
    exec {fd}>&-
}
