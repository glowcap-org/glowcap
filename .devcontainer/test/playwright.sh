#!/usr/bin/env bash
# Self-contained tests for the Playwright browser resolver and the host
# preflight that reads it. Caller: test/host-invariants.sh.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/playwright.sh
source "${dir}/lib/playwright.sh"

scratch="$(mktemp -d)"
scratch="$(cd "${scratch}" && pwd -P)"
cleanup() {
    rm -rf -- "${scratch}"
}
trap cleanup EXIT

# Playwright's Linux archives use different inner names on x86_64 and arm64.
# The image verifier must find one full browser and one headless shell on both,
# and must not accept a partial installation merely because one binary exists.
for playwright_layout in arm64 x86_64; do
    playwright_root="${scratch}/playwright-${playwright_layout}"
    if [[ "${playwright_layout}" == arm64 ]]; then
        chromium_rel="chromium-1234/chrome-linux-arm64/chrome"
        headless_rel="chromium_headless_shell-1234/chrome-headless-shell-linux-arm64/chrome-headless-shell"
    else
        chromium_rel="chromium-1234/chrome-linux64/chrome"
        headless_rel="chromium_headless_shell-1234/chrome-headless-shell-linux64/chrome-headless-shell"
    fi
    mkdir -p "${playwright_root}/${chromium_rel%/*}" "${playwright_root}/${headless_rel%/*}"
    touch "${playwright_root}/${chromium_rel}" "${playwright_root}/${headless_rel}"
    if ! glowcap_playwright_binaries "${playwright_root}"; then
        echo "test/playwright: Playwright resolver missed the ${playwright_layout} browser layout" >&2
        exit 1
    fi
    [[ "${playwright_bins[0]}" == "${playwright_root}/${chromium_rel}" ]]
    [[ "${playwright_bins[1]}" == "${playwright_root}/${headless_rel}" ]]
    rm "${playwright_root}/${headless_rel}"
    if glowcap_playwright_binaries "${playwright_root}"; then
        echo "test/playwright: Playwright resolver accepted a missing headless shell" >&2
        exit 1
    fi
done

# A pin bump that leaves the previous build number behind is ambiguous, not
# satisfied twice: the resolver refuses a store holding two full browsers.
playwright_root="${scratch}/playwright-stale"
mkdir -p "${playwright_root}/chromium-1111/chrome-linux64" \
    "${playwright_root}/chromium-2222/chrome-linux64" \
    "${playwright_root}/chromium_headless_shell-2222/chrome-headless-shell-linux64"
touch "${playwright_root}/chromium-1111/chrome-linux64/chrome" \
    "${playwright_root}/chromium-2222/chrome-linux64/chrome" \
    "${playwright_root}/chromium_headless_shell-2222/chrome-headless-shell-linux64/chrome-headless-shell"
if glowcap_playwright_binaries "${playwright_root}"; then
    echo "test/playwright: Playwright resolver accepted two full browsers" >&2
    exit 1
fi
unset playwright_layout playwright_root chromium_rel headless_rel playwright_bins

# The host preflight asks the pinned Playwright where its Chromium lives. When
# that resolver fails with deno present, the failure is the answer: it exits
# non-zero and shows the resolver's own message, and never falls back to the
# weaker presence check that would pass on the store below. Without deno there
# is no resolver, and that presence check is the whole of the host preflight.
preflight="${dir}/../tools/check/playwright-preflight.sh"
playwright_root="${scratch}/playwright-preflight"
mkdir -p "${playwright_root}/chromium-1/chrome-linux64" \
    "${playwright_root}/chromium_headless_shell-1/chrome-headless-shell-linux64" \
    "${scratch}/preflight-deno" "${scratch}/preflight-nodeno"
touch "${playwright_root}/chromium-1/chrome-linux64/chrome" \
    "${playwright_root}/chromium_headless_shell-1/chrome-headless-shell-linux64/chrome-headless-shell"
printf '#!/bin/sh\necho "resolver says: playwright is not importable" >&2\nexit 7\n' >"${scratch}/preflight-deno/deno"
chmod +x "${scratch}/preflight-deno/deno"
for tool in dirname cat; do
    ln -s "$(command -v "${tool}")" "${scratch}/preflight-nodeno/${tool}"
done
if output="$(env -u GLOWCAP_DEVCONTAINER_DIR PLAYWRIGHT_BROWSERS_PATH="${playwright_root}" \
    PATH="${scratch}/preflight-deno:${PATH}" bash "${preflight}" 2>&1)"; then
    echo "test/playwright: the host preflight passed after its resolver failed" >&2
    exit 1
fi
if [[ "${output}" != *"resolver says: playwright is not importable"* ]]; then
    echo "test/playwright: the host preflight hid its resolver's message: ${output}" >&2
    exit 1
fi
if ! env -u GLOWCAP_DEVCONTAINER_DIR PLAYWRIGHT_BROWSERS_PATH="${playwright_root}" \
    PATH="${scratch}/preflight-nodeno" "$(command -v bash)" "${preflight}"; then
    echo "test/playwright: the host preflight refused a present browser store without deno" >&2
    exit 1
fi
unset playwright_root preflight tool output
