#!/usr/bin/env bash
# zig build rust-miri runs from the repository root. Compile and verify the
# test names first so a renamed test cannot silently drop out of either run.
set -euo pipefail

case "${1:-}:$#" in
    prepare:1 | stacked:1) unset MIRIFLAGS ;;
    tree:1) export MIRIFLAGS=-Zmiri-tree-borrows ;;
    *) echo 'usage: rust-miri.sh prepare|stacked|tree' >&2; exit 64 ;;
esac

# Read only the pin. Keep the caller's rustup home and stable default.
toolchain="$(
    # shellcheck disable=SC1091
    source .devcontainer/pins.sh
    echo "${MIRI_TOOLCHAIN}"
)"
if [[ -n "${CARGO_BUILD_BUILD_DIR:-}" ]]; then
    export CARGO_BUILD_BUILD_DIR="${CARGO_BUILD_BUILD_DIR}/miri/${toolchain}"
fi
tests=(
    tests::arguments_round_trip_through_the_c_layout
    send_arena::tests::descriptor_preflight_respects_depth_and_refusal_order
    send_arena::tests::one_descriptor_buffer_survives_moving_the_reply_owner
    loam::tests::release::registration_views_survive_transfer
    loam::content_graph::replacement_fields_follow_their_pages
)
command=(cargo "+${toolchain}" miri test --locked --manifest-path bindings/rust/Cargo.toml
    -p glowcap --lib --no-default-features --features loam -- --exact --include-ignored "${tests[@]}")
if [[ "$1" == prepare ]]; then
    listing="$("${command[@]}" --list)"
    for test in "${tests[@]}"; do
        if ! grep -Fxq "${test}: test" <<<"${listing}"; then
            echo "rust-miri: missing test ${test}" >&2
            exit 1
        fi
    done
else
    exec "${command[@]}"
fi
