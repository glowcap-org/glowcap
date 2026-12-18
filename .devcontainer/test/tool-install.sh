#!/usr/bin/env bash
# Strict cold-seed proof for the managed tools: with a temporary empty
# install root and isolated configuration, every named harness installs its
# exact checkout seed through the real dispatcher, real PATH names, real
# downloads, real verification, and answers its seed version. A warm no-op
# proves nothing here; this gate exists because post-create only checks
# wiring and cannot establish that a seed bump is installable.
# Called by .github/workflows/agent-tools.yml, separately from product checks.
#
#   tool-install.sh --agents | <tool>...
#
# It never touches the shared cache (temporary root), never reads or writes
# real credentials (isolated configuration directories), and never sends a
# prompt to a vendor. Exit 0 only when every requested tool installed its
# exact seed and answered it. Runs inside the devcontainer; needs network.

set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=../lib/mod.sh
source "${dir}/lib/mod.sh"
glowcap_devcontainer_init "${dir}" checksums
glowcap_require_devcontainer "test/tool-install"

# shellcheck source=../tools/lib/registry.sh
source "${dir}/tools/lib/registry.sh"
# shellcheck source=../tools/lib/lifecycle.sh
source "${dir}/tools/lib/lifecycle.sh"

if [[ $# -eq 1 && "$1" == --agents ]]; then
    shift
    for tool in $(glowcap_tools_all); do
        policy="$(glowcap_tools_policy "${tool}")"
        if [[ "${policy}" == seed ]]; then
            set -- "$@" "${tool}"
        fi
    done
fi
if [[ $# -eq 0 ]]; then
    echo "usage: tool-install.sh --agents | <tool>..." >&2
    exit 64
fi

failures=0
checks=0
fail() {
    checks=$((checks + 1))
    failures=$((failures + 1))
    echo "tool-install: FAIL: $1" >&2
}
pass() {
    checks=$((checks + 1))
}

scratch=""
cleanup() {
    if [[ -n "${scratch}" ]]; then
        chmod -R u+w "${scratch}" 2>/dev/null || true
        rm -rf "${scratch}"
    fi
}
trap cleanup EXIT

scratch="$(mktemp -d)"
export GLOWCAP_TOOLS_CACHE_ROOT="${scratch}/installed"
bin_dir="${scratch}/bin"
mkdir -p "${bin_dir}"

# Every PATH name the registry manages answers through the real dispatcher.
for name in $(glowcap_tools_path_names); do
    ln -s "${dir}/tools/wrapper.sh" "${bin_dir}/${name}"
done

run_name() {
    glowcap_tools_isolated env PATH="${bin_dir}:${PATH}" GLOWCAP_DEVCONTAINER_DIR="${dir}" \
        GLOWCAP_TOOLS_CACHE_ROOT="${GLOWCAP_TOOLS_CACHE_ROOT}" npm_config_cache="${scratch}/npm-cache" "$@"
}

for tool in "$@"; do
    if ! glowcap_tools_registry_row "${tool}" >/dev/null; then
        fail "'${tool}' is not a managed tool"
        continue
    fi
    if ! seed="$(glowcap_tools_seed "${tool}")" || [[ -z "${seed}" ]]; then
        fail "'${tool}': cannot read its seed"
        continue
    fi
    started="$SECONDS"
    before="${failures}"
    if [[ "${tool}" == "playwright" ]]; then
        # No PATH names: the pinned browser asset is proven through the exec
        # front, which must supply the private browser directory, resolve both
        # required Chromium forms through the shared resolver, match the
        # package's own executablePath, and launch them. The package version
        # must equal the checkout's pin (the requirement it was installed for).
        cat > "${scratch}/pw-proof.sh" <<'PROOF'
set -euo pipefail
browsers="${PLAYWRIGHT_BROWSERS_PATH:?the exec front did not supply PLAYWRIGHT_BROWSERS_PATH}"
# shellcheck source=../lib/playwright.sh
source "${GLOWCAP_DEVCONTAINER_DIR}/lib/playwright.sh"
glowcap_playwright_binaries "${browsers}"
resolved="$(NODE_PATH="${browsers%/browser}/pkg/node_modules" node -e '
    const pw = require("playwright");
    const p = pw.chromium.executablePath();
    if (!p) { process.exit(1); }
    process.stdout.write(p + "\n" + require("playwright/package.json").version);
')"
resolved_path="$(head -1 <<<"${resolved}")"
pkg_version="$(tail -1 <<<"${resolved}")"
matched=""
for bin in "${playwright_bins[@]}"; do
    if [[ "$(dirname "${bin}")" == "$(dirname "${resolved_path}")" ]]; then matched=1; fi
    "${bin}" --version
done
[[ "${matched}" == 1 ]]
printf "pkg-version:%s\n" "${pkg_version}"
PROOF
        if ! out="$(run_name bash "${dir}/bin/tools.sh" exec playwright -- bash "${scratch}/pw-proof.sh" 2>"${scratch}/err-pw")"; then
            fail "'playwright': exec-front browser proof failed: $(tail -3 "${scratch}/err-pw")"
            continue
        fi
        if ! grep -Fxq "pkg-version:${seed}" <<< "${out}"; then
            fail "'playwright': expected the pinned package to be ${seed} in: ${out}"
            continue
        fi
        pass
    elif [[ "$(glowcap_tools_policy "${tool}")" != seed ]]; then
        fail "'${tool}' has no cold install proof"
        continue
    fi
    for name in $(glowcap_tools_names_for "${tool}"); do
        if ! out="$(run_name "${name}" --version 2>"${scratch}/err-${name}")"; then
            fail "'${tool}' via '${name}': cold install or exec failed: $(tail -3 "${scratch}/err-${name}")"
            continue
        fi
        if [[ "${out}" != *"${seed}"* ]]; then
            fail "'${tool}' via '${name}': expected seed ${seed} in: ${out}"
        else
            pass
        fi
    done
    [[ "${failures}" == "${before}" ]] || continue
    if ! current="$(glowcap_tools_selected_dir "${tool}")" || [[ -z "${current}" ]]; then
        fail "'${tool}': no valid selection after cold install"
        continue
    fi
    if [[ "$(glowcap_tools_receipt_field "${current}" tool)" != "${tool}" ||
          "$(glowcap_tools_receipt_field "${current}" version)" != "${seed}" ||
          "$(glowcap_tools_receipt_field "${current}" policy)" != "$(glowcap_tools_policy "${tool}")" ]]; then
        fail "'${tool}': expected a receipt for ${seed}"
        continue
    fi
    pass
    echo "tool-install: ${tool} ${seed} verified in $((SECONDS - started))s"
done

echo "tool-install: ${checks} checks, ${failures} failures"
if [[ "${failures}" -gt 0 ]]; then
    exit 1
fi
