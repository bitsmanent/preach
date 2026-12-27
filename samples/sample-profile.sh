# preach sample profile. It is documentation, never auto-loaded: copy it
# under ~/.config/preach/profiles/<name>.sh, edit it, and run:
#   preach run <name> add <subject>
# Profiles are plain bash sourced by the runner as the invoking user; they
# never source lib/preach.sh themselves.

use block
use audio
use ntfy

# Hostname for mountpoints and notification titles (the core does not export it).
HOST=${HOST:-$(uname -n)}

# Registry of known subjects: subject -> "mountpoint|mount options|job command".
# handle_add parses it; known() decides what gets reported as on_unknown.
# Without known() every subject is unknown; define known() { return 0; } to
# handle all subjects with a single configuration.
declare -A SPECS=(
    # ["XXXX-XXXX"]="/mnt/bkp/${HOST}|nosuid,nodev,noexec|frown run full"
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

# Event hooks run detached with PREACH_SUBJECT, PREACH_ACTION, PREACH_PHASE,
# PREACH_PROFILE, PREACH_PROFILE_DIR and exported profile variables in scope.
# Each hook receives the event message as its first argument.
# Available events: on_add, on_unknown, on_remove, on_premature, on_success,
# on_error. An omitted hook does nothing.
on_success() {
    audio_play "${SOUND_OK:-}"
    ntfy_send default "$1" "${HOST}: success"
}
on_error() { ntfy_send high "$1" "${HOST}: error"; }
on_premature() { ntfy_send urgent "$1" "${HOST}: premature"; }

# Media settings used by audio_play and ntfy_send. Empty disables a feature.
AUDIO_PLAYER=(mpv --no-video --volume=100)
AUDIO_MAX_SECONDS=20
AUDIO_VOLUME=65
VOLUME_GET=(sh -c "pactl get-sink-volume @DEFAULT_SINK@ | grep -oE '[0-9]+%' | head -n1")
VOLUME_SET=(pactl set-sink-volume @DEFAULT_SINK@)

# ntfy destination used by ntfy_send. Set NTFY_TOPIC to enable notifications;
# pass a topic as the fourth argument to ntfy_send to override it per call.
# NTFY_SERVER defaults to https://ntfy.sh. Optional: NTFY_TITLE, NTFY_TAGS,
# NTFY_TOKEN, NTFY_TIMEOUT (default 8s).
NTFY_TOPIC=""
