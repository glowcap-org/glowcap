//! CapTP lab TUI: ECS-lite scene, transcript + prompt dock, CapTP rail.
const std = @import("std");
const vaxis = @import("vaxis");
const Ctx = @import("../ctx.zig").Ctx;
const exit_codes = @import("../exit_codes.zig");
const log = @import("../operability/log.zig");
const teach = @import("teach.zig");
const theme = @import("theme.zig");
const complete = @import("complete.zig");
const layout = @import("layout.zig");
const panes = @import("panes.zig");
const flash_mod = @import("flash.zig");
const blocks = @import("blocks.zig");
const exec = @import("exec.zig");
const await_queue = @import("await_queue.zig");
const select_mod = @import("select.zig");
const ecs = @import("ecs/mod.zig");

const input_mod = @import("input.zig");
const Event = input_mod.Event;

const LabDivert = struct {
    store: *blocks.Store,
    fn write(ptr: *anyopaque, msg: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        var it = std.mem.splitScalar(u8, msg, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            // best-effort: a diverted log line the store cannot take is dropped.
            exec.appendDivertLine(self.store, line) catch {};
        }
    }
};

fn envTruthy(environ: *const std.process.Environ.Map, key: []const u8) bool {
    const v = environ.get(key) orelse return false;
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "yes");
}

pub fn run(ctx: *Ctx) !u8 {
    ctx.front = .repl;

    var tty_buf: [1024]u8 = undefined;
    var tty = try vaxis.Tty.init(ctx.io, &tty_buf);
    defer tty.deinit();

    var vx = try vaxis.init(ctx.io, ctx.gpa, @constCast(ctx.environ), .{});
    defer vx.deinit(ctx.gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(ctx.io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    // Mouse on: wheel/click + in-app drag-select (copy on release). Shift+drag
    // leaves selection to the terminal. GLOWCAP_REPL_NO_MOUSE=1 disables all of it.
    const no_mouse = envTruthy(ctx.environ, "GLOWCAP_REPL_NO_MOUSE");
    if (!no_mouse) {
        try vx.setMouseMode(tty.writer(), true);
    }
    // best-effort: terminal-mode restore at teardown; the terminal may be gone.
    defer if (!no_mouse) vx.setMouseMode(tty.writer(), false) catch {};
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    {
        const ws = try tty.getWinsize();
        try vx.resize(ctx.gpa, tty.writer(), ws);
    }

    var progress = teach.Progress.fromEnv(ctx.environ);
    progress.syncFromCtx(ctx);

    var store = blocks.Store.init(ctx.gpa);
    defer store.deinit();

    var lab = ecs.LabWorld.init(ctx.gpa);
    defer lab.deinit();
    lab.res.no_mouse = no_mouse;
    lab.transcript_e = try lab.entities.spawn();
    lab.prompt_e = try lab.entities.spawn();
    lab.jump_chip_e = try lab.entities.spawn();
    lab.menu_e = try lab.entities.spawn();

    var lab_divert = LabDivert{ .store = &store };
    log.setDivert(.{ .ptr = @ptrCast(&lab_divert), .writeFn = LabDivert.write });
    defer log.setDivert(null);

    if (!progress.quiet) {
        try exec.appendWorkbenchReady(&store);
    }

    // Bounded drain buffer: one paint per burst keeps hover/scroll/select fluid.
    var burst: [64]Event = undefined;

    var captp_q = await_queue.Queue.init(ctx.gpa);
    var input = input_mod.Input.init(ctx, &lab, &store, &progress, &captp_q, &vx);
    defer input.deinit();
    const reduced_motion = envTruthy(ctx.environ, "GLOWCAP_REPL_REDUCED_MOTION");
    captp_q.reduced_motion = reduced_motion;
    var closed = false;
    defer {
        // The active flag is a live vow listener. Close the session while the
        // queue still owns that flag, then reclaim the queue on every exit.
        if (!closed) {
            if (ctx.closeOwned(.cancel)) |failure| ctx.logCloseFailure("repl close", failure);
        }
        captp_q.deinit();
    }

    while (true) {
        // Idle: non-blocking step so rail counts stay live between key events.
        if (!captp_q.busy()) {
            if (ctx.activeSession()) |s| try captp_q.advanceSession(s, &store, 0);
        }

        // CapTP busy: socket wake (`stepReadable(frame_ms)`). Flash-only: no sleep,
        // paint the rail tip then clear (animation only when waiting is real).
        var burst_n: usize = 0;
        if (captp_q.busy()) {
            if (try loop.tryEvent()) |ev| {
                burst[0] = ev;
                burst_n = 1;
            } else if (ctx.activeSession()) |s| {
                try captp_q.advanceSession(s, &store, await_queue.frame_ms);
            } else {
                try std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(await_queue.frame_ms), .real);
            }
        } else if (input.flash_frames > 0) {
            if (try loop.tryEvent()) |ev| {
                burst[0] = ev;
                burst_n = 1;
            }
            // else fall through immediately to paint/decrement
        } else {
            burst[0] = try loop.nextEvent();
            burst_n = 1;
        }
        while (burst_n > 0 and burst_n < burst.len) {
            const next = try loop.tryEvent() orelse break;
            // Coalesce consecutive mouse motions/drags to the latest sample.
            if (next == .mouse and burst[burst_n - 1] == .mouse) {
                const prev = burst[burst_n - 1].mouse;
                const cur = next.mouse;
                const prev_move = prev.type == .motion or prev.type == .drag;
                const cur_move = cur.type == .motion or cur.type == .drag;
                if (prev_move and cur_move and prev.button == cur.button) {
                    burst[burst_n - 1] = next;
                    continue;
                }
            }
            burst[burst_n] = next;
            burst_n += 1;
        }

        if (try input.handle(burst[0..burst_n], &tty)) break;

        if (captp_q.busy()) {
            input.showFlash(try captp_q.tick(ctx, &store, &progress, &input.completions));
        }

        if (input.flash_frames > 0) {
            input.flash_frames -= 1;
            if (input.flash_frames == 0) input.flash = .none;
        }

        progress.syncFromCtx(ctx);
        input.transcript_inner = try render(
            &vx,
            &tty,
            ctx,
            &input.editor,
            &store,
            &lab,
            &progress,
            input.menu_open,
            input.menu_buf[0..input.menu_n],
            input.menu_sel,
            flash_mod.shown(input.flash, reduced_motion),
            &input.transcript_view_h,
            &input.jump_btn,
        );
    }

    const close_failure = ctx.closeOwned(.cancel);
    closed = true;
    if (close_failure) |failure| {
        ctx.logCloseFailure("repl close", failure);
        return ctx.mapCloseErr(failure.cause);
    }
    return exit_codes.ok;
}

/// Screen rect shared with layout helpers (same space as mouse col/row).
const RectCompat = layout.ScreenRect;

fn modeBadge(mode: ecs.Mode) []const u8 {
    return switch (mode) {
        .prompt => "",
        .complete => "COMPLETE",
        .transcript => "TRANSCRIPT",
        .quiet => "QUIET",
        .help => "HELP",
    };
}

fn panelBadge(panel: ecs.PanelFocus) []const u8 {
    return switch (panel) {
        .prompt => "prompt",
        .transcript => "transcript",
        .rail_exports => "exports",
        .rail_imports => "imports",
        .rail_answers => "answers",
    };
}

fn tourFromPanel(panel: ecs.PanelFocus) ?teach.Pane {
    return switch (panel) {
        .rail_exports => .exports,
        .rail_imports => .imports,
        .rail_answers => .answers,
        else => null,
    };
}

fn focusBorder(focused: bool) vaxis.Window.BorderOptions {
    return if (focused) theme.borderFocus() else theme.borderIdle();
}

fn render(
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    ctx: *Ctx,
    text_input: *vaxis.widgets.TextInput,
    store: *blocks.Store,
    lab: *ecs.LabWorld,
    progress: *const teach.Progress,
    menu_open: bool,
    menu_items: []const complete.Candidate,
    menu_sel: usize,
    flash: panes.Flash,
    transcript_view_h: *usize,
    jump_btn_out: *?panes.JumpButton,
) !RectCompat {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const frame = arena.allocator();

    const win = vx.window();
    win.clear();

    const quiet = lab.res.mode == .quiet;
    const g = layout.compute(win.width, win.height, menu_open and menu_items.len > 0, menu_items.len, progress.guide_active);

    var y: u16 = 0;
    if (g.status_h > 0) {
        const status_win = win.child(.{ .x_off = 0, .y_off = y, .width = win.width, .height = g.status_h });
        // Mode badge wins over panel chip when an overlay mode is active.
        const badge = modeBadge(lab.res.mode);
        const chip = if (badge.len > 0) badge else panelBadge(lab.res.panel);
        panes.drawStatus(status_win, ctx, frame, chip);
        y += g.status_h;
    }

    if (g.stage_h > 0) {
        panes.drawStage(win.child(.{ .x_off = 0, .y_off = y, .width = win.width, .height = g.stage_h }), progress, frame);
        y += g.stage_h;
    }
    if (g.strip_h > 0 or (quiet and g.mode == .split)) {
        const sh = if (g.strip_h > 0) g.strip_h else @as(u16, 1);
        if (quiet or g.strip_h > 0) {
            panes.drawTablesStrip(win.child(.{ .x_off = 0, .y_off = y, .width = win.width, .height = sh }), ctx, flash, frame);
            if (g.strip_h > 0) y += g.strip_h;
        }
    }

    var transcript_inner: RectCompat = .{};
    if (g.main_h > 0) {
        const rail_tour = tourFromPanel(lab.res.panel);
        const panel_on_rail = rail_tour != null;
        const show_rail = g.mode == .split and g.rail_w > 0 and !quiet;
        if (show_rail) {
            const rail_win = win.child(.{
                .x_off = g.repl_w,
                .y_off = y,
                .width = g.rail_w,
                .height = g.main_h,
                .border = focusBorder(panel_on_rail),
            });
            panes.drawTablesRail(rail_win, ctx, flash, rail_tour, frame);
        }

        const repl_w = if (show_rail) g.repl_w else win.width;
        var ry: u16 = 0;
        if (g.transcript_h > 0) {
            const transcript_focused = lab.res.panel == .transcript or lab.res.mode == .transcript;
            const tw = win.child(.{
                .x_off = 0,
                .y_off = y + ry,
                .width = repl_w,
                .height = g.transcript_h,
                .border = focusBorder(transcript_focused),
            });
            var jump_buf: [32]u8 = undefined;
            const jump_label: ?[]const u8 = if (store.scroll_off > 0 and store.new_while_paused > 0)
                std.mem.print(&jump_buf, "↓ {d} new", .{store.new_while_paused}) catch "↓ jump"
            else if (store.scroll_off > 0)
                "↓ jump"
            else
                null;
            // One source of truth: vaxis all-border + 1-row title → content rect.
            const content = layout.contentBelowTitle(0, y + ry, repl_w, g.transcript_h);
            jump_btn_out.* = null;
            if (jump_label) |jl| {
                jump_btn_out.* = panes.layoutJumpButton(content.x, content.y, content.w, content.h, jl);
            }
            const over_jump = if (jump_btn_out.*) |jb| jb.contains(lab.res.mouse_col, lab.res.mouse_row) else false;
            const range: ?select_mod.Anchors = if (lab.res.selection.highlights())
                lab.res.selection.anchors
            else
                null;
            panes.drawTranscriptBlocks(
                tw,
                store,
                modeBadge(lab.res.mode),
                transcript_focused,
                range,
                content.x,
                content.y,
            );
            transcript_inner = .{ .x = content.x, .y = content.y, .w = content.w, .h = content.h };
            transcript_view_h.* = if (content.h > 0) content.h else 1;
            store.clampView(transcript_view_h.*);
            if (lab.transcript_e) |te| {
                lab.rect.set(te, .{ .x = content.x, .y = content.y, .w = content.w, .h = content.h });
            }
            if (jump_btn_out.*) |jb| {
                panes.drawJumpButton(win, jb, over_jump, lab.res.jump_pressed, frame);
                if (lab.jump_chip_e) |je| {
                    lab.rect.set(je, .{ .x = jb.x, .y = jb.y, .w = jb.w, .h = jb.h });
                }
            }
            ry += g.transcript_h;
        } else {
            jump_btn_out.* = null;
        }
        if (g.menu_h > 0 and menu_open) {
            const menu_frame_y = y + ry;
            const mw = win.child(.{
                .x_off = 0,
                .y_off = menu_frame_y,
                .width = repl_w,
                .height = g.menu_h,
                .border = theme.borderIdle(),
            });
            panes.drawMenu(mw, menu_items, menu_sel, frame);
            const menu_content = layout.contentBelowTitle(0, menu_frame_y, repl_w, g.menu_h);
            if (lab.menu_e) |me| {
                lab.rect.set(me, .{ .x = menu_content.x, .y = menu_content.y, .w = menu_content.w, .h = menu_content.h });
            }
            ry += g.menu_h;
        }
        if (g.prompt_h > 0 and lab.res.mode != .transcript) {
            const prompt_focused = lab.res.panel == .prompt;
            const prompt_frame_y = y + ry;
            const pw = win.child(.{
                .x_off = 0,
                .y_off = prompt_frame_y,
                .width = repl_w,
                .height = g.prompt_h,
                .border = focusBorder(prompt_focused),
            });
            panes.drawPromptDock(pw, ctx, progress, text_input, frame, prompt_focused);
            if (lab.prompt_e) |pe| {
                // Full outer frame (incl. border): click chrome still focuses the dock.
                lab.rect.set(pe, .{ .x = 0, .y = prompt_frame_y, .w = repl_w, .h = g.prompt_h });
            }
        }
    }

    if (lab.res.mode == .help) {
        panes.drawHelpModal(win, frame);
    }

    try vx.render(tty.writer());
    return transcript_inner;
}
