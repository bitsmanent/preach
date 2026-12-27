# ntfy: send PRIORITY MESSAGE [TITLE] [TOPIC] through ntfy.sh or a self-hosted ntfy.
# Definition-only plugin: NTFY_TOPIC is the default topic; pass TOPIC as the
# fourth argument to override it per call. Optional: NTFY_SERVER (default
# https://ntfy.sh), NTFY_TITLE, NTFY_TAGS, NTFY_TOKEN and NTFY_TIMEOUT (8s).

ntfy_send() {
    local priority=${1:-} message=${2:-} title=${3:-${NTFY_TITLE:-}}
    local topic=${4:-${NTFY_TOPIC:-}} url timeout
    local -a args

    [[ -n $priority ]] || return 0
    if [[ -z $topic ]]; then
        log "notification configured but NTFY_TOPIC is empty"
        return 0
    fi
    url="${NTFY_SERVER:-https://ntfy.sh}"
    url="${url%/}/$topic"
    timeout=${NTFY_TIMEOUT:-8}

    args=(-fsS --max-time "$timeout" -H "Priority: $priority")
    [[ -n $title ]] && args+=(-H "Title: $title")
    [[ -n ${NTFY_TAGS:-} ]] && args+=(-H "Tags: ${NTFY_TAGS}")
    [[ -n ${NTFY_TOKEN:-} ]] && args+=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    args+=(--data-raw "$message" "$url")

    curl "${args[@]}" >/dev/null 2>&1 || log "notification failed (priority ${priority})"
}
