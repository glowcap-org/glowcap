#!/usr/bin/env bash
# Black-box .devcontainer/bin/cache.sh for `zig build infrastructure-check`.
#
# This test takes no arguments or configuration. Every cache is a directory
# made under mktemp -d, so no real volume is read or removed. It emits only
# failures and removes its processes and files on exit.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cache_script="${repo_root}/.devcontainer/bin/cache.sh"
unset GLOWCAP_CACHE_DIR ZIG_LOCAL_CACHE_DIR GLOWCAP_BUILD_LEASE_FILE GLOWCAP_BUILD_LEASE_TIMEOUT

scratch="$(mktemp -d)"
scratch="$(cd "${scratch}" && pwd -P)"
holder_pid=""
cleanup() {
    if [[ -n "${holder_pid}" ]]; then
        kill "${holder_pid}" 2>/dev/null || true
        wait "${holder_pid}" 2>/dev/null || true
    fi
    rm -rf -- "${scratch}"
}
trap cleanup EXIT

fail() {
    echo "test/cache: $*" >&2
    exit 1
}

kib_file() {
    head -c "$(($2 * 1024))" /dev/zero >"$1"
}

cache="${scratch}/glowcap-dev-tree1-zig-work"
other="${scratch}/glowcap-dev-tree2-zig-work"
lease="${scratch}/build.lock"
for root in "${cache}" "${other}"; do
    mkdir -p "${root}/zig-local/o" "${root}/zig-pkg" "${root}/cargo/aaaa/release/incremental/crate" \
        "${root}/cargo/aaaa/debug/incremental/crate" "${root}/cargo/bbbb/release/deps"
    kib_file "${root}/zig-local/o/object" 900
    kib_file "${root}/zig-pkg/package" 50
    kib_file "${root}/cargo/aaaa/release/incremental/crate/state" 400
    kib_file "${root}/cargo/aaaa/debug/incremental/crate/state" 200
    kib_file "${root}/cargo/bbbb/release/deps/lib" 100
done

service_lock="${scratch}/service.lock"
run() {
    GLOWCAP_CACHE_DIR="${cache}" GLOWCAP_BUILD_LEASE_FILE="${lease}" GLOWCAP_SERVICE_LOCK_FILE="${service_lock}" \
        bash "${cache_script}" "$@"
}

# size: the total and the three largest parts, largest first.
output="$(run size)"
parts="$(printf '%s\n' "${output}" | grep -c '^part ')"
[[ ${parts} -eq 3 ]] || fail "size listed ${parts} parts, want 3: ${output}"
printf '%s\n' "${output}" | grep -q "^total " || fail "size printed no total: ${output}"
first="$(printf '%s\n' "${output}" | grep '^part ' | head -n 1)"
[[ ${first} == *"${cache}/zig-local" ]] || fail "largest part is not zig-local: ${first}"
if printf '%s\n' "${output}" | grep -q "${cache}/zig-pkg"; then
    fail "size listed a fourth part: ${output}"
fi

# Usage and a missing volume are refused before any effect.
status=0
bash "${cache_script}" >/dev/null 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "no verb exited ${status}, want 2"
status=0
bash "${cache_script}" burn >/dev/null 2>&1 || status=$?
[[ ${status} -eq 2 ]] || fail "unknown verb exited ${status}, want 2"
status=0
GLOWCAP_CACHE_DIR="${scratch}/missing" bash "${cache_script}" size >/dev/null 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "size of a missing volume exited ${status}, want 1"

# prune refuses while a build holds the lease, and removes nothing.
python3 - "${lease}" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
os.write(fd, b"held\n")
time.sleep(60)
PY
holder_pid=$!
for _ in {1..200}; do
    [[ -s ${lease} ]] && break
    sleep 0.01
done
[[ -s ${lease} ]] || fail "the lease holder never started"
status=0
refusal="$(run prune 2>&1)" || status=$?
[[ ${status} -eq 75 ]] || fail "prune under a held lease exited ${status}, want 75: ${refusal}"
[[ ${refusal} == *"another build owns this worktree"* && ${refusal} == *"held"* ]] ||
    fail "prune refusal does not show the lease owner: ${refusal}"
[[ -e ${cache}/zig-local/o/object && -e ${cache}/cargo/aaaa/release/incremental/crate/state ]] ||
    fail "prune removed files while the lease was held"
kill "${holder_pid}"
wait "${holder_pid}" 2>/dev/null || true
holder_pid=""

# prune refuses while a service holds the shared service lock, removes nothing,
# and says what the lock file names.
printf 'pid: 1 command: zig build rooms-dev\n' >"${service_lock}"
python3 - "${service_lock}" "${scratch}/service-held" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR)
fcntl.flock(fd, fcntl.LOCK_SH)
open(sys.argv[2], "w").close()
time.sleep(60)
PY
holder_pid=$!
for _ in {1..300}; do
    [[ -e ${scratch}/service-held ]] && break
    sleep 0.01
done
[[ -e ${scratch}/service-held ]] || fail "the service lock holder never started"
status=0
refusal="$(run prune 2>&1)" || status=$?
[[ ${status} -eq 75 ]] || fail "prune under a running service exited ${status}, want 75: ${refusal}"
[[ ${refusal} == *"another service owns this worktree"* && ${refusal} == *"zig build rooms-dev"* &&
    ${refusal} == *"stop it, then retry"* ]] || fail "prune refusal does not name the service: ${refusal}"
[[ -e ${cache}/zig-local/o/object ]] || fail "prune removed files under a running service"
kill "${holder_pid}"
wait "${holder_pid}" 2>/dev/null || true
holder_pid=""

# A service lock file nobody holds is not a running service.
# prune removes exactly zig-local and the Cargo incremental directories. It
# runs under a free-space reading below the floor, which a build would not.
output="$(GLOWCAP_CACHE_FREE_BYTES=1048576 run prune)"
for gone in "${cache}/zig-local" "${cache}/cargo/aaaa/release/incremental" "${cache}/cargo/aaaa/debug/incremental"; do
    [[ ! -e ${gone} ]] || fail "prune left ${gone}"
    [[ ${output} == *"${gone}"* ]] || fail "prune did not report ${gone}: ${output}"
done
for kept in "${cache}/zig-pkg/package" "${cache}/cargo/bbbb/release/deps/lib" "${cache}/cargo/aaaa/release"; do
    [[ -e ${kept} ]] || fail "prune removed ${kept}"
done
[[ ${output} =~ freed\ [0-9.]+\ MiB ]] || fail "prune reported the wrong total: ${output}"

# Another worktree's volume is not touched.
[[ -e ${other}/zig-local/o/object && -e ${other}/cargo/aaaa/release/incremental/crate/state ]] ||
    fail "prune reached another worktree's volume"

# A second prune finds nothing and succeeds.
output="$(run prune)"
[[ ${output} == *"freed 0 KiB"* ]] || fail "a second prune freed something: ${output}"

# A relative cache root is refused by both verbs.
for verb in size prune; do
    status=0
    GLOWCAP_CACHE_DIR="relative/cache" GLOWCAP_BUILD_LEASE_FILE="${lease}" bash "${cache_script}" "${verb}" >/dev/null 2>&1 || status=$?
    [[ ${status} -eq 2 ]] || fail "${verb} of a relative root exited ${status}, want 2"
done

# With no cache root named, nothing is assumed.
status=0
env -u GLOWCAP_CACHE_DIR -u ZIG_LOCAL_CACHE_DIR bash "${cache_script}" size >/dev/null 2>&1 || status=$?
[[ ${status} -eq 1 ]] || fail "size with no cache root named exited ${status}, want 1"

# The steps prune runs under its locks refuse a direct call and remove nothing.
for step in --under-lease --remove-all; do
    status=0
    GLOWCAP_CACHE_DIR="${other}" GLOWCAP_BUILD_LEASE_FILE="${lease}" bash "${cache_script}" "${step}" >/dev/null 2>&1 || status=$?
    [[ ${status} -eq 2 ]] || fail "a direct ${step} exited ${status}, want 2"
done
[[ -e ${other}/zig-local/o/object && -e ${other}/cargo/aaaa/release/incremental/crate/state ]] ||
    fail "a direct internal step removed files"

# size of a volume that holds only some parts still succeeds.
mkdir -p "${scratch}/partial/zig-local"
kib_file "${scratch}/partial/zig-local/object" 10
output="$(GLOWCAP_CACHE_DIR="${scratch}/partial" bash "${cache_script}" size)" ||
    fail "size of a partial volume failed"
[[ $(printf '%s\n' "${output}" | grep -c "^part ") -eq 1 ]] || fail "size of a partial volume listed the wrong parts: ${output}"

# A missing cache root is refused by both verbs, with no removal.
for verb in size prune; do
    status=0
    GLOWCAP_CACHE_DIR="${scratch}/missing" GLOWCAP_BUILD_LEASE_FILE="${lease}" bash "${cache_script}" "${verb}" >/dev/null 2>&1 || status=$?
    [[ ${status} -eq 1 ]] || fail "${verb} of a missing volume exited ${status}, want 1"
done

# A build that starts while prune removes is refused: prune holds the lease for
# the whole removal. A stand-in rm announces the removal and waits for release.
mkdir -p "${scratch}/slow/zig-local" "${scratch}/shim"
slow="${scratch}/slow"
real_rm="$(command -v rm)"
printf '%s\n' '#!/usr/bin/env bash' \
    "touch \"${scratch}/removing\"" \
    "while [[ ! -e \"${scratch}/release\" ]]; do sleep 0.01; done" \
    "exec \"${real_rm}\" \"\$@\"" >"${scratch}/shim/rm"
chmod +x "${scratch}/shim/rm"
PATH="${scratch}/shim:${PATH}" GLOWCAP_CACHE_DIR="${slow}" GLOWCAP_BUILD_LEASE_FILE="${lease}" \
    bash "${cache_script}" prune >"${scratch}/prune-output" 2>&1 &
holder_pid=$!
for _ in {1..300}; do
    [[ -e ${scratch}/removing ]] && break
    sleep 0.01
done
[[ -e ${scratch}/removing ]] || fail "prune never began removing"
status=0
GLOWCAP_BUILD_LEASE_FILE="${lease}" python3 "${repo_root}/.devcontainer/bin/build-lease" true >/dev/null 2>&1 || status=$?
[[ ${status} -eq 75 ]] || fail "a build started during prune and exited ${status}, want 75"
: >"${scratch}/release"
wait "${holder_pid}" || fail "prune failed: $(cat "${scratch}/prune-output")"
holder_pid=""
[[ ! -e ${slow}/zig-local ]] || fail "the held prune did not finish its removal"
GLOWCAP_BUILD_LEASE_FILE="${lease}" python3 "${repo_root}/.devcontainer/bin/build-lease" true ||
    fail "prune left the lease held"
