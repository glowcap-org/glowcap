#!/usr/bin/env bash
# Confirm host binds are writable, assert pins and config sync, fill submodules.
# The project gate is zig build check, not this script.

set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/mod.sh
source "${dir}/lib/mod.sh"
glowcap_devcontainer_init "${dir}"
glowcap_require_devcontainer "hooks/post-create"
command -v zsh >/dev/null || {
    echo "hooks/post-create: zsh is not on PATH; the workspace user shell and the pane runtime require it" >&2
    exit 1
}

repo="$(cd "${dir}/.." && pwd)"

# Git refuses to read a repository whose directory belongs to another user, and
# a macOS bind mount carries the host user's numeric id into a container whose
# user is someone else, so every Git call in the workspace is refused until the
# checkout is named an exception. This runs before the first one, because
# env-sync.sh below reads the index to check committed file modes. A linked
# worktree keeps its administrative directory inside the primary checkout's
# common Git directory, mounted at its host path, so that path has the same
# owner and is named too; the primary checkout names it harmlessly twice.
# ~/.gitconfig sits in the container's writable layer rather than a host bind,
# so a rebuild starts clean, and the guard keeps a rerun of this hook from
# appending a duplicate.
for trusted in "${repo}" "$(glowcap_devcontainer_env_value "${dir}" GLOWCAP_GIT_COMMON_DIR)"; do
    [[ -n "${trusted}" ]] || continue
    if ! git config --global --get-all safe.directory 2>/dev/null | grep -qxF "${trusted}"; then
        git config --global --add safe.directory "${trusted}"
    fi
done

# The pre-commit hook under .agents/hooks formats staged files. Git reads it
# only through core.hooksPath, and a relative value resolves against each
# worktree's own top, so one entry in the shared config serves the primary
# checkout and every linked worktree. A checkout that chose another value keeps
# it and is told what that costs.
hooks_path="$(git -C "${repo}" config --get core.hooksPath || true)"
if [[ -z "${hooks_path}" ]]; then
    git -C "${repo}" config core.hooksPath .agents/hooks
elif [[ "${hooks_path}" != ".agents/hooks" ]]; then
    echo "hooks/post-create: core.hooksPath is ${hooks_path}, not .agents/hooks, so commits skip the pre-commit formatter" >&2
fi

mkdir -p \
    "${BUN_CACHE_DIR}" \
    "${BUN_INSTALL_CACHE_DIR}" \
    "${DENO_DIR}" \
    "${NPM_CACHE_DIR}" \
    "${PIP_CACHE_DIR}" \
    "${UV_CACHE_DIR}" \
    "${ZIG_CACHE_DIR}" \
    "${CACHE_ROOT}/zls" \
    "${CACHE_ROOT}/installed" \
    "${CARGO_HOME_RUNTIME}"
if [[ -n "${ZIG_LOCAL_CACHE_DIR:-}" && -n "${ZIG_LOCAL_PKG_DIR:-}" ]]; then
    # This target is the dedicated Docker volume, never a host bind. Own it as
    # the workspace user before probing it or starting the first build.
    sudo chown vscode:vscode "${ZIG_WORK_CACHE_DIR}"
    mkdir -p "${ZIG_LOCAL_CACHE_DIR}" "${ZIG_LOCAL_PKG_DIR}"
    python3 "${dir}/test/zig-cache-filesystem.py" "${ZIG_LOCAL_CACHE_DIR}"
fi

for path in "${GLOWCAP_CACHE_DIR}" "${CACHE_ROOT}" "${CARGO_HOME_RUNTIME}"; do
    probe="${path}/.write-test-$$"
    touch "${probe}"
    rm -f "${probe}"
done
if [[ -n "${ZIG_LOCAL_CACHE_DIR:-}" && -n "${ZIG_LOCAL_PKG_DIR:-}" ]]; then
    probe="${ZIG_LOCAL_CACHE_DIR}/.write-test-$$"
    touch "${probe}"
    rm -f "${probe}"
    probe="${ZIG_LOCAL_PKG_DIR}/.write-test-$$"
    touch "${probe}"
    rm -f "${probe}"
fi

# Once Zig local cache and packages have a home on the Docker volume, leftover
# checkout copies are unused. Remove them here, before a build, so the
# worktree is not carrying two caches. Racket bytecode is the same shape: it
# is gitignored generated state stamped with the compiler that wrote it, and
# a rebuild leaves it on the workspace bind, where the next Racket then
# refuses it with a version mismatch that does not name the pin.
if [[ -n "${ZIG_LOCAL_CACHE_DIR:-}" && -n "${ZIG_LOCAL_PKG_DIR:-}" ]]; then
    for leftover in \
        "${repo}/.zig-cache" \
        "${repo}/zig-pkg" \
        "${repo}/site/zig-pkg" \
        "${repo}/tools/consumer/zig-pkg"; do
        if [[ -e "${leftover}" ]]; then
            rm -rf "${leftover}"
        fi
    done
fi
while IFS= read -r leftover; do
    rm -rf "${leftover}"
done < <(find "${repo}" \
    \( -name node_modules -o -name .git -o -name zig-out -o -name target -o -name .zig-cache \) -prune \
    -o -type d -name compiled -prune -print)

# Image content, not a filling cache: raco pkg install writes here.
sudo chown -R vscode:vscode "${PLTUSERHOME}"
probe="${PLTUSERHOME}/.write-test-$$"
touch "${probe}"
rm -f "${probe}"

# Host binds: never recursively chown them from a container. The devcontainer
# user must still be able to use the host user's stores.
while IFS=: read -r _ path; do
    if [[ ! -r "${path}" || ! -w "${path}" ]]; then
        echo "hooks/post-create: host bind is not readable and writable: ${path}" >&2
        exit 1
    fi
done <<< "$(glowcap_devcontainer_host_home_bind_rows)"

bash "${dir}/test/env-sync.sh"
# env-sync.sh holds the Compose file to its contracts. This holds the running
# container to the Compose file: a container created before a variable was
# declared keeps running without it, and the service that wanted it falls back
# to a default nobody chose.
bash "${dir}/hooks/verify-compose-env.sh"
# Managed tools (the AI harnesses) install on first use through the checkout's
# dispatcher, so opening the container owes only the wiring: every managed
# command name resolves to the dispatcher, the dispatcher is readable, and the
# shared install root is writable. Installing here would defeat laziness and
# cannot prove a seed; the strict cold-seed check is a CI gate of its own.
# shellcheck source=../tools/lib/registry.sh
source "${dir}/tools/lib/registry.sh"
tools_wrapper="/workspaces/glowcap/.devcontainer/tools/wrapper.sh"
for managed_name in $(glowcap_tools_path_names); do
    if [[ "$(readlink "/usr/local/bin/${managed_name}" 2>/dev/null || true)" != "${tools_wrapper}" ]]; then
        echo "hooks/post-create: /usr/local/bin/${managed_name} does not link to the tools dispatcher" >&2
        exit 1
    fi
done
if [[ ! -r "${tools_wrapper}" ]]; then
    echo "hooks/post-create: the tools dispatcher is not readable at ${tools_wrapper}" >&2
    exit 1
fi
probe="${GLOWCAP_CACHE_DIR}/installed/.wiring-probe-$$"
touch "${probe}" && rm -f "${probe}"
# Linked worktrees do not inherit submodule working trees from the clone.
# CI checks them out with the repository; this hook fills them here so every
# checkout is a complete environment.
bash "${dir}/../conformance/bootstrap-submodules.sh"
bash "${dir}/hooks/verify-ptrace.sh"
# Lint the devcontainer's own scripts (and the repo-root glowcap shim the
# image links onto PATH), so a shellcheck finding fails container open and
# the CI infrastructure phase (ci/groups.py), which runs this script on
# every push. SCRIPTDIR resolves the relative `source=` directives beside
# each script, whatever the caller's working directory is.
# The lint covers every shell file this directory owns, wherever it sits:
# the scripts, the library modules, and the pane runtime's host half. The
# runtime's container half is zsh, a language this linter does not read, so
# it is not offered one. Settings live in .devcontainer/.shellcheckrc, so an
# editor and this hook agree.
mapfile -t devcontainer_shell_files < <(
    find "${dir}" -name '*.sh' | sort
)
shellcheck --external-sources --source-path=SCRIPTDIR \
    "${devcontainer_shell_files[@]}" "${dir}/pane/host/.bashrc" "${dir}/../glowcap"
# The other first-party scripts have no shared source path. Use Git's
# inventory so a checked-out dependency never becomes a lint input.
(
    cd "${repo}"
    git ls-files -z -- '*.sh' ':!.devcontainer/*' | xargs -0 -r shellcheck --severity=warning --
)
bash "${dir}/image/verify-toolchains.sh"
