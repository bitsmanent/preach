# ntfy: send PRIORITY MESSAGE [TITLE] through ntfy.sh or a self-hosted ntfy.
# Definition-only plugin: configure NTFY_TOPIC in the profile; optionally
# NTFY_SERVER (default https://ntfy.sh), NTFY_URL (full URL override),
# NTFY_TITLE, NTFY_TAGS, NTFY_TOKEN and NTFY_TIMEOUT (default 8 seconds).

ntfy_send() {
    local priority=${1:-} message=${2:-} title=${3:-${NTFY_TITLE:-}}
    local url timeout
    local -a args

    [[ -n $priority ]] || return 0
    if [[ -z ${NTFY_TOPIC:-} && -z ${NTFY_URL:-} ]]; then
        log "notification configured but NTFY_TOPIC is empty"
        return 0
    fi
    url=${NTFY_URL:-${NTFY_SERVER:-https://ntfy.sh}/${NTFY_TOPIC}}
    timeout=${NTFY_TIMEOUT:-8}

    args=(-fsS --max-time "$timeout" -H "Priority: $priority")
    [[ -n $title ]] && args+=(-H "Title: $title")
    [[ -n ${NTFY_TAGS:-} ]] && args+=(-H "Tags: ${NTFY_TAGS}")
    [[ -n ${NTFY_TOKEN:-} ]] && args+=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    args+=(--data-raw "$message" "$url")

    curl "${args[@]}" >/dev/null 2>&1 || log "notification failed (priority ${priority})"
}
