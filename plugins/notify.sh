# notify: send PRIORITY MESSAGE through NOTIFY_CMD.
# Definition-only plugin; configure NOTIFY_CMD in the config.

notify_send() {
    local priority=${1:-}

    [[ -n $priority ]] || return 0
    [[ -n ${NOTIFY_CMD:-} ]] || { log "notification configured but NOTIFY_CMD is empty"; return 0; }
    PREACH_TITLE="${PREACH_HOST}: ${PREACH_EVENT#on_}"
    PREACH_PRIORITY=$priority
    export PREACH_TITLE PREACH_PRIORITY
    bash -c "$NOTIFY_CMD" >/dev/null 2>&1 || log "notification failed (priority ${priority})"
}
