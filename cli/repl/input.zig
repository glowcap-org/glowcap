//! Apply terminal events in input order. Only rendering is batched.
const std = @import("std");
const vaxis = @import("vaxis");
const Ctx = @import("../ctx.zig").Ctx;
const teach = @import("teach.zig");
const complete = @import("complete.zig");
const layout = @import("layout.zig");
const panes = @import("panes.zig");
const blocks = @import("blocks.zig");
const exec = @import("exec.zig");
const history_mod = @import("history.zig");
const await_queue = @import("await_queue.zig");
const width_mod = @import("width.zig");
const ecs = @import("ecs/mod.zig");
const mouse = @import("mouse.zig");
const prompt_edit = @import("prompt_edit.zig");

pub const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    mouse: vaxis.Mouse,
};

pub const Input = struct {
    ctx: *Ctx,
    lab: *ecs.LabWorld,
    store: *blocks.Store,
    progress: *teach.Progress,
    captp_q: *await_queue.Queue,
    vx: *vaxis.Vaxis,
    editor: vaxis.widgets.TextInput,
    completions: complete.State,
    hist: history_mod.History,
    scratch: [prompt_edit.max_bytes]u8 = undefined,
    menu_open: bool = false,
    menu_sel: usize = 0,
    menu_buf: [32]complete.Candidate = undefined,
    menu_n: usize = 0,
    flash: panes.Flash = .none,
    flash_frames: u8 = 0,
    transcript_view_h: usize = 8,
    transcript_inner: layout.ScreenRect = .{},
    jump_btn: ?panes.JumpButton = null,
    selection_text: std.ArrayList(u8) = .empty,

    pub fn init(ctx: *Ctx, lab: *ecs.LabWorld, store: *blocks.Store, progress: *teach.Progress, queue: *await_queue.Queue, vx: *vaxis.Vaxis) Input {
        return .{
            .ctx = ctx,
            .lab = lab,
            .store = store,
            .progress = progress,
            .captp_q = queue,
            .vx = vx,
            .editor = vaxis.widgets.TextInput.init(ctx.gpa),
            .completions = complete.State.init(ctx.gpa),
            .hist = history_mod.History.init(ctx.gpa),
        };
    }

    pub fn deinit(self: *Input) void {
        self.selection_text.deinit(self.ctx.gpa);
        self.hist.deinit();
        self.completions.deinit();
        self.editor.deinit();
    }

    pub fn handle(self: *Input, events: []const Event, tty: *vaxis.Tty) !bool {
        for (events) |event| {
            const quit = self.dispatch(event, tty) catch |err| switch (err) {
                error.PromptTooLong => {
                    self.dismissCompletion();
                    self.store.pinLive();
                    try self.store.appendLine(.error_line, std.fmt.comptimePrint("! Command exceeds {d} bytes. Shorten it before submitting.", .{prompt_edit.max_bytes}));
                    continue;
                },
                else => return err,
            };
            if (quit) return true;
        }
        return false;
    }

    fn dismissCompletion(self: *Input) void {
        self.menu_open = false;
        if (self.lab.res.mode == .complete) self.lab.res.mode = .prompt;
    }

    pub fn showFlash(self: *Input, flash: panes.Flash) void {
        if (flash == .none) return;
        self.flash = flash;
        self.flash_frames = 2;
    }

    fn dispatch(self: *Input, event: Event, tty: *vaxis.Tty) !bool {
        switch (event) {
            .key_press => |key| {
                if (ecs.intent.fromKey(key, self.lab.res.mode, self.menu_open)) |intent| return self.apply(intent);
                self.dismissCompletion();
                if (self.lab.res.mode == .prompt or self.lab.res.mode == .quiet) {
                    try self.editor.update(.{ .key_press = key });
                    if (!key.mods.ctrl and !key.mods.alt and key.codepoint >= 32) {
                        self.lab.res.panel = .prompt;
                    }
                }
            },
            .winsize => |ws| {
                try self.vx.resize(self.ctx.gpa, tty.writer(), ws);
                self.vx.queueRefresh();
            },
            .mouse => |m| {
                if (self.lab.res.no_mouse) return false;
                try mouse.handleMouse(
                    self.vx,
                    self.lab,
                    self.store,
                    &self.editor,
                    &self.scratch,
                    m,
                    self.transcript_view_h,
                    self.transcript_inner,
                    self.jump_btn,
                    &self.menu_open,
                    self.menu_buf[0..self.menu_n],
                    &self.menu_sel,
                    &self.selection_text,
                    self.ctx,
                );
            },
        }

        return false;
    }

    fn apply(self: *Input, intent: ecs.Intent) !bool {
        switch (intent) {
            .quit => return true,
            .redraw => self.vx.queueRefresh(),
            .cancel_pending => {
                if (self.captp_q.active != null) {
                    self.showFlash(try self.captp_q.cancelActive(self.ctx, self.store, self.progress, &self.completions));
                } else if (self.lab.res.mode == .quiet) {
                    self.lab.res.mode = .prompt;
                }
            },
            .scroll => |d| self.store.scroll(self.transcript_view_h, d),
            .scroll_page => |d| {
                const page: i32 = @intCast(@max(self.transcript_view_h, @as(usize, 1)));
                self.store.scroll(self.transcript_view_h, d * page);
            },
            .jump_top => {
                self.store.scroll_off = layout.clampScroll(std.math.maxInt(usize), self.store.flatLineCount(), self.transcript_view_h);
            },
            .jump_live => self.store.pinLive(),
            .jump_user_turn => |d| self.store.jumpUserTurn(self.transcript_view_h, d),
            .toggle_mode => |m| {
                if (self.lab.res.mode == m) {
                    self.lab.res.mode = .prompt;
                } else {
                    self.lab.res.mode = m;
                }
                if (self.lab.res.mode != .complete) self.menu_open = false;
            },
            .exit_overlay => {
                self.lab.res.mode = .prompt;
                self.menu_open = false;
            },
            .focus_next_panel => {
                self.lab.res.panel = switch (self.lab.res.panel) {
                    .prompt => .transcript,
                    .transcript => .rail_exports,
                    .rail_exports => .rail_imports,
                    .rail_imports => .rail_answers,
                    .rail_answers => .prompt,
                };
            },
            .complete_tab => |dir| {
                self.menu_n = complete.candidates(&self.completions, try prompt_edit.currentLine(&self.editor, &self.scratch), &self.menu_buf);
                if (self.menu_n == 0) {
                    self.menu_open = false;
                } else if (self.menu_n == 1) {
                    try prompt_edit.acceptCandidate(&self.editor, &self.scratch, self.menu_buf[0].token);
                    self.menu_open = false;
                    self.lab.res.mode = .prompt;
                } else {
                    self.menu_sel = if (dir == .backward) self.menu_n - 1 else 0;
                    self.menu_open = true;
                    self.lab.res.mode = .complete;
                    try prompt_edit.previewCandidate(&self.editor, &self.scratch, self.menu_buf[self.menu_sel].token);
                }
            },
            .complete_cycle => |d| {
                if (self.menu_open and self.menu_n > 0) {
                    self.menu_sel = complete.cycleSel(self.menu_sel, self.menu_n, d);
                    try prompt_edit.previewCandidate(&self.editor, &self.scratch, self.menu_buf[self.menu_sel].token);
                }
            },
            .complete_accept => {
                if (self.menu_open and self.menu_n > 0) try prompt_edit.acceptCandidate(&self.editor, &self.scratch, self.menu_buf[self.menu_sel].token);
                self.menu_open = false;
                self.lab.res.mode = .prompt;
            },
            .submit_line => {
                const line = try prompt_edit.currentLine(&self.editor, &self.scratch);
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len > 0) {
                    try self.hist.push(trimmed);
                    self.store.pinLive();
                    const turn = try exec.handleLine(self.ctx, trimmed, self.store, self.progress, &self.completions, self.captp_q);
                    if (turn.quit) return true;
                    if (turn.enqueue_captp) |cap_line| {
                        try self.captp_q.enqueue(self.ctx, cap_line, self.store, self.progress);
                    }
                    if (turn.toggle_quiet) {
                        self.lab.res.mode = if (self.lab.res.mode == .quiet) .prompt else .quiet;
                    }
                    if (turn.focus_pane) |p| self.lab.res.panel = panelFromTour(p);
                    self.showFlash(turn.flash);
                }
                self.editor.clearRetainingCapacity();
                self.hist.resetBrowse();
            },
            .history_prev => {
                const cur = try prompt_edit.currentLine(&self.editor, &self.scratch);
                if (self.hist.prev(cur)) |entry| try prompt_edit.replaceEditorLine(&self.editor, entry);
            },
            .history_next => {
                if (self.hist.next()) |entry| try prompt_edit.replaceEditorLine(&self.editor, entry);
            },
            .copy_selection => {
                if (self.selection_text.items.len > 0) {
                    try mouse.osc52Copy(self.ctx, self.selection_text.items);
                } else {
                    try mouse.fillAndCopySelection(self.ctx, &self.selection_text, self.store, self.lab, self.transcript_view_h, self.transcript_inner, width_mod.ofScreen(&self.vx.screen));
                }
            },
        }
        return false;
    }
};

fn panelFromTour(pane: teach.Pane) ecs.PanelFocus {
    return switch (pane) {
        .exports => .rail_exports,
        .imports => .rail_imports,
        .answers => .rail_answers,
    };
}

test "prompt burst submits only preceding input and refuses a truncated command" {
    const gpa = std.testing.allocator;
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var ctx: Ctx = .{ .io = std.testing.io, .gpa = gpa, .environ = &environ, .front = .repl };
    defer ctx.deinit();
    var lab = ecs.LabWorld.init(gpa);
    defer lab.deinit();
    var store = blocks.Store.init(gpa);
    defer store.deinit();
    var progress: teach.Progress = .{};
    var queue = await_queue.Queue.init(gpa);
    defer queue.deinit();
    // These keys require neither a resize nor terminal output.
    var vx: vaxis.Vaxis = undefined;
    var tty: vaxis.Tty = undefined;
    var input = Input.init(&ctx, &lab, &store, &progress, &queue, &vx);
    defer input.deinit();

    const enter: Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };
    try input.editor.insertSliceAtCursor("help");
    try std.testing.expect(!try input.handle(&.{ enter, .{ .key_press = .{ .codepoint = 'x', .text = "x" } } }, &tty));
    try std.testing.expectEqualStrings("help", input.hist.entries.back().?);
    try std.testing.expectEqualStrings("x", try prompt_edit.currentLine(&input.editor, &input.scratch));

    var burst: [34]Event = @splat(.{ .key_press = .{ .codepoint = vaxis.Key.up } });
    burst[32] = .{ .key_press = .{ .codepoint = vaxis.Key.down } };
    burst[33] = .{ .key_press = .{ .codepoint = 'y', .text = "y" } };
    try std.testing.expect(!try input.handle(&burst, &tty));
    try std.testing.expectEqualStrings("xy", try prompt_edit.currentLine(&input.editor, &input.scratch));

    var oversized: [prompt_edit.max_bytes + 1]u8 = @splat(' ');
    @memcpy(oversized[0..4], "quit");
    oversized[prompt_edit.max_bytes] = 'x';
    try prompt_edit.replaceEditorLine(&input.editor, &oversized);
    try std.testing.expect(!try input.handle(&.{enter}, &tty));
    try std.testing.expectEqual(blocks.Kind.error_line, store.items.back().?.kind);
    try std.testing.expectEqualStrings("help", input.hist.entries.back().?);
    var full: [oversized.len]u8 = undefined;
    try std.testing.expectEqualStrings(&oversized, try prompt_edit.currentLine(&input.editor, &full));
}
