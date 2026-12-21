# preach sample profile. It is documentation, never auto-loaded: copy it
# under ~/.config/preach/profiles/<name>.sh, edit it, and run:
#   preach run <name> add <subject>
# Profiles are plain bash sourced by the runner as the invoking user; they
# never source lib/preach.sh themselves.

use block
use audio
use notify

# Registry of known subjects: subject -> "mountpoint|mount options|job command".
# handle_add parses it; known() decides what gets reported as on_unknown.
declare -A SPECS=(
    # ["XXXX-XXXX"]="/mnt/bkp/${PREACH_HOST}|nosuid,nodev,noexec|frown run full"
)

known() { [[ -v SPECS[$1] ]]; }

handle_add() {
    local mp opts cmd
    IFS='|' read -r mp opts cmd <<<"${SPECS[$PREACH_SUBJECT]:-}"
    [[ -n $mp ]] || fail "missing mountpoint for subject ${PREACH_SUBJECT}"
    export DEST=$mp
    mount_open block "$PREACH_SUBJECT" "$mp" "$opts"
    run_job bash -c "$cmd"
}

# Event hooks run detached with PREACH_* and exported variables in scope.
# Available events: on_add, on_unknown, on_remove, on_premature, on_success,
# on_error. An omitted hook does nothing.
on_success() {
    audio_play "${SOUND_OK:-}"
    notify_send default "$PREACH_MESSAGE"
}
on_error() { notify_send high "$PREACH_MESSAGE"; }
on_premature() { notify_send urgent "$PREACH_MESSAGE"; }

# Media settings used by audio_play and notify_send. Empty disables a feature.
AUDIO_PLAYER=(mpv --no-video --volume=100)
AUDIO_MAX_SECONDS=20
AUDIO_VOLUME=65
VOLUME_GET=(sh -c "pactl get-sink-volume @DEFAULT_SINK@ | grep -oE '[0-9]+%' | head -n1")
VOLUME_SET=(pactl set-sink-volume @DEFAULT_SINK@)

# NOTIFY_CMD runs with bash -c and sees PREACH_TITLE, PREACH_MESSAGE, PREACH_PRIORITY,
# PREACH_EVENT, PREACH_SUBJECT, PREACH_HOST, PREACH_PHASE and the exported config variables.
# Example:
#   NOTIFY_CMD='curl -fsS --max-time 8 \
#       -H "Title: $PREACH_TITLE" \
#       -H "Priority: $PREACH_PRIORITY" \
#       --data-raw "$PREACH_MESSAGE" \
#       "https://ntfy.sh/${PREACH_HOST}-example"'
