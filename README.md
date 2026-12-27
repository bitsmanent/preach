# preach

Small unprivileged, event-driven lifecycle runner: on `add`/`remove` of a
known subject it runs the configured profile transaction (acquire resources,
run a job, release), tracking resources so cleanup happens on every exit path,
and emits detached event hooks. Policy, drivers and media live in profiles and
in definition-only plugins; the core owns locking, state, jobs, resource
tracking and events, and routes events to the selected profile.

## Files

```
bin/preach              # runner: CLI, profile resolution, list
lib/preach.sh           # core: lock/state (_preach_*), mount_open/run_job, emit
plugins/block.sh          # block filesystem mount/umount by UUID or device
plugins/audio.sh          # audio_play FILE
plugins/ntfy.sh           # ntfy_send PRIORITY MESSAGE [TITLE] [TOPIC]
samples/sample-profile.sh # example profile to copy and edit
samples/99-preach.rules # example udev rule: starts preach unprivileged
tests/run.sh              # isolated test suite (no root needed)
tests/shims/              # fake mount/umount/findmnt/sync
```

No install target. Search paths (colon-separated, first match wins, like PATH):

- `PREACH_PROFILES` for profiles, `run` and `list`: default
  `~/.config/preach/profiles`. The distribution ships no profiles:
  only samples to copy.
- `PREACH_PLUGINS` for `use NAME`: default
  `~/.config/preach/plugins:<repo>/plugins`; a user plugin shadows the
  distribution one.

## Usage

```
./bin/preach list
./bin/preach run <profile> {add|remove} <subject>
```

- `profile` is a name `[A-Za-z0-9._-]+` resolved from `PREACH_PROFILES` (no
  paths). It is required; `run list ...` reaches a profile named `list`.
- `subject` is an opaque token `[A-Za-z0-9._:@-]+` (the udev rule passes a
  filesystem UUID; NFS or manual triggers can pass any other token). No
  case normalisation: the profile interprets the subject.
- Everything runs as the invoking user (normally the desktop user). There is
  no root check and no privilege switching in the core.
- Exit codes: `0` success or intentionally ignored event, `1` operational
  error, `2` usage error, `130` interrupted by signal.

## Profiles

A profile is a flat bash script in `PREACH_PROFILES`, sourced by the runner as
the invoking user (never executed directly, never sources the core itself).
Copy the sample and edit it:

```sh
mkdir -p ~/.config/preach/profiles
cp samples/sample-profile.sh ~/.config/preach/profiles/backup.sh
$EDITOR ~/.config/preach/profiles/backup.sh
./bin/preach list
./bin/preach run backup add XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX
```

A minimal profile:

```sh
use block
use ntfy

HOST=${HOST:-$(uname -n)}

declare -A SPECS=(
    ["XXXX-XXXX"]="/mnt/bkp/${HOST}|nosuid,nodev,noexec|frown run full"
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

NTFY_TOPIC="my-backup-topic"

on_success() { ntfy_send default "$1" "${HOST}: success"; }
on_error() { ntfy_send high "$1" "${HOST}: error"; }
on_premature() { ntfy_send urgent "$1" "${HOST}: premature"; }
```

- `use NAME` loads a definition-only plugin from `PREACH_PLUGINS`. Idempotent.
- `ntfy_send PRIORITY MESSAGE [TITLE] [TOPIC]` sends a notification through
  ntfy (`NTFY_TOPIC` is the default topic and an explicit `TOPIC` overrides it;
  `NTFY_SERVER` defaults to `https://ntfy.sh`; optional `NTFY_TITLE`,
  `NTFY_TAGS`, `NTFY_TOKEN`, `NTFY_TIMEOUT`).
- `known SUBJECT` is optional and fails closed: if omitted, every subject is
  unknown. Unknown `add` emits `on_unknown`, unknown `remove` is silent. To
  handle every subject with a single configuration, define
  `known() { return 0; }` and ignore `$PREACH_SUBJECT` in `handle_add`.
- `handle_add` is the add transaction. It calls primitives; core runs it under
  the per-profile, per-subject lock and cleans up on every exit path.
- `mount_open DRIVER ARGS...` calls `<driver>_mount ARGS...`, which must print
  a single-line handle, and registers `(DRIVER, HANDLE)` for release via
  `<driver>_unmount HANDLE` in reverse order.
- `run_job ARGS...` runs argv directly (`setsid`, no shell) in its own session.
  Use `run_job bash -c "$cmd"` when shell syntax is wanted. Non-zero status is
  an error. The child pid is stored in the lock state so `remove` can kill the
  whole process group.
- `log MSG`, `die MSG`, `fail MSG` are public helpers; `fail` emits `on_error`
  then exits 1.

Exported to jobs and hooks: `PREACH_SUBJECT`, `PREACH_ACTION`, `PREACH_PHASE`,
`PREACH_PROFILE`, `PREACH_PROFILE_DIR`. Profile-exported variables such as
`DEST` are inherited by jobs and hooks. Hooks receive the event message as
their first argument (`$1`); the event is the hook function name.

### Event hooks

Hooks are functions defined by the profile and run **detached** (own session,
lock fd closed, stdout discarded, stderr kept), so media and notifications
never block the disk operation or hold its lock:

| Event | Emitted when |
| --- | --- |
| `on_add` | add starts for a known subject |
| `on_unknown` | add for an unknown subject |
| `on_remove` | remove while idle, or add finished before it was observed |
| `on_premature` | remove interrupted an active add |
| `on_success` | handler returned and every resource was released |
| `on_error` | any failure in add |

Omitted hooks do nothing. Phases: `waiting`, `mounting`, `mounted`, `running`,
`unmounting`, `done`, `idle`, `unknown`.

## Privileges

The core, profiles and plugins run as the invoking user: there is no root
check, no `runuser` and no privilege switching. Operations that need root
(e.g. an alternative mount driver) belong in a plugin backed by a root-owned
policy, never in a profile.

## udev integration

`samples/99-preach.rules` starts preach through `systemd-run` as the
desktop user with `HOME` and `XDG_RUNTIME_DIR`; the rule runs
`preach run backup $env{ACTION} $env{ID_FS_UUID}`. Populate the
`ENV{PREACH_*}` values at the top of the rule and the profile name in the
rule. Same triggers can come from systemd units,
cron or a shell: udev is just one caller of `run`.

## State and concurrency

State lives in `PREACH_STATE` (default `${XDG_RUNTIME_DIR:-/tmp}/preach-$UID`,
mode 700):

- The per-profile, per-subject lock (`locks/<profile>/<subject>.lock`) is
  also the live state of an active add: `pid`, `phase`, `child` and zero or
  more `res` lines (`driver<TAB>handle`). `_preach_lock`/`_preach_unlock` are
  internal. Different profiles do not block each other on the same subject.
- `add` holds the lock non-blocking for its whole lifecycle; a duplicate add
  is logged and ignored. `remove` tries non-blocking; if busy it reads the
  state, sends TERM, waits (`PREACH_REMOVE_GRACE`, default 8 s), then KILLs and
  tries again, kills any leftover job group and releases recorded resources.
- The lock file is unlinked on release; acquirers reopen the path after
  `flock` and compare inodes, retrying on mismatch (same trick as frown).
- If an `add` was SIGKILLed, the stale state file is picked up by the next
  `remove` (or add): its resources are released and its child killed.
- Hooks are fire-and-forget; audio is serialised by the plugin's
  `${PREACH_STATE}/audio.lock`.

## Tests

```sh
./tests/run.sh
```

No root or mount namespace: tests run as the current user with a temp
`PREACH_STATE`, a temp profile search path, a fake `by-uuid` directory and
`mount`/`umount`/`findmnt`/`sync` shims on `PATH`. Covered:
usage/profile resolution/list, success with `DEST`, hooks/audio/volume restore,
unknown subject and missing `known()`, missing mountpoint/device, mount/job
failure, duplicate add,
per-profile locks, premature removal with job group termination and resource
release, idle remove, done-phase race, stale child/resource cleanup.

Last run: **77 passed, 0 failed**.

## Known limitations

- Real mount/umount, `frown run full`, `mpv`, `pactl` and ntfy delivery have
  not been exercised end-to-end on hardware; tests use shims.
- The sample profile has no audio files wired yet; hooks only notify.
- Hooks are asynchronous: ordering between events and delivery is not
  guaranteed.
- Profiles, plugins and the script currently live in a user-owned source
  directory; that is fine because nothing runs as root. The udev rule is the
  only root-owned piece and starts preach as the user.

## Development

preach is developed with the assistance of large language models (LLM-assisted
programming). Code, documentation and tests are generated and reviewed with
LLM support, and remain under human direction and responsibility.

## License

MIT. See [LICENSE](LICENSE).
