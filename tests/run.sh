#!/bin/bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/bin/preach"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/preach-test.XXXXXX")
PASS=0
FAIL=0

cleanup() {
	jobs -p | xargs -r kill -KILL 2>/dev/null || true
	rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$TMP/fake" "$TMP/mnt" "$TMP/state" "$TMP/profiles" "$TMP/by-uuid"
cp "${ROOT}"/tests/shims/* "$TMP/bin/"
chmod 755 "$TMP/bin/"*

export PATH="${TMP}/bin:${PATH}"
FAKE_DIR="${TMP}/fake"
CASE=0
export PREACH_STATE="${TMP}/state"
export PREACH_PLUGINS="${ROOT}/plugins:${TMP}/plugins"
export PREACH_PROFILES="${TMP}/profiles"
export PREACH_BY_UUID="${TMP}/by-uuid"
export PREACH_DEVICE_WAIT=2
export PREACH_REMOVE_GRACE=2

BLOCK=$(/usr/bin/findmnt -n -o SOURCE / 2>/dev/null | head -n1 || true)
if [[ -z "${BLOCK}" || ! -b "${BLOCK}" ]]; then
	BLOCK=$(find /dev -maxdepth 1 -type b 2>/dev/null | head -n1 || true)
fi
if [[ -z "${BLOCK}" || ! -b "${BLOCK}" ]]; then
	printf 'SKIP - no block device available for fake by-uuid links\n' >&2
	exit 0
fi

UUID="TEST-0001"
MP="${TMP}/mnt"
PROFILE="test"
CFG="${PREACH_PROFILES}/${PROFILE}.sh"
SOUND="${TMP}/sound"
printf 'sound' >"${SOUND}"
chmod 644 "${SOUND}"

cat >"${TMP}/player" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${FAKE_DIR}/played"
cp "${FAKE_DIR}/volume" "${FAKE_DIR}/played_volume" 2>/dev/null || true
sleep 0.2
EOF
cat >"${TMP}/volget" <<'EOF'
#!/bin/bash
cat "${FAKE_DIR}/volume"
EOF
cat >"${TMP}/volset" <<'EOF'
#!/bin/bash
printf '%s' "$1" >"${FAKE_DIR}/volume"
EOF
chmod 755 "${TMP}/player" "${TMP}/volget" "${TMP}/volset"

ok() { PASS=$((PASS + 1)); printf 'ok - %s\n' "$1"; }
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL - %s\n' "$1" >&2
	if [[ -s "${TMP}/stderr" ]]; then sed 's/^/    /' "${TMP}/stderr" >&2; fi
	if [[ -s "${FAKE_DIR}/notify" ]]; then sed 's/^/    notify: /' "${FAKE_DIR}/notify" >&2; fi
}
check() {
	local desc=$1
	shift
	if "$@"; then ok "${desc}"; else bad "${desc}"; fi
}
check_eq() {
	local desc=$1 got=$2 want=$3
	if [[ "${got}" == "${want}" ]]; then ok "${desc}"; else bad "${desc} (got='${got}' want='${want}')"; fi
}
check_rc() {
	local desc=$1 want=$2
	if ((last_rc == want)); then ok "${desc}"; else bad "${desc} (rc=${last_rc} want=${want})"; fi
}
run_cmd() {
	if "$@" >"${TMP}/stdout" 2>"${TMP}/stderr"; then last_rc=0; else last_rc=$?; fi
}
wait_for() {
	local i
	for ((i = 0; i < 500; i++)); do
		"$@" && return 0
		sleep 0.01
	done
	return 1
}
notify_has() { grep -qF -- "$1" "${FAKE_DIR}/notify" 2>/dev/null; }
notify_lacks() { ! grep -qF -- "$1" "${FAKE_DIR}/notify" 2>/dev/null; }
volume_is() { [[ "$(cat "${FAKE_DIR}/volume" 2>/dev/null)" == "$1" ]]; }
lock_path() { printf '%s/locks/%s/%s.lock' "${PREACH_STATE}" "${PROFILE}" "${UUID}"; }
state_get() { awk -F '\t' -v k="$1" '$1 == k {print $2; exit}' "${2:-$(lock_path)}" 2>/dev/null || true; }
wait_phase() {
	local i
	for ((i = 0; i < 400; i++)); do
		[[ "$(state_get phase)" == "$1" ]] && return 0
		sleep 0.01
	done
	return 1
}
is_alive() {
	local pid=$1 state
	kill -0 "${pid}" 2>/dev/null || return 1
	state=$(awk '{print $3}' "/proc/${pid}/stat" 2>/dev/null || true)
	[[ "${state}" != "Z" ]]
}

reset_env() {
	CASE=$((CASE + 1))
	FAKE_DIR="${TMP}/fake-${CASE}"
	export FAKE_DIR
	rm -rf "${PREACH_STATE}" "${MP}" "${FAKE_DIR}"
	mkdir -p "${MP}" "${FAKE_DIR}" "${TMP}/by-uuid"
	: >"${FAKE_DIR}/mounts"
	rm -f "${FAKE_DIR}/notify" "${FAKE_DIR}/job_dest" "${FAKE_DIR}/played" \
		"${FAKE_DIR}/played_volume" "${FAKE_DIR}/volume" \
		"${TMP}/stdout" "${TMP}/stderr"
	printf '50' >"${FAKE_DIR}/volume"
	ln -sf "${BLOCK}" "${TMP}/by-uuid/${UUID}"
	rm -f "${TMP}/by-uuid/UNKNOWN-UUID"
	rm -f "${PREACH_PROFILES}/other.sh" "${PREACH_PROFILES}/list.sh"
}

write_profile() {
	local job=${1:-true} mp=${2-${MP}} opts=${3-nosuid,nodev} name=${4:-${PROFILE}}
	local file="${PREACH_PROFILES}/${name}.sh"
	local q_job q_mp q_opts q_uuid q_sound q_volget q_volset q_player
	q_job=$(printf '%q' "${job}")
	q_mp=$(printf '%q' "${mp}")
	q_opts=$(printf '%q' "${opts}")
	q_uuid=$(printf '%q' "${UUID}")
	q_sound=$(printf '%q' "${SOUND}")
	q_volget=$(printf '%q' "${TMP}/volget")
	q_volset=$(printf '%q' "${TMP}/volset")
	q_player=$(printf '%q' "${TMP}/player")
	cat >"${file}" <<EOF
use block
use audio
use ntfy

known() { [[ \$1 == ${q_uuid} ]]; }

handle_add() {
	local mp=${q_mp} opts=${q_opts}
	[[ -n \$mp ]] || fail "missing mountpoint for subject \${PREACH_SUBJECT}"
	export DEST=\$mp
	mount_open block "\$PREACH_SUBJECT" "\$mp" "\$opts"
	run_job bash -c ${q_job}
}

on_unknown() { ntfy_send low "\$1" on_unknown; }
on_remove() { ntfy_send low "\$1" on_remove; }
on_premature() { ntfy_send urgent "\$1" on_premature custom-topic; }
on_success() { audio_play ${q_sound}; ntfy_send default "\$1" on_success; }
on_error() { ntfy_send high "\$1" on_error; }

AUDIO_MAX_SECONDS=5
AUDIO_VOLUME=65
VOLUME_GET=(${q_volget})
VOLUME_SET=(${q_volset})
AUDIO_PLAYER=(${q_player})
NTFY_TOPIC=test
EOF
	chmod 600 "${file}"
}

# --- usage, profile resolution, list ----------------------------------------

reset_env
write_profile true

run_cmd "${SCRIPT}"
check_rc "missing arguments return 2" 2
run_cmd "${SCRIPT}" bogus
check_rc "unknown command returns 2" 2
run_cmd "${SCRIPT}" list extra
check_rc "list with arguments returns 2" 2
run_cmd "${SCRIPT}" run "${PROFILE}" bogus "${UUID}"
check_rc "unknown action returns 2" 2
run_cmd "${SCRIPT}" run "${PROFILE}" add
check_rc "missing subject returns 2" 2
run_cmd "${SCRIPT}" run "${PROFILE}" add "bad/uuid"
check_rc "invalid subject returns 2" 2
run_cmd "${SCRIPT}" run "bad/name" add "${UUID}"
check_rc "invalid profile returns 2" 2
run_cmd "${SCRIPT}" run nosuch add "${UUID}"
check_rc "missing profile returns 1" 1
check "missing profile is logged" grep -q "profile not found: nosuch" "${TMP}/stderr"

mkdir -p "${TMP}/profiles2"
cp "${CFG}" "${TMP}/profiles2/mine.sh"
run_cmd env PREACH_PROFILES="${PREACH_PROFILES}:${TMP}/profiles2" "${SCRIPT}" list
check_rc "list returns 0" 0
check "list shows profile names" grep -qx "test" "${TMP}/stdout"
check "list shows extra profiles" grep -qx "mine" "${TMP}/stdout"
check "list dedups names" test "$(grep -cx "test" "${TMP}/stdout")" -eq 1

# --- add success, profile search, permissions -------------------------------

reset_env
write_profile "sh -c 'echo \$DEST > ${FAKE_DIR}/job_dest'"
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "add success returns 0" 0
check_eq "job sees DEST" "$(cat "${FAKE_DIR}/job_dest" 2>/dev/null || true)" "${MP}"
check "success unmounts" test ! -s "${FAKE_DIR}/mounts"
check "success removes lock" test ! -e "$(lock_path)"
check "success notification" wait_for notify_has "on_success|default|${UUID}|done|${MP}"
check "success notification carries message and URL" \
	wait_for notify_has "on_success|default|${UUID}|done|${MP}|subject ${UUID}: completed and released|https://ntfy.sh/test"
check "success plays audio" wait_for test -e "${FAKE_DIR}/played"
check_eq "audio set the configured volume" "$(cat "${FAKE_DIR}/played_volume" 2>/dev/null || true)" "65"
check "audio restored the volume" wait_for volume_is 50

reset_env
write_profile true
chmod 664 "${CFG}"
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "profile resolution (user-writable accepted)" 0
check "profile success notification" wait_for notify_has "on_success|default|${UUID}|done|${MP}"

reset_env
write_profile true
cp "${CFG}" "${TMP}/profiles2/${PROFILE}.sh"
run_cmd env PREACH_PROFILES="${TMP}/profiles2:${PREACH_PROFILES}" "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "profile resolves through search path" 0

reset_env
write_profile true
cp "${CFG}" "${PREACH_PROFILES}/list.sh"
run_cmd "${SCRIPT}" run list add "${UUID}"
check_rc "profile named list is reachable via run" 0
check "list profile notification" wait_for notify_has "on_success|default|${UUID}|done|${MP}"

# --- unknown disk -----------------------------------------------------------

reset_env
write_profile true
run_cmd "${SCRIPT}" run "${PROFILE}" add UNKNOWN-UUID
check_rc "unknown add returns 0" 0
check "unknown add notification" wait_for notify_has "on_unknown|low|UNKNOWN-UUID|unknown|"
check "unknown add mounts nothing" test ! -s "${FAKE_DIR}/mounts"

reset_env
write_profile true
sed -i '/^known()/d' "${CFG}"
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "add without known returns 0" 0
check "add without known emits on_unknown" wait_for notify_has "on_unknown|low|${UUID}|unknown|"
check "add without known mounts nothing" test ! -s "${FAKE_DIR}/mounts"
check "add without known creates no lock" test ! -e "$(lock_path)"

reset_env
write_profile true
sed -i '/^known()/d' "${CFG}"
run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
check_rc "remove without known returns 0" 0
check "remove without known stays silent" test ! -e "${FAKE_DIR}/notify"

# --- error paths ------------------------------------------------------------

reset_env
write_profile true "" nosuid
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "missing mountpoint returns 1" 1
check "missing mountpoint notification" wait_for notify_has "on_error|high|${UUID}|waiting|"
check "missing mountpoint creates no lock" test ! -e "$(lock_path)"

reset_env
write_profile true
rm -f "${TMP}/by-uuid/${UUID}"
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "missing device returns 1" 1
check "missing device notification" wait_for notify_has "on_error|high|${UUID}|mounting|${MP}"
check "missing device removes lock" test ! -e "$(lock_path)"

reset_env
write_profile true
run_cmd env FAKE_MOUNT_FAIL=1 "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "mount failure returns 1" 1
check "mount failure notification" wait_for notify_has "on_error|high|${UUID}|mounting|${MP}"
check "mount failure removes lock" test ! -e "$(lock_path)"

reset_env
write_profile "sh -c 'exit 7'"
run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
check_rc "job failure returns 1" 1
check "job failure logged" grep -q "command failed with status 7" "${TMP}/stderr"
check "job failure notification" wait_for notify_has "on_error|high|${UUID}|mounted|${MP}"
check "job failure unmounts" test ! -s "${FAKE_DIR}/mounts"
check "job failure removes lock" test ! -e "$(lock_path)"

# --- duplicate add and premature removal -----------------------------------

reset_env
write_profile "sleep 10"
"${SCRIPT}" run "${PROFILE}" add "${UUID}" 2>"${TMP}/add.err" &
add_pid=$!
if wait_phase running; then
	run_cmd "${SCRIPT}" run "${PROFILE}" add "${UUID}"
	check_rc "duplicate add returns 0" 0
	check "duplicate add is logged" grep -q "already running" "${TMP}/stderr"
	run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
	check_rc "remove after duplicate returns 0" 0
	if wait "${add_pid}" 2>/dev/null; then add_rc=0; else add_rc=$?; fi
	check_eq "duplicate add interrupted" "${add_rc}" "130"
else
	bad "add reaches running phase for duplicate test"
	kill -TERM "${add_pid}" 2>/dev/null || true
	wait "${add_pid}" 2>/dev/null || true
fi

reset_env
write_profile "sleep 10"
"${SCRIPT}" run "${PROFILE}" add "${UUID}" 2>"${TMP}/add.err" &
add_pid=$!
if wait_phase running; then
	write_profile true "${TMP}/mnt2" nosuid,nodev other
	run_cmd "${SCRIPT}" run other add "${UUID}"
	check_rc "different profile on same UUID is not blocked" 0
	check "other profile completes" wait_for notify_has "on_success|default|${UUID}|done|${TMP}/mnt2"
	run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
	check_rc "original profile remove returns 0" 0
	if wait "${add_pid}" 2>/dev/null; then add_rc=0; else add_rc=$?; fi
	check_eq "original profile add interrupted" "${add_rc}" "130"
else
	bad "add reaches running phase for profile lock test"
	kill -TERM "${add_pid}" 2>/dev/null || true
	wait "${add_pid}" 2>/dev/null || true
fi

reset_env
write_profile "sleep 30"
"${SCRIPT}" run "${PROFILE}" add "${UUID}" 2>"${TMP}/add.err" &
add_pid=$!
if wait_phase running; then
	child=$(state_get child)
	run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
	check_rc "premature remove returns 0" 0
	check "premature notification" wait_for notify_has "on_premature|urgent|${UUID}|running|"
	check "premature notification overrides topic" wait_for notify_has "|https://ntfy.sh/custom-topic"
	check "premature unmounts" test ! -s "${FAKE_DIR}/mounts"
	check "premature removes lock" test ! -e "$(lock_path)"
	if wait "${add_pid}" 2>/dev/null; then add_rc=0; else add_rc=$?; fi
	check_eq "interrupted add exits 130" "${add_rc}" "130"
	check "job child not alive" wait_for test ! -e "/proc/${child}/stat"
else
	bad "add reaches running phase for premature test"
	kill -TERM "${add_pid}" 2>/dev/null || true
	wait "${add_pid}" 2>/dev/null || true
fi

# --- remove races and stale child -----------------------------------------

reset_env
write_profile true
run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
check_rc "idle remove returns 0" 0
check "idle remove emits on_remove" wait_for notify_has "on_remove|low|${UUID}|idle|"
check "idle remove avoids premature" notify_lacks "on_premature"
check "idle remove leaves no lock" test ! -e "$(lock_path)"

reset_env
write_profile true
mkdir -p "$(dirname "$(lock_path)")"
chmod 700 "${PREACH_STATE}" "${PREACH_STATE}/locks" "$(dirname "$(lock_path)")"
printf 'pid\t999999\nphase\tdone\n' >"$(lock_path)"
flock "$(lock_path)" sleep 0.5 &
holder=$!
sleep 0.1
run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
check_rc "done phase remove returns 0" 0
sleep 0.2
check "done phase stays silent" test ! -e "${FAKE_DIR}/notify"
check "done phase leaves lock to add" test -e "$(lock_path)"
wait "${holder}" 2>/dev/null || true
rm -f "$(lock_path)"

reset_env
write_profile true
mkdir -p "$(dirname "$(lock_path)")"
chmod 700 "${PREACH_STATE}" "${PREACH_STATE}/locks" "$(dirname "$(lock_path)")"
printf '%s\t%s\n' "${BLOCK}" "${MP}" >>"${FAKE_DIR}/mounts"
setsid sleep 30 &
child=$!
printf 'pid\t999999\nphase\trunning\nchild\t%s\nres\tblock\t%s\n' "${child}" "${MP}" >"$(lock_path)"
flock "$(lock_path)" sleep 0.5 &
holder=$!
sleep 0.1
run_cmd "${SCRIPT}" run "${PROFILE}" remove "${UUID}"
check_rc "stale child remove returns 0" 0
check "stale child premature notification" wait_for notify_has "on_premature|urgent|${UUID}|running|"
check "stale child releases recorded resource" test ! -s "${FAKE_DIR}/mounts"
check "stale child removes lock" test ! -e "$(lock_path)"
if wait_for test ! -e "/proc/${child}/stat" && ! is_alive "${child}"; then
	ok "stale child killed even when add is dead"
else
	bad "stale child killed even when add is dead"
	kill -KILL "${child}" 2>/dev/null || true
fi
wait "${child}" 2>/dev/null || true
wait "${holder}" 2>/dev/null || true

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
((FAIL == 0))
