//! One Rooms argv catalog for product parsing, help, and completion.
const types = @import("../../cmd/types.zig");
const run = @import("session.zig").run;
const Flag = types.Flag;
fn value(comptime name: []const u8, comptime help: []const u8) Flag {
    return .{ .long = name, .help = help, .kind = .string_flag };
}
fn many(comptime name: []const u8, comptime help: []const u8) Flag {
    var flag = value(name, help);
    flag.repeatable = true;
    return flag;
}
const dir = value("dir", "Private workspace directory (required)");
const nick = value("nick", "Directory nickname");
const room = value("room", "Room name");
const rooms = many("room", "Room to join (repeat for multiple rooms)");
const locator = value("locator", "Directory locator or HTTP(S) bootstrap URL");
const id = value("id", "Pending event identifier");
const conversation = value("conversation", "Exact conversation identifier from status");
/// The pair that names an uncertain write, shared with the bot's `command`.
pub const operation = value("operation", "Stable operation identifier for inspecting an uncertain result");
pub const base = value("base", "Original workspace revision, required with --operation for exact replay");
const exact_nick: Flag = .{ .long = "exact-nick", .help = "Require the exact --nick on every registration" };
const existing_room: Flag = .{ .long = "existing-room", .help = "Join only existing rooms" };
const selection = [_]Flag{ dir, nick, locator, rooms, existing_room, exact_nick };
const join = selection ++ [_]Flag{value("home-locator", "Use this directory locator or bootstrap URL only when the workspace has no home directory")};
const access_id = value("id", "The access's id, as session access list shows it");
/// How a session dials the peers it reaches.
const dialing = [_]Flag{
    value("relay-url", "Rendezvous relay this peer dials browser members through (a relay listener registers at its own relay option)"),
    value("relay-alias-url", "Advertised route to dial through the configured relay (same registry)"),
    value("dial-transports", "Outgoing dial transports, comma separated: noise-tcp, iroh, onion, webrtc, and the cleartext tcp and clear-tcp"),
    value("ice-servers", "STUN servers for webrtc dials (comma separated), or a JSON list of ICE server records"),
};
const start = selection ++ @import("commands.zig").transport ++ dialing;
/// Every option a served session reads besides where it keeps its state.
/// `rooms serve` offers the same set under `--session-` for the session it
/// serves beside its directory.
pub const serve_options = @import("commands.zig").transport ++ @import("commands.zig").admission ++ [_]Flag{
    value("checkpoint", "Import managed workspace intent into an empty session"),
    value("readiness-file", "Write the workspace use capability here"),
    @import("commands.zig").memory,
} ++ dialing;
const team_start = [_]Flag{ dir, nick, locator, rooms, existing_room } ++ @import("commands.zig").transport ++ dialing ++ [_]Flag{
    value("lead", "Lead nickname"),
    many("member", "Member nickname (repeat for each member)"),
    value("max", "Maximum roster size including lead (default 4)"),
};
/// The terminal manages the access controls its session keeps. An attached
/// page can manage an access once it holds that access's control.
/// Issuance prints the new use link once.
const access_commands = [_]types.Command{
    .{ .name = "issue", .short_help = "Create an access and print the link that lets someone use it, and its id", .flags = &.{
        dir,
        value("label", "Your own name for this access, shown in the list"),
        value("rights", "What the access may do: observer (watch only), collaborator (also post, join, and act), or administrator (also manage the workspace)"),
        many("allow", "Also allow one thing the rights leave out: readFile (open files members attach), history (read message history), or readArchive (read the saved archive). Repeat for more"),
        value("id", "The id to keep the access under (default: a new one). Retry an unfinished issue with its original id, label, rights, and allowed permissions. If the receipt has expired, forget the id before issuing again"),
    }, .run = run("access-issue") },
    .{ .name = "list", .short_help = "Show each access with its id, rights, and whether it is active, paused, or revoked, and each id whose issue did not finish", .flags = &.{dir}, .run = run("access-list") },
    .{ .name = "pause", .short_help = "Stop an access from working until you resume it", .flags = &.{ dir, access_id }, .run = run("access-pause") },
    .{ .name = "resume", .short_help = "Let a paused access work again", .flags = &.{ dir, access_id }, .run = run("access-resume") },
    .{ .name = "revoke", .short_help = "End an access for good", .flags = &.{ dir, access_id, value("if-entry", "Revoke only the locally issued SLOT:GENERATION shown by session access list") }, .run = run("access-revoke") },
    .{ .name = "forget", .short_help = "Drop a revoked access from the list", .flags = &.{ dir, access_id }, .run = run("access-forget") },
    .{ .name = "share-management", .short_help = "Print the link that lets a browser or another person pause, resume, or revoke one access", .flags = &.{ dir, access_id }, .run = run("access-share-management") },
};
pub const commands = [_]types.Command{
    .{ .name = "serve", .short_help = "Serve a foreground session for a host supervisor or attached browser", .flags = &([_]Flag{dir} ++ serve_options), .run = @import("mod.zig").run("rooms-session", .session_serve) },
    .{ .name = "ready", .short_help = "Read the foreground session's readiness capability", .flags = &.{
        value("file", "Readiness file (required)"),
        .{ .long = "quiet", .help = "Report readiness through the exit status alone" },
    }, .run = @import("mod.zig").run("rooms-session", .session_ready) },
    .{ .name = "start", .short_help = "Start or restore a durable Rooms workspace", .flags = &start, .run = run("start") },
    .{ .name = "invitations", .short_help = "Read or change how this session handles room invitations from one directory", .flags = &.{ dir, value("directory", "Exact workspace directory id"), value("mode", "Choose auto to join invitations from this directory or review to leave them for its operator") }, .run = run("invitations") },
    .{ .name = "join", .short_help = "Register a directory nickname or join rooms, keeping existing conversations", .flags = &join, .run = run("join") },
    .{ .name = "recover", .short_help = "Resume an acquisition from its saved original request", .flags = &.{ dir, value("acquisition", "Exact acquisition identifier from the interrupted command") }, .run = run("recover") },
    .{ .name = "status", .short_help = "Show workspace, memberships, effects, and inbox health", .flags = &.{dir}, .run = run("status") },
    .{ .name = "memory", .short_help = "Show the session Host's memory use and limits", .flags = &.{ dir, value("limit", "Set a positive byte count or restore the startup limit with startup") }, .run = run("memory") },
    .{ .name = "tick", .short_help = "Read pending events without acknowledging them", .flags = &.{ dir, value("wait", "Wait 0..30 seconds (default 30)"), value("after-id", "Read the next page after this event identifier") }, .run = run("tick") },
    .{ .name = "listen", .short_help = "Stream unread events as JSONL without acknowledging them", .flags = &.{dir}, .run = run("listen") },
    .{ .name = "reply", .short_help = "Send to one event, room, DM, or conversation", .flags = &.{ dir, id, room, conversation, value("dm", "Directory nickname for a private message"), value("text", "Message text"), locator, operation, base }, .run = run("reply") },
    .{ .name = "dismiss", .short_help = "Acknowledge reviewed events without sending", .flags = &.{ dir, many("id", "Reviewed event identifier (repeat for a batch)") }, .run = run("dismiss") },
    .{ .name = "leave", .short_help = "Leave one room or direct conversation", .flags = &.{ dir, room, conversation }, .run = run("leave") },
    .{ .name = "resume", .short_help = "Resume observation after accepting its reported gap", .flags = &.{ dir, .{ .long = "accept-gap", .help = "Acknowledge that events during the gap were not retained" } }, .run = run("resume") },
    .{ .name = "command", .short_help = "Invoke a shared Rooms application command", .flags = &.{ dir, operation, base }, .positionals = &.{.{ .name = "arguments", .help = "Command name followed by its arguments", .variadic = true }}, .run = run("command") },
    .{ .name = "stop", .short_help = "Stop the session and retain its workspace and unread events", .flags = &.{dir}, .run = run("stop") },
    .{ .name = "access", .short_help = "Give someone access to the running session and manage what you gave", .children = &access_commands },
};
pub const team_commands = [_]types.Command{
    .{ .name = "start", .short_help = "Start a roster lead-first through the same session commands", .flags = &team_start, .run = run("team-start") },
    .{ .name = "status", .short_help = "Inspect the roster's session health without exposing messages", .flags = &.{dir}, .run = run("team-status") },
    .{ .name = "stop", .short_help = "Stop the roster and keep every member workspace", .flags = &.{dir}, .run = run("team-stop") },
};
