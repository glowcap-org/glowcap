#!/usr/bin/env bash
# A compiler pin move must also move both consumers of its shared cache path,
# and a tool whose download fails must pin nothing.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../pins.sh
source "${dir}/pins.sh"
# shellcheck source=../lib/update-pins-companions.sh
source "${dir}/lib/update-pins-companions.sh"
# shellcheck source=../lib/update-pins-deps.sh
source "${dir}/lib/update-pins-deps.sh"

scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT
# Keep staging's temporary files inside the fixture it will remove.
export TMPDIR="${scratch}"
glowcap_pins_staged_companions=()
glowcap_pins_stage_companions zig "${ZIG_VERSION}" 99.0.0
for relative in .devcontainer/Dockerfile .devcontainer/devcontainer.json; do
    glowcap_pins_companion_stage_for "${relative}"
    grep -Fq 'tool/zig/99.0.0' "${glowcap_pins_companion_staged}"
    if grep -Fq "tool/zig/${ZIG_VERSION}" "${glowcap_pins_companion_staged}"; then
        echo "${relative}: compiler pin update retained the old cache" >&2
        exit 1
    fi
done
printf '%s\n' 'zig-cache-version: pin update moves both cache paths'

curl() {
    return 22
}
if hash="$(glowcap_pins_url_sha256 https://example.invalid/tool)"; then
    echo "zig-cache-version: a failed download gave the hash '${hash}'" >&2
    exit 1
fi
printf '%s\n' 'zig-cache-version: a failed download pins nothing'
