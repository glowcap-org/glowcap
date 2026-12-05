#!/usr/bin/env bash
# This worktree's build cache volume: how big it is, and how to shrink it.
#   cache.sh size     the volume's total and its three largest parts
#   cache.sh prune    remove Zig's local compile cache and every Cargo
#                     incremental directory, which nothing collects
#
# Caller: a person or agent in the worktree root, through the devcontainer
# front: `.agents/skills/work/bin/glowcap-dev bash .devcontainer/bin/cache.sh size`.
# The build front's disk-floor refusal (exit 74) names the prune command.
# `prune` removes as a command of `build-lease` with its free-space floor
# skipped, so the one lease implementation holds the lock for the whole removal.
# It also holds the services' lock file (the one `service-group.py --lock-file`
# names) exclusively, so it refuses while a service of this worktree runs.
#
# The volume is `glowcap-dev-<worktree>-zig-work`, mounted in this worktree's
# container only, so no other worktree's cache is reachable. The cache root is
# GLOWCAP_CACHE_DIR, else the parent of ZIG_LOCAL_CACHE_DIR, as build-lease
# reads it. GLOWCAP_BUILD_LEASE_FILE selects the lease file (default
# .local/glowcap-build.lock under the current directory). Exit codes: 0 done,
# 1 no cache volume or a removal failed, 2 invalid usage, 75 a build holds the
# lease or a service of this worktree runs. Needs bash 3.2, python3 (for
# build-lease and service-group.py), and POSIX du and find.
set -euo pipefail

cache_root=${GLOWCAP_CACHE_DIR:-${ZIG_LOCAL_CACHE_DIR:+${ZIG_LOCAL_CACHE_DIR%/zig-local}}}
# Set by `prune` for the two steps it runs under its locks.
leased_marker=GLOWCAP_CACHE_PRUNE_LEASED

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

# Every verb passes here before it reads or removes anything.
require_volume() {
    if [[ -z ${cache_root} ]]; then
        echo "cache.sh: no cache volume is named; run it through glowcap-dev inside this worktree's devcontainer" >&2
        exit 1
    fi
    case ${cache_root} in
        /?*) ;;
        *) echo "cache.sh: the cache root must be an absolute path, not '${cache_root}'" >&2; exit 2 ;;
    esac
    if [[ ! -d ${cache_root} ]]; then
        echo "cache.sh: no cache volume at ${cache_root}; run it through glowcap-dev inside this worktree's devcontainer" >&2
        exit 1
    fi
}

# The steps `prune` runs under its locks refuse a direct call, which would
# remove with no lock held.
require_leased() {
    if [[ -z ${!leased_marker:-} ]]; then
        echo "cache.sh: $1 runs only inside \`cache.sh prune\`" >&2
        exit 2
    fi
    require_volume
}

size() {
    require_volume
    echo "total  $(human "$(kib "${cache_root}")")  ${cache_root}"
    local part
    while IFS= read -r part; do
        if [[ -e ${part} ]]; then
            printf '%s\t%s\n' "$(kib "${part}")" "${part}"
        fi
    done < <(parts) | sort -rn | head -n 3 | while IFS=$'\t' read -r size path; do
        echo "part   $(human "${size}")  ${path}"
    done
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

# The removal, run by build-lease while it holds the lease.
remove_all() {
    require_leased --remove-all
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

prune() {
    require_volume
    export "${leased_marker}=1"
    exec python3 "$(sibling build-lease)" --ignore-free-space-floor bash "${BASH_SOURCE[0]}" --under-lease
}

sibling() {
    echo "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$1"
}

# Runs as a command of the build lease. A running service holds a shared lock
# on its lock file, so the removal takes that file's lock exclusively, through
# the same build-lease, and refuses while a service holds it.
under_lease() {
    require_leased --under-lease
    local status=0 service_lock
    service_lock=$(python3 "$(sibling service-group.py)" --lock-file)
    GLOWCAP_BUILD_LEASE_FILE=${service_lock} \
        python3 "$(sibling build-lease)" --ignore-free-space-floor --lock-subject service \
        bash "${BASH_SOURCE[0]}" --remove-all || status=$?
    if [[ ${status} -eq 75 ]]; then
        echo "cache.sh: a service of this worktree is running (its text is above); stop it, then retry" >&2
    fi
    exit "${status}"
}

[[ $# -eq 1 ]] || usage
case $1 in
    size) size ;;
    prune) prune ;;
    --under-lease) under_lease ;;
    --remove-all) remove_all ;;
    *) usage ;;
esac
