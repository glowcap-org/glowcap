# shellcheck shell=bash
# Pi driver: the exact npm package (glowcap_tools_npm_install).
#
# Update ownership: an updater that runs `npm install -g` against the
# image's root-owned prefix fails loudly instead of mutating the managed
# install, so every verb passes through to pi.

glowcap_tools_pi_download() {
    glowcap_tools_npm_install "$2" "@earendil-works/pi-coding-agent@$1"
}

glowcap_tools_pi_verify() {
    glowcap_tools_expect_version pi "$2" "$1/bin/pi"
}

glowcap_tools_pi_exec_path() {
    printf '%s\n' "$1/bin/pi"
}

glowcap_tools_pi_intercept() {
    printf 'pass\n'
}
