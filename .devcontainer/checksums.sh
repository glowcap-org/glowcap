# shellcheck shell=bash
# Per-arch SHA-256 for pinned toolchain downloads. Versions live in pins.sh.
# Call only after pins.sh is sourced (racket_tarball_and_sha256 uses RACKET_VERSION).
#
# Single-value functions select through lib/fetch.sh's glowcap_pick_by_arch: x86_64 first,
# then aarch64. Zig and uv key on OS-arch instead, and Racket returns a
# tarball-and-hash pair, so each keeps its own case.

# Keyed on OS-arch, not arch alone: CI installs the same
# pinned Zig on macOS runners through image/zig.sh, so the macOS tarballs
# are pinned here beside the Linux ones.
zig_sha256() {
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64) echo "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a" ;;
        Linux-aarch64) echo "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795" ;;
        Darwin-arm64) echo "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d" ;;
        Darwin-x86_64) echo "9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7" ;;
        *)
            echo "zig_sha256: unsupported platform: $(uname -s)-$(uname -m)" >&2
            return 1
            ;;
    esac
}

bend_sha256() {
    glowcap_pick_by_arch bend_sha256 \
        "dd76436bd4f9fca944ca3a9afe5c4bfeb1d0049ec82186f174da470ffb73e25b" \
        "1e4b6a30b60b5f0186d69230a3d1ffacf7fb01d00e40573880a0c44e6074ee00"
}

lean_sha256() {
    glowcap_pick_by_arch lean_sha256 \
        "caaa98356098c85dc0fcbbd28e1ec66f39eb6551829972b752ff20e1286b646b" \
        "40b04fdb7fb849d3c80e10c3bbeebc7b7354b6d3f07450b9168c2149b40d2a82"
}

deno_sha256() {
    glowcap_pick_by_arch deno_sha256 \
        "96d071a7efe3104f3aab665ea4cfd7be8268a9b0e1ecdb4648b0108da91dd909" \
        "038787cef2029b4c8260abfea17bbfd7b7af2d62e023d4d629d0006848c36df1"
}

node_sha256() {
    glowcap_pick_by_arch node_sha256 \
        "382e7f8a496c242fcfa2063d23d7904cb5b0629a6cb059e26548f047511e41ae" \
        "47740c479c839dec174bfffccda8207540211c4d33031759fa168472f2fa6420"
}

bun_sha256() {
    glowcap_pick_by_arch bun_sha256 \
        "94559b3b528995a49452f9f2404cec74f2efd7d06e0a000a8cd214b02c3666eb" \
        "18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84"
}

# Published beside each rustup-init binary as its .sha256 file, e.g.
# https://static.rust-lang.org/rustup/archive/<ver>/x86_64-unknown-linux-gnu/rustup-init.sha256
rustup_init_sha256() {
    glowcap_pick_by_arch rustup_init_sha256 \
        "dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13" \
        "62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125"
}

opencode_sha256() {
    glowcap_pick_by_arch opencode_sha256 \
        "df2551f1e95cb7f2a2582643303693faf09d0cda16689d5f9f7b1ff380bdd170" \
        "14416c34a8b777a9f4f1631eb17b6c4d075c0c7b9a715d45eb7782217437af19"
}

cursor_agent_sha256() {
    glowcap_pick_by_arch cursor_agent_sha256 \
        "af67770ce88e20bd9271acf9f72f2b734aa8a1b4d2d3b557691358ced1c46343" \
        "9a0046ecf1269b3f58e2254ac2329f2694e40c6ecc1829434597f0bf8bf37c3c"
}

uv_sha256() {
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64) echo "5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9" ;;
        Linux-aarch64) echo "8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef" ;;
        Darwin-arm64) echo "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1" ;;
        Darwin-x86_64) echo "07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45" ;;
        *)
            echo "uv_sha256: unsupported platform: $(uname -s)-$(uname -m)" >&2
            return 1
            ;;
    esac
}

racket_tarball_and_sha256() {
    case "$(uname -m)" in
        x86_64)
            echo "racket-minimal-${RACKET_VERSION}-x86_64-linux-buster-cs.tgz"
            echo "8f469b7e93645fc876594470d884775aafff7688f530fd38be873fb44c71ca6a"
            ;;
        aarch64)
            echo "racket-minimal-${RACKET_VERSION}-aarch64-linux-buster-cs.tgz"
            echo "221a1f77ba11ab090ec5ff77c5a95abfe1f72d3b8b879d694fc5d807567015be"
            ;;
        *)
            echo "racket_tarball_and_sha256: unsupported architecture: $(uname -m)" >&2
            return 1
            ;;
    esac
}
