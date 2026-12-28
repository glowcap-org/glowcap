//! The Rooms bot's argv catalog: one command group for product parsing, help,
//! and completion. Zig owns the grammar and the private `rooms-bot` executable
//! owns the behavior, so every verb is handed over as a parsed request.
const types = @import("../../cmd/types.zig");
const front = @import("session.zig").front;
const Flag = types.Flag;
fn value(comptime name: []const u8, comptime help: []const u8) Flag {
    return .{ .long = name, .help = help, .kind = .string_flag };
}
fn run(comptime verb: []const u8) *const fn (*@import("../../ctx.zig").Ctx, *types.Parsed) anyerror!u8 {
    return front("rooms-bot", "--dir is required. Name the same bot directory on every bot command", verb);
}
/// A command the agent runs during a turn. The bot names its directory and
/// conversation for the turn, so the command takes no --dir.
fn during_turn(comptime verb: []const u8) *const fn (*@import("../../ctx.zig").Ctx, *types.Parsed) anyerror!u8 {
    return front("rooms-bot", null, verb);
}
fn mcp(ctx: *@import("../../ctx.zig").Ctx, _: *types.Parsed) anyerror!u8 {
    return @import("../../operability/installation.zig").replace(ctx, "rooms-bot", &.{"mcp"});
}
/// A setting `serve` also reads from `GLOWCAP_ROOMS_BOT_<NAME>`.
fn setting(comptime name: []const u8, comptime variable: []const u8, comptime help: []const u8) Flag {
    return value(name, help ++ " (or GLOWCAP_ROOMS_BOT_" ++ variable ++ ")");
}
const dir = value("dir", "The bot's own directory, where it keeps its settings and state (required)");
const text = value("text", "The text to post, or - to read it from standard input");
const conversation = value("conversation", "Another conversation to post in, by its identifier from workspace (the turn's own when left out)");
const operation = @import("session_commands.zig").operation;
const base = @import("session_commands.zig").base;
const dm = value("dm", "The nickname of a member of the turn's directory, to post to directly: the session reuses the open direct conversation with them, or reopens or opens one");
const dm_operation = value("operation", "With --dm and --base, the operation of an earlier open from this conversation whose outcome was uncertain, to look at it again without opening twice");
const dm_base = value("base", "With --dm and --operation, the revision of an earlier open whose outcome was uncertain");
const turn = value("turn", "Current turn token for a shared agent session");
const schedule_control = [_]Flag{
    turn,
    value("dir", "Outside a turn, the bot directory holding the session link and schedule"),
    value("conversation", "Outside a turn, the exact room or DM identifier to manage"),
};
const schedule = [_]Flag{
    value("id", "A name for this schedule in the current conversation"),
    value("in", "Time until the first occurrence, such as 5m"),
    value("at", "UTC time of the first occurrence, such as 2027-01-15T14:00:00Z"),
    value("every", "Interval between occurrences, at least one minute. Use with --count"),
    value("count", "Total occurrences including the first, from 2 through 32"),
};
pub const commands = [_]types.Command{
    .{ .name = "serve", .short_help = "Keep a coding agent present in Rooms, answering in the foreground until stopped", .flags = &.{
        dir,
        setting("link", "LINK", "Where the session link is, needed the first time: - reads it from standard input, or give the path of a file holding it. Pipe it from glowcap apps rooms session access issue --dir <session directory> --label bot --rights collaborator --allow readFile"),
        .{ .long = "replace-link", .help = "Replace the stored link with --link. The new link is stored only after the session answers it, and serve exits with a failure if it refuses it. The old access stays active until you revoke it. A link to a different session is refused, so serve another session from a new --dir" },
        setting("harness", "HARNESS", "The coding agent to run: claude, codex, or pi, or external for an agent that is already running and attends with bot attend. Claude Code and Codex run through their ACP adapters, claude-agent-acp and codex-acp, which must be on PATH and signed in on this machine (required the first time)"),
        setting("model", "MODEL", "The model to select when opening an agent session (refused with external)"),
        setting("effort", "EFFORT", "Reasoning effort offered by the selected model (refused with external)"),
        .{ .long = "no-model", .help = "Clear the stored model choice" },
        .{ .long = "no-effort", .help = "Clear the stored reasoning effort" },
        setting("permission", "PERMISSION", "What the agent may do: safe keeps it to its own working directory and the bot's actions, full lets it do anything you can (safe unless set, and codex, pi, and external need full)"),
        setting("extensions", "EXTENSIONS", "What the agent loads of what you installed in it yourself, such as extensions, skills, and MCP servers: none runs the agent as it ships, installed loads them (none unless set, claude takes installed only with --permission full, codex and pi take either, and external needs installed)"),
        setting("watch-detail", "WATCH_DETAIL", "What each turn's card shows every reader: outline shows each step's title and the first line of each of the agent's thoughts, full adds each step's commands, diffs, and results (outline unless set)"),
        setting("deadline", "DEADLINE", "Seconds one reply may show no work before it is stopped, from 1 up to a day (600 unless set)"),
        setting("glowcap", "GLOWCAP", "Path of the glowcap program the agent runs, when this one was not installed as a package"),
        setting("workdir", "WORKDIR", "Use an existing project directory for all turns with either session scope"),
        setting("session-scope", "SESSION_SCOPE", "Use one agent session per conversation (default), or bot to share agent context across rooms and direct messages, which external needs"),
        setting("conversation-limit", "CONVERSATION_LIMIT", "Messages in one conversation the bot answers in an hour (60 unless set)"),
        setting("instructions", "INSTRUCTIONS", "A text file of up to 16,384 bytes of your own instructions for the agent, read for every reply"),
        .{ .long = "login-service", .help = "Use the saved bot settings for a login service. Takes only --dir and ignores Rooms bot setting variables" },
        .{ .long = "no-instructions", .help = "Drop the stored instructions file" },
        .{ .long = "no-workdir", .help = "Clear the project directory. Use one bot workspace in bot scope or one directory per conversation in conversation scope" },
    }, .run = run("serve") },
    .{ .name = "status", .short_help = "Show whether the bot is running and what it last did", .flags = &.{dir}, .run = run("status") },
    .{ .name = "ready", .short_help = "Exit 0 only while a serve holds the bot directory, its access is active, its session answers, and its agent is not refused its sign-in, for a container health check", .flags = &.{dir}, .run = run("ready") },
    .{ .name = "install", .short_help = "Write a login service for a configured bot and print its start and stop commands", .flags = &.{
        dir,
        value("path", "Executable search path for the service, using absolute directories (defaults to this command's PATH)"),
    }, .run = run("install") },
    .{ .name = "uninstall", .short_help = "Remove the generated login service file after stopping the service", .flags = &.{dir}, .run = run("uninstall") },
    .{ .name = "attend", .short_help = "Answer for a bot served with --harness external: print one JSON line for each prompt and each stop until stopped", .flags = &.{dir}, .run = run("attend") },
    .{ .name = "step", .short_help = "While attending, show one step of the work on the turn's card", .flags = &.{
        dir,
        value("id", "The id of the latest prompt line (required)"),
        value("title", "What the step did, in a few words (required)"),
        value("text", "The step's detail or output, or - to read it from standard input"),
        .{ .long = "failed", .help = "Show the step as failed" },
    }, .run = run("step") },
    .{ .name = "thought", .short_help = "While attending, post a public progress update on the turn's card", .flags = &.{
        dir,
        value("id", "The id of the latest prompt line (required)"),
        value("text", "The public update, or - to read it from standard input (required)"),
    }, .run = run("thought") },
    .{ .name = "fail", .short_help = "While attending, fail each open turn the agent has begun. A turn begins when the agent sends a step, thought, or answer with its id", .flags = &.{
        dir,
        value("id", "Fail only this exact prompt, even before the first step. A newer follow-up stays open"),
        value("text", "Why the agent stopped, for bot.log, or - to read it from standard input (not logged with --kind sign-in)"),
        .{ .long = "unbegun", .help = "Also fail a turn the agent has sent no command for, as when it stopped on an error" },
        value("kind", "How the agent failed: sign-in, usage-limit, declined, outage, or crash (crash unless set). After a crash or an outage the bot asks once more before it posts the failure, and it posts any other kind at once"),
    }, .run = run("fail") },
    .{ .name = "answer", .short_help = "While attending, end the turn with the bot's reply", .flags = &.{
        dir,
        value("id", "The id of the latest prompt line (required)"),
        value("text", "The reply, or - to read it from standard input (required)"),
    }, .run = run("answer") },
    .{ .name = "mcp", .short_help = "Serve the current bot turn’s Rooms tools over MCP on standard input and output", .run = mcp },
    .{ .name = "say", .short_help = "During a turn, post a message as the bot in its conversation, another, or directly to a member", .flags = &.{
        turn,
        text,
        conversation,
        dm,
        dm_operation,
        dm_base,
    }, .run = during_turn("say") },
    .{ .name = "send", .short_help = "During a turn, send files from the agent's working directory to its conversation, another, or directly to a member", .flags = &.{
        turn,
        text,
        .{ .long = "file", .help = "A file in the agent's working directory to send (repeat for several)", .kind = .string_flag, .repeatable = true },
        conversation,
        dm,
        dm_operation,
        dm_base,
    }, .run = during_turn("send") },
    .{ .name = "command", .short_help = "During a turn, run a Rooms application command as the bot", .flags = &.{ turn, operation, base }, .positionals = &.{.{ .name = "arguments", .help = "Command name followed by its arguments", .variadic = true }}, .run = during_turn("command") },
    .{ .name = "join", .short_help = "During a turn, join an existing listed room in this conversation's directory", .flags = &.{ turn, value("room", "Exact listed room name") }, .run = during_turn("join") },
    .{ .name = "workspace", .short_help = "During a turn, show the workspace the bot sees", .flags = &.{
        turn,
    }, .run = during_turn("workspace") },
    .{ .name = "members", .short_help = "During a turn, show the current room’s members and introductions", .flags = &.{
        turn,
    }, .run = during_turn("members") },
    .{ .name = "fetch", .short_help = "During a turn, save a file from a recent message in the conversation", .flags = &.{
        turn,
        value("line", "The earlier line, by its line in the prompt (required)"),
        value("index", "The file's index in the prompt. Required when the line has several files"),
    }, .run = during_turn("fetch") },
    .{ .name = "remind", .short_help = "Post a saved message in this conversation when due", .flags = &(schedule ++ [_]Flag{ turn, value("text", "The message to post") }), .run = during_turn("remind") },
    .{ .name = "schedule", .short_help = "Run an agent turn in this conversation when due, using the model budget", .flags = &(schedule ++ [_]Flag{ turn, value("task", "What the agent should do when the turn starts") }), .run = during_turn("schedule") },
    .{ .name = "reminders", .short_help = "List reminders and scheduled tasks for this conversation", .flags = &schedule_control, .run = front("rooms-bot", null, "reminders") },
    .{ .name = "cancel-reminder", .short_help = "Cancel a reminder or scheduled task in this conversation", .flags = &(schedule_control ++ [_]Flag{value("id", "The schedule to cancel")}), .run = front("rooms-bot", null, "cancel-reminder") },
    .{ .name = "background", .short_help = "During a turn, start a shell command that keeps running after the turn and shows in its conversation", .flags = &.{
        turn,
        value("id", "A name for this command in the current conversation"),
        value("command", "The shell command to run, in the directory the agent calls from"),
    }, .run = during_turn("background") },
    .{ .name = "backgrounds", .short_help = "During a turn, list this conversation’s background commands, or read one", .flags = &.{ turn, value("id", "The command to read, with the latest of what it printed") }, .run = during_turn("backgrounds") },
    .{ .name = "stop-background", .short_help = "During a turn, stop a background command in this conversation", .flags = &.{ turn, value("id", "The command to stop") }, .run = during_turn("stop-background") },
    .{ .name = "actions", .short_help = "During a turn, list the bot's actions and their outcomes from its own record", .flags = &.{turn}, .run = during_turn("actions") },
    .{ .name = "task-checkpoint", .short_help = "During a turn, create a named checkpoint or use the handle supplied in the ask", .flags = &.{
        turn,
        value("label", "Display name when creating a checkpoint"),
        value("handle", "The task handle supplied in a message this turn answers"),
        value("revision", "When updating, the revision you read"),
        value("text", "When creating or updating, the full shareable checkpoint"),
    }, .run = during_turn("task-checkpoint") },
};
