#!/usr/bin/env bash
# This worktree's build cache volume: how big it is, and how to shrink it.
#   cache.sh size     the volume's total and its three largest parts
#   cache.sh prune    remove Zig's local compile cache and every Cargo
#                     incremental directory, which nothing collects
#
# Caller: a person or agent in the worktree root, through the devcontainer
# front: `.agents/skills/work/bin/glowcap-dev bash .devcontainer/bin/cache.sh size`.
# The build front's disk-floor refusal (exit 74) names the prune command.
#
# The volume is `glowcap-dev-<worktree>-zig-work`, mounted in this worktree's
# container only, so no other worktree's cache is reachable. Environment:
# GLOWCAP_CACHE_DIR selects another cache root (tests), GLOWCAP_BUILD_LEASE_FILE
# the lease file (default .local/glowcap-build.lock under the current
# directory). Exit codes: 0 done, 1 a removal failed, 2 invalid usage,
# 75 a build holds the lease. Needs bash 3.2, python3, and POSIX du and find.
set -euo pipefail

cache_root=${GLOWCAP_CACHE_DIR:-${ZIG_LOCAL_CACHE_DIR:+${ZIG_LOCAL_CACHE_DIR%/zig-local}}}
cache_root=${cache_root:-/home/vscode/.cache/glowcap-dev-zig-work}
lease_file=${GLOWCAP_BUILD_LEASE_FILE:-.local/glowcap-build.lock}

usage() {
    echo "usage: cache.sh size | prune" >&2
    exit 2
}

# Kibibytes under one path, 0 when it is absent.
kib() {
    if [[ -e $1 ]]; then
        du -sk "$1" | awk '{ print $1 }'
    else
        echo 0
    fi
}

human() {
    awk -v kib="$1" 'BEGIN {
        if (kib >= 1048576) printf "%.1f GiB", kib / 1048576
        else if (kib >= 1024) printf "%.1f MiB", kib / 1024
        else printf "%d KiB", kib
    }'
}

# The parts that can grow: Zig's local objects and packages, and each Cargo
# workspace's intermediate state.
parts() {
    printf '%s\n' "${cache_root}/zig-local" "${cache_root}/zig-pkg"
    if [[ -d ${cache_root}/cargo ]]; then
        find "${cache_root}/cargo" -mindepth 1 -maxdepth 1 -type d
    fi
}

incremental_dirs() {
    if [[ -d ${cache_root}/cargo ]]; then
        find "${cache_root}/cargo" -type d -name incremental -prune
    fi
}

size() {
    if [[ ! -d ${cache_root} ]]; then
        echo "cache.sh: no cache volume at ${cache_root}; run it through glowcap-dev inside this worktree's devcontainer" >&2
        exit 1
    fi
    echo "total  $(human "$(kib "${cache_root}")")  ${cache_root}"
    local part
    while IFS= read -r part; do
        [[ -e ${part} ]] && printf '%s\t%s\n' "$(kib "${part}")" "${part}"
    done < <(parts) | sort -rn | head -n 3 | while IFS=$'\t' read -r size path; do
        echo "part   $(human "${size}")  ${path}"
    done
}

lease_held() {
    [[ -e ${lease_file} ]] || return 1
    python3 - "${lease_file}" <<'PY'
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(0)
sys.exit(1)
PY
}

remove() {
    local path=$1 before
    before=$(kib "${path}")
    if ! rm -rf -- "${path}"; then
        echo "cache.sh: cannot remove ${path}" >&2
        failed=1
        return
    fi
    freed=$((freed + before))
    echo "removed $(human "${before}")  ${path}"
}

prune() {
    if lease_held; then
        echo "cache.sh: a build holds the lease (${lease_file}); inspect its owner there, then retry when it ends" >&2
        exit 75
    fi
    case ${cache_root} in
        /?*) ;;
        *) echo "cache.sh: the cache root must be an absolute path, not '${cache_root}'" >&2; exit 2 ;;
    esac
    local freed=0 failed=0 path
    # Collect first: removal changes what find would report.
    local targets=()
    while IFS= read -r path; do
        targets+=("${path}")
    done < <(incremental_dirs)
    [[ -e ${cache_root}/zig-local ]] && remove "${cache_root}/zig-local"
    for path in ${targets[@]+"${targets[@]}"}; do
        [[ -e ${path} ]] && remove "${path}"
    done
    echo "freed $(human "${freed}")"
    exit "${failed}"
}

[[ $# -eq 1 ]] || usage
case $1 in
    size) size ;;
    prune) prune ;;
    *) usage ;;
esac
