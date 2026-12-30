#!/usr/bin/env bash
# A pin bump that cannot download stops instead of pinning an empty file's hash.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/update-pins-deps.sh
source "${dir}/lib/update-pins-deps.sh"

curl() {
    return 22
}
if hash="$(glowcap_pins_url_sha256 https://example.invalid/tool)"; then
    echo "pin-download: a failed download gave the hash '${hash}'" >&2
    exit 1
fi
printf '%s\n' 'pin-download: a failed download pins nothing'
