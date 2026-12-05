//! Root `glowcap` command tree: argv parse, help, and completion.
//! CapTP leaves project from `cli/registry.zig` (sole verb table).
const std = @import("std");
const types = @import("types.zig");
const cmd = @import("mod.zig");
const completion_mod = @import("completion.zig");
const ctx_mod = @import("../ctx.zig");
const Ctx = ctx_mod.Ctx;
const exit_codes = @import("../exit_codes.zig");
const argv = @import("../argv.zig");
const log = @import("../operability/log.zig");
const registry = @import("../registry.zig");
const repl = @import("../repl/mod.zig");
const mcp = @import("../mcp/mod.zig");
const rooms = @import("../app/rooms/mod.zig");
const griddle = @import("../griddle/mod.zig");

const Command = types.Command;
const Flag = types.Flag;
const Positional = types.Positional;
const Parsed = types.Parsed;

const build_options = @import("build_options");

const json_flag: Flag = .{ .long = "json", .help = "Emit JSON on stdout", .persistent = true };
const plain_flag: Flag = .{ .long = "plain", .help = "Emit human text on stdout (default)", .persistent = true };
const root_flags = [_]Flag{
    json_flag,
    plain_flag,
    .{ .long = "identity", .help = "Path to CapTP identity seed", .kind = .string_flag, .persistent = true },
};
/// `version` can say itself in JSON but has no identity, so it starts its
/// own scope with the output flags alone.
const version_flags = [_]Flag{ json_flag, plain_flag };

/// CapTP leaves: projection of `registry.commands` (sole verb table).
const ocapn_children = blk: {
    var out: [registry.commands.len]Command = undefined;
    for (registry.commands, 0..) |c, i| {
        out[i] = .{
            .name = c.name,
            .short_help = c.help,
            .flags = c.flags,
            .positionals = c.positionals,
            .run = c.run,
        };
    }
    break :blk out;
};

const mcp_flags = [_]Flag{
    .{ .long = "tools", .help = "MCP catalog: default|full|readonly", .kind = .string_flag },
    .{ .long = "idle-ms", .help = std.fmt.comptimePrint("Close this many milliseconds after the last message (default {d}, 0 disables, or GLOWCAP_MCP_IDLE_MS)", .{mcp.default_idle_ms}), .kind = .string_flag },
    .{ .long = "max-session-ms", .help = std.fmt.comptimePrint("Close after this many milliseconds in total (default {d}, 0 disables, or GLOWCAP_MCP_MAX_SESSION_MS)", .{mcp.default_max_session_ms}), .kind = .string_flag },
};

const app_children = [_]Command{
    .{
        .name = "rooms",
        .short_help = "Browser app, directory, durable sessions, and IRC",
        .inherit_flags = false,
        .children = &rooms.commands,
    },
};

fn runInit(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    _ = parsed;
    const secret = ctx.mintSecret() catch |err| return ctx_mod.identityExit(err);
    const designator = secret.publicKey().toDesignator();
    if (ctx.json == .json) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ctx.gpa);
        try out.appendSlice(ctx.gpa, "{\"ok\":true,\"path\":");
        try argv.writeJsonString(&out, ctx.gpa, ctx.identity_path);
        try out.appendSlice(ctx.gpa, ",\"identity\":");
        try argv.writeJsonString(&out, ctx.gpa, designator[0..]);
        try out.appendSlice(ctx.gpa, "}\n");
        try argv.writeStdout(ctx.io, out.items);
    } else {
        log.info(ctx.io, "wrote identity {s}", .{ctx.identity_path});
        try argv.writeStdout(ctx.io, designator[0..]);
        try argv.writeStdout(ctx.io, "\n");
    }
    return exit_codes.ok;
}

fn runIdentity(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    _ = parsed;
    const secret = ctx.loadSecret() catch |err| return ctx_mod.identityExit(err);
    const designator = secret.publicKey().toDesignator();
    if (ctx.json == .json) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(ctx.gpa);
        try out.appendSlice(ctx.gpa, "{\"ok\":true,\"identity\":");
        try argv.writeJsonString(&out, ctx.gpa, designator[0..]);
        try out.appendSlice(ctx.gpa, ",\"path\":");
        try argv.writeJsonString(&out, ctx.gpa, ctx.identity_path);
        try out.appendSlice(ctx.gpa, "}\n");
        try argv.writeStdout(ctx.io, out.items);
    } else {
        try argv.writeStdout(ctx.io, designator[0..]);
        try argv.writeStdout(ctx.io, "\n");
    }
    return exit_codes.ok;
}

fn runVersion(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    _ = parsed;
    var buf: [256]u8 = undefined;
    const version = .{
        build_options.version_major,
        build_options.version_minor,
        build_options.version_patch,
        build_options.captp_profile,
    };
    const msg = switch (ctx.json) {
        .human => try std.mem.print(&buf, "glowcap {d}.{d}.{d}\ncaptp-profile {s}\n", version),
        .json => try std.mem.print(&buf, "{{\"ok\":true,\"version\":\"{d}.{d}.{d}\",\"captp_profile\":\"{s}\"}}\n", version),
    };
    try argv.writeStdout(ctx.io, msg);
    return exit_codes.ok;
}

fn runHelp(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    return cmd.helpTopic(&root, ctx, parsed.positionals);
}

fn runCompletion(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    if (parsed.positionals.len != 1) {
        log.err(ctx.io, "completion needs bash|zsh|fish", .{});
        return error.Usage;
    }
    const shell = completion_mod.parseShell(parsed.positionals[0]) orelse {
        log.err(ctx.io, "unknown shell \"{s}\" (want bash|zsh|fish)", .{parsed.positionals[0]});
        return error.Usage;
    };
    try completion_mod.emit(ctx.io, &root, shell);
    return exit_codes.ok;
}

fn runRepl(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    return repl.runParsed(ctx, parsed);
}

fn runMcp(ctx: *Ctx, parsed: *Parsed) anyerror!u8 {
    return mcp.runParsed(ctx, parsed);
}

const root_children = [_]Command{
    @import("../installation/mod.zig").command,
    .{
        .name = "init",
        .short_help = "Mint a CapTP identity seed",
        .run = runInit,
    },
    .{
        .name = "identity",
        .short_help = "Print the CapTP identity designator",
        .run = runIdentity,
    },
    .{
        .name = "ocapn",
        .short_help = "CapTP verbs (listen, dial, call, …)",
        .children = &ocapn_children,
    },
    .{
        .name = "repl",
        .short_help = "Interactive CapTP lab (optional locator)",
        .positionals = &[_]Positional{.{ .name = "locator", .help = "ocapn:// URI to dial first (optional)", .required = false }},
        .run = runRepl,
    },
    .{
        .name = "mcp",
        .short_help = "MCP stdio server over CapTP verbs",
        .flags = &mcp_flags,
        .run = runMcp,
    },
    .{
        .name = "apps",
        .short_help = "Applications built on glowcap",
        .children = &app_children,
    },
    griddle.command,
    .{
        .name = "completion",
        .short_help = "Print shell completion script",
        .inherit_flags = false,
        .positionals = &[_]Positional{.{ .name = "shell", .help = "bash | zsh | fish" }},
        .run = runCompletion,
    },
    .{
        .name = "version",
        .short_help = "Print glowcap version",
        .aliases = &[_][]const u8{ "--version", "-V" },
        .inherit_flags = false,
        .flags = &version_flags,
        .run = runVersion,
    },
    .{
        .name = "help",
        .short_help = "Help for a command (or root)",
        .inherit_flags = false,
        .positionals = &[_]Positional{.{ .name = "topic", .help = "command path", .required = false, .variadic = true }},
        .run = runHelp,
    },
};

pub const root: Command = .{
    .name = "glowcap",
    .short_help = "CapTP for humans and agents",
    .flags = &root_flags,
    .children = &root_children,
};
