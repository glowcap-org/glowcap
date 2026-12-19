//! Test-facing re-exports so hermetic CLI tests import one module root.
pub const registry = @import("registry.zig");
pub const exit_codes = @import("exit_codes.zig");
pub const argv = @import("argv.zig");
pub const ctx = @import("ctx.zig");
pub const ocapn = @import("ocapn/mod.zig");
pub const signals = @import("operability/signals.zig");
pub const clock = @import("operability/clock.zig");
pub const state_lock = @import("operability/state_lock.zig");
pub const xdg = @import("operability/xdg.zig");
pub const installation = @import("operability/installation.zig");
pub const product_install = @import("installation/mod.zig");
pub const identity = @import("operability/identity.zig");
pub const log = @import("operability/log.zig");
pub const mcp = @import("mcp/mod.zig");
pub const mcp_schema = @import("mcp/schema.zig");
pub const mcp_stdin_lines = @import("mcp/stdin_lines.zig");
pub const rooms_session = @import("app/rooms/session.zig");
pub const rooms_bot = @import("app/rooms/bot_commands.zig");
pub const rooms_commands = @import("app/rooms/commands.zig");
pub const rooms = @import("app/rooms/mod.zig");
pub const cmd = @import("cmd/mod.zig");
pub const cmd_types = @import("cmd/types.zig");
pub const cmd_help = @import("cmd/help.zig");
pub const cmd_completion = @import("cmd/completion.zig");
pub const tree = @import("cmd/tree.zig");
pub const griddle_sim = @import("griddle/sim.zig");
pub const ocapn_listen_background = @import("ocapn/listen_background.zig");
pub const repl = @import("repl/mod.zig");
pub const repl_complete = @import("repl/complete.zig");
pub const repl_meta = @import("repl/meta.zig");
pub const repl_copy = @import("repl/copy.zig");
pub const repl_teach = @import("repl/teach.zig");
pub const repl_layout = @import("repl/layout.zig");
pub const repl_blocks = @import("repl/blocks.zig");
pub const repl_links = @import("repl/links.zig");
pub const repl_ecs = @import("repl/ecs/mod.zig");
pub const repl_exec = @import("repl/exec.zig");
const repl_history = @import("repl/history.zig");
const mcp_tests = @import("mcp/mod.zig");
const ocapn_partner_failure = @import("ocapn/partner_failure.zig");
const installation_manifest = @import("installation/manifest.zig");
pub const repl_await_queue = @import("repl/await_queue.zig");
pub const repl_select = @import("repl/select.zig");
pub const repl_flash = @import("repl/flash.zig");
const iroh_sidecar_stub = @import("iroh_sidecar_stub");

comptime {
    // Zig runs a file's tests only when a reached file discards it in a `test` or `comptime` block, so each test file is discarded here.
    _ = @import("app/rooms/deployment/admin.zig");
    _ = @import("app/rooms/deployment/admin_delete.zig");
    _ = @import("app/rooms/deployment/admin_tree.zig");
    _ = @import("app/rooms/deployment/admin_policy.zig");
    _ = griddle_sim;
    _ = repl_blocks;
    _ = repl_history;
    _ = @import("repl/input.zig");
    _ = repl_links;
    _ = repl_select;
    _ = repl_ecs;
    _ = installation_manifest;
    _ = mcp_tests;
    _ = ocapn_partner_failure;
    _ = ocapn_listen_background;
    _ = @import("ocapn/listen_target.zig");
    // CLI tests cover registry and orchestration without opening iroh. Link the
    // trap-on-use sidecar test double so this hermetic root needs no Cargo
    // cache; any accidental live iroh call fails at its exact boundary.
    _ = iroh_sidecar_stub;
}
