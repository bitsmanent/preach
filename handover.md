# preach — design notes

## Purpose

`preach` is an unprivileged, event-driven lifecycle runner. It reacts to
`add`/`remove` events for a subject: it runs the profile transaction, tracks
resources acquired by the profile, releases them on every exit path, and emits
detached hooks. It routes events to the selected profile, but the core is more
than a dispatcher: it owns locking, state, job control and resource cleanup.
udev is one trigger, not part of the core.

## Layout

```
bin/preach              # CLI/runner: list | run PROFILE add|remove SUBJECT
lib/preach.sh           # functions only: use, lock/state (_preach_*), mount_open,
                          # run_job, fail/log/die, _preach_emit, _preach_add/_preach_remove
plugins/block.sh          # block mount/unmount by UUID or device path
plugins/audio.sh          # audio_play (state-dir lock, volume save/restore)
plugins/ntfy.sh           # ntfy_send (ntfy.sh, server/URL overridable)
samples/sample-profile.sh # example profile, never auto-loaded
samples/99-preach.rules # example udev rule, desktop user
tests/run.sh, tests/shims # isolated tests, no root
```

Profiles are flat bash files in `PREACH_PROFILES`
(`~/.config/preach/profiles`), sourced by the runner, selected by
name (no paths). The distribution ships no profiles, only samples, like
frown. `PREACH_PROFILE` (name) and `PREACH_PROFILE_DIR` (resolved dir) are exported
so hooks can re-source the profile.

## Core invariants

- Functions in `lib/preach.sh` are definitions only; no side effects on source.
  The runner sources core, resolves the profile name via `_preach_pick`, sources
  it, and dispatches.
- Internal lifecycle helpers are `_preach_*` (lock, unlock, state write/load,
  cleanup, kill_group, emit). They are not a public vocabulary.
- Public primitives: `use`, `log`, `die`, `fail`, `mount_open`, `run_job`.
- `use NAME` loads `NAME.sh` from `PREACH_PLUGINS` (definition-only, idempotent).
- `mount_open DRIVER ARGS...` calls `<driver>_mount ARGS...` in a subshell; the
  plugin prints one handle line. The core records `DRIVER<TAB>HANDLE` and
  releases via `<driver>_unmount HANDLE` in reverse order. Plugins own device
  discovery, verification and process teardown; the core only guarantees that
  release is called.
- `run_job ARGS...` runs argv directly in a new session (no eval/shell unless
  the profile asks for `bash -c`), records the child pid, and fails on non-zero
  status. `remove` kills the whole process group.
- One per-profile, per-subject lock file,
  `${PREACH_STATE}/locks/<PREACH_PROFILE>/<subject>.lock`, on fd 9. It
  is both the mutex and the add state (`pid`, `phase`, `child`, `res` lines).
  Acquire: open, flock, reopen and compare dev:inode, retry on mismatch.
  Release: unlink then close. SIGKILL leaves a stale state file; the next
  add/remove releases its resources and kills its child.
- `add`: check `known` (optional predicate; undefined means unknown, fail
  closed), lock non-blocking, trap EXIT
  cleanup; run `handle_add`; on success release resources, phase done, emit
  `on_success`; any failure `fail` emits `on_error` and exits 1; TERM/INT exit
  130 without `on_error`.
- `remove`: unknown -> silent; lock free -> release stale recorded resources,
  emit `on_remove`; busy -> read state, silent if phase done, TERM add, wait
  grace, KILL if needed, refresh state, kill child, release resources, emit
  `on_premature` (or `on_remove` if the add vanished before observation).
- Hooks are profile functions (`on_add`, `on_unknown`, `on_remove`,
  `on_premature`, `on_success`, `on_error`) run detached with a fresh shell
  that sources core + profile, inheriting exported `PREACH_*` and profile vars.
  The event is the function name; the message is passed as `$1`, not exported
  as a global variable.

## Privilege model

- Everything runs as the invoking user. No `runuser`/`sudo` in the core and no
  root-owned profile validation: profiles and plugins are user-owned, like
  frown profiles.
- Operations that need root belong in plugins backed by a root-owned policy;
  the profile does not escalate privileges.
- udev rule: `systemd-run --uid=... --setenv=HOME=...` starts the user process;
  state lives in `XDG_RUNTIME_DIR`, hooks/jobs see the user session.

## Tests

`./tests/run.sh` runs unprivileged with temp `PREACH_STATE`, temp profile search
path, fake `by-uuid`, and PATH shims for mount/umount/findmnt/sync.
77 checks cover profile resolution/list/shadowing, success, hooks/audio,
failures, duplicate add, per-profile locks, premature removal,
idle/done/stale cleanup.
## Tradeoffs

- Core cannot guarantee "filesystem unmounted" generically: plugin contract.
- `remove` hooks run in a fresh shell that did not execute `handle_add`, so
  variables exported only during add (e.g. `DEST`) are visible to hooks fired
  by the add process (success/error) but not to idle/premature remove hooks;
  the profile can compute them from the subject if needed.
- Hooks are fire-and-forget; event ordering/delivery not guaranteed.
- `audio.lock` stays in `PREACH_STATE`.

## Transferable concepts for frown

- `use` as the plugin loader (idempotent, definition-only, colon search path).
- Internal lifecycle helpers prefixed (`_fr_*`): lock and runner state stay
  private; public surface is primitives only.
- Profile as plain bash with hooks/primitives instead of command strings/eval.
- Resource tracking in the runner: primitives register cleanup so every exit
  path releases/tears down what the profile acquired.
