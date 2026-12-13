//! A host-selected planner can propose one change or answer in prose.
//! It never supplies the name of an executable, a confirmation or a grant.
const std = @import("std");
const policy = @import("admin_policy.zig");
const operations = @import("admin_operations.zig");
const Inbox = @import("admin.zig").Inbox;

const prompt =
    \\You are bot-admin. You manage Rooms bots for the owner in this chat.
    \\Input contains the owner's message, managed bots, the last target and any previous unapproved creation proposal.
    \\Respond with one line. For questions use SAY followed by a brief answer.
    \\For changes use PLAN followed by one of these commands:
    \\create NAME as ROLE, role NAME as ROLE, give NAME NOTE, start NAME, stop NAME, restart NAME, remove NAME, restore NAME.
    \\For a demo choose a narrow specialist with a clear name and concrete assignment.
    \\Use lowercase names with hyphens. Reuse the proposed name when revising a plan.
    \\The host asks for approval, performs the action and reports the result. Never claim it already ran.
    \\Example: PLAN create indexer as Check SQL queries for missing indexes and explain the expected query plan.
;

pub const Result = union(enum) { say: []const u8, proposal: policy.Command };

fn parse(output: []const u8) !Result {
    const line = std.mem.trim(u8, output, " \t\r\n");
    if (line.len > 1100 or !std.unicode.utf8ValidateSlice(line)) return error.InvalidPlan;
    for (line) |c| if (std.ascii.isControl(c)) return error.InvalidPlan;
    if (std.mem.startsWith(u8, line, "SAY ") and line.len > 4) return .{ .say = line[4..] };
    if (!std.mem.startsWith(u8, line, "PLAN ")) return error.InvalidPlan;
    const cmd = policy.parse(line[5..]) orelse return error.InvalidPlan;
    switch (cmd.action) {
        .create => if (cmd.role.len == 0) return error.InvalidPlan,
        .start, .stop, .restart, .remove, .restore, .role, .give => {},
        else => return error.InvalidPlan,
    }
    return .{ .proposal = cmd };
}

pub fn ask(inbox: Inbox, message: []const u8, previous: ?policy.Command, target: ?[]const u8) !?Result {
    const exe = inbox.docker.environ.get("GLOWCAP_ROOMS_ADMIN_PLANNER") orelse return null;
    if (exe.len == 0) return null;
    const pi = std.mem.eql(u8, exe, "pi");
    if (!pi and !std.Io.Dir.path.isAbsolute(exe)) return error.InvalidPlanner;
    if (message.len > 2048) return error.PlannerRequestTooLarge;
    const inventory = try operations.list(inbox.state, inbox.docker);
    const input = try std.json.Stringify.valueAlloc(inbox.state.gpa, .{
        .message = message,
        .bots = if (inventory.len <= 1024) inventory else "Send list for the full inventory.",
        .previous = previous,
        .last_target = target,
    }, .{});
    const argv: []const []const u8 = if (pi)
        &.{ exe, "--print", "--no-session", "--no-tools", "--no-context-files", "--no-extensions", "--no-mcp", "--no-skills", "--no-prompt-templates" }
    else
        &.{exe};
    const request = if (pi) try inbox.state.gpa.print(prompt ++ "\n{s}", .{input}) else input;
    const output = try inbox.docker.plan(argv, request);
    return try parse(if (pi) withoutAttribution(output) else output);
}

// Some Pi providers append an italic attribution after a blank line.
// Never join multiple instructions or scan arbitrary prose for actions.
fn withoutAttribution(raw: []const u8) []const u8 {
    const text = std.mem.trimEnd(u8, raw, " \r\n");
    const split = std.mem.find(u8, text, "\n\n") orelse return text;
    const suffix = text[split + 2 ..];
    if (suffix.len < 3 or suffix[0] != '_' or suffix[suffix.len - 1] != '_' or std.mem.findScalar(u8, suffix, '\n') != null) return text;
    return text[0..split];
}
