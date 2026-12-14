# shellcheck shell=bash
# glowcap devcontainer pins, versions and canonical paths. Sourced, never run;
# every variable is consumed by the scripts that source this file.
# shellcheck disable=SC2034
# Install, verify, Dockerfile ENV, and devcontainer.json must stay aligned.
# test/env-sync.sh enforces path consistency across those surfaces.

# --- Base image ---
# The development image includes the toolchain. Production uses only the
# compatible system runtime below. Both pins name multi-architecture indexes;
# update-pins tracks them and env-sync checks their Dockerfile consumers.
# dep Debian: The base image for the development container and the Rooms runtime.
DEBIAN_BASE_TAG="trixie-slim"
DEBIAN_BASE_DIGEST="sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2"

# --- Production service images ---
# dep Distroless: The minimal base for the Rooms server image.
DISTROLESS_BASE_DIGEST="sha256:809d04afa1be033c441f76bb0051878c342fb76d0ea236bc6dc94b655fa0fbd6"

# dep rooms-bot-base: The Node runtime for the members' agent image.
ROOMS_BOT_BASE_TAG="24-trixie-slim"
ROOMS_BOT_BASE_DIGEST="sha256:4d00acb4bcc42c454c4eb801526f7ad7f772ea3bd4fd168c5cc2e384abcbb9d4"

# dep claude-agent-acp: Claude Code's ACP adapter, the default agent of the
#   members' image, which brings the Claude Code it runs.
CLAUDE_AGENT_ACP_VERSION="0.117.1"

# --- Zig ---
# dep Zig: Builds the library, the C archives, the CLI and every check.
ZIG_VERSION="0.17.1"
# dep ZLS: The Zig language server for editors, built against the pinned Zig.
ZLS_VERSION="0.17.1-dev"
ZLS_SOURCE_REVISION="8c0a6c0ca21c58fc0a09ca4c15522b5ad86f5579"
ZLS_SOURCE_SHA256="c178080fafe877d8433748419d157b0f3b59567efa2f60064ae007b97a71b53a"

# --- Bend proofs (installed on demand) ---
# dep Bend: Checks the laws in the shared proof phase.
BEND_VERSION="2.0.40"
# Bend checks this exact Lean version when it compiles the kernel.
# dep Lean: Compiles Bend's independent proof kernel.
LEAN_VERSION="4.34.0"
BEND_REQUIREMENT="${BEND_VERSION}-lean-${LEAN_VERSION}"

# --- Rust ---
# dep Rust and rustup: The Rust binding, the iroh and WebRTC transports, and Rooms.
RUST_VERSION="1.100.1"
RUSTUP_INIT_VERSION="1.29.3"

# --- JavaScript / TypeScript ---
# dep Deno: The TypeScript binding, Rooms' web client, ocapnviz and the browser tests.
DENO_VERSION="2.9.8"
# dep Node and npm: Install the coding agents the container offers.
NODE_VERSION="26.13.1"
NPM_VERSION="12.2.3"
# dep Bun: Runs the TypeScript binding's tests on a second JavaScript runtime.
BUN_VERSION="1.4.5"

# --- Playwright (the browser proofs' Chromium) ---
# This is the one place the version is written. The root deno.json resolves the
# browser proofs' `playwright` import from the same number, and
# `zig build source-check` fails if the two ever disagree. The browser build
# number (chromium-<rev>) is Playwright's to choose, so nothing here restates it.
# dep Playwright: Drives Chromium for the browser tests.
PLAYWRIGHT_VERSION="1.65.1"

# --- Python (uv) / agent tools ---
# dep uv: Installs Python and the Python projects' packages.
UV_VERSION="0.13.9"
# dep Python: The Python binding and the OCapN test suite.
PYTHON_VERSION="3.14.10"
# dep Serena: Symbol-level navigation of the Zig code for coding agents.
SERENA_AGENT_VERSION="2.1.0"
# dep ruff: Formats and lints every first-party Python file (`zig build python-check`).
RUFF_VERSION="0.17.6"
# dep mypy: Type-checks the CI programs, the build tools, the Python binding and its site snippets (`zig build python-check`, `bindings-fmt-check`, `site-python-examples-check`).
MYPY_VERSION="2.4.1"
# The AI harnesses are managed tools, not image content: these versions
# are the verified cold-install seeds the dispatcher installs on first use
# (.devcontainer/tools), and update-pins keeps them fresh. An explicit
# `tools.sh update` may move a tool past its seed; the seed stays what a cold
# machine installs. Cursor publishes the agent CLI as one dated build per
# platform; the version string is the whole path segment (date and commit),
# so it is copied verbatim into the download URL rather than composed from
# parts.
# dep Coding agents: Claude Code, opencode, Codex, Cursor Agent and Pi,
#   installed on first use.
CLAUDE_CODE_VERSION="2.1.330"
OPENCODE_VERSION="1.19.6"
CODEX_VERSION="0.171.0"
CURSOR_AGENT_VERSION="2026.11.19-f005e9d"
PI_VERSION="1.5.2"

# --- Host side (not in the image; used by up.sh when no CLI is installed) ---
# dep Dev Container CLI: Starts and rebuilds the container from the host.
DEVCONTAINER_CLI_VERSION="0.91.0"

# --- Racket / Spritely Goblins ---
# dep Racket and Spritely Goblins: The reference peer for interop tests.
RACKET_VERSION="9.3"
COMPILER_CHECKSUM="a79cef4aa671e7625e310577678ac5ed467983eb"
COMPILER_LIB_CHECKSUM="8270ecc4ff62a0770a89d4c680af2f5e36ee9a37"
GOBLINS_VERSION="0.18.0-52-gdcc2b2c5"
GOBLINS_REVISION="dcc2b2c5aa9ab66574f4c58f41ed7f3e02b7aa55"
GOBLINS_CHECKSUM="${GOBLINS_REVISION}"
GOBLINS_SOURCE="https://codeberg.org/spritely/racket-goblins.git?path=goblins#${GOBLINS_REVISION}"
UNIX_SOCKET_LIB_CHECKSUM="7c41d334bbef65f4ba122e902fd817ef358f5052"
RFC6455_CHECKSUM="e3a87e914e25841a6e1bb996aa001aeb178284bf"
CRYPTO_LIB_CHECKSUM="713eaaf45a5e6c55bd3e97a32b2a90f61ef13c4f"
CRYPTO_LIB_FFI_SOURCE_SHA256="ad743ac28d1a4598d011caf983ec51a85e661baff0c6d4c365ca6644338044a6"
CRYPTO_LIB_FFI_PATCHED_SHA256="cd80e435a91fa187a4f1772226604be318b6d791219bd7dc71c5d7a82a2df734"

# --- Paths (image build vs container open) ---
RUSTUP_HOME="/usr/local/rustup"
CARGO_HOME_IMAGE="/usr/local/cargo"
# Shared with the host at ~/.cache/glowcap (same layout in the container).
GLOWCAP_CACHE_DIR="/home/vscode/.cache/glowcap"
CARGO_HOME_RUNTIME="${GLOWCAP_CACHE_DIR}/cargo"
DENO_INSTALL="/usr/local"
# Shared tool downloads: Zig global, Deno, npm, pip, bun, uv, zls.
CACHE_ROOT="${GLOWCAP_CACHE_DIR}/tool"
DENO_DIR="${CACHE_ROOT}/deno"
NPM_CACHE_DIR="${CACHE_ROOT}/npm"
PIP_CACHE_DIR="${CACHE_ROOT}/pip"
UV_CACHE_DIR="${CACHE_ROOT}/uv"
ZIG_CACHE_DIR="${CACHE_ROOT}/zig/${ZIG_VERSION}"
BUN_CACHE_DIR="${CACHE_ROOT}/bun"
BUN_INSTALL_CACHE_DIR="${BUN_CACHE_DIR}/install"
# Per-worktree Zig local cache and extracted packages live on a Docker volume.
# The daemon-owned filesystem supplies Zig's atomic-file semantics consistently
# under native Linux Docker and Docker Desktop; host-bind implementations vary.
ZIG_WORK_CACHE_DIR="/home/vscode/.cache/glowcap-dev-zig-work"
PLTUSERHOME="/opt/glowcap-racket-userhome"
# Claude Code splits its state in two by default: `~/.claude` for skills,
# plugins, and credentials, and `~/.claude.json` beside it for the account,
# onboarding state, and per-project history. Only the directory can be
# bind-mounted, so a loose file would live in the container's writable layer and
# die with the container, and every new container would open on the login screen.
# Pointing CLAUDE_CONFIG_DIR at the directory puts `.claude.json` inside it, so
# one bind carries the whole tool the way `~/.codex` already does.
CLAUDE_CONFIG_DIR="/home/vscode/.claude"
# Settings and session history live under CURSOR_CONFIG_DIR / CURSOR_DATA_DIR
# (then XDG_CONFIG_HOME/cursor, then ~/.cursor). Access and refresh tokens on
# Linux live separately at ~/.config/cursor/auth.json; that directory is its
# own host bind. There is no environment variable that redirects the token
# file, so CURSOR_CONFIG_DIR cannot cover it. Both directory variables still
# point at the settings bind so ambient XDG settings cannot send harness
# state into the writable layer.
CURSOR_STATE_DIR="/home/vscode/.cursor"
CURSOR_AUTH_DIR="/home/vscode/.config/cursor"
UV_TOOL_DIR="/usr/local/uv/tools"
UV_TOOL_BIN_DIR="/usr/local/bin"
UV_PYTHON_INSTALL_DIR="/usr/local/uv/python"
