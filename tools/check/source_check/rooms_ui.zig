//! The rooms browser interface's structural contract.
//!
//! A few rules hold that interface together, and none is something a compiler
//! notices. The page draws from one store, so nothing may keep a second copy of
//! the truth in the DOM, and the data layer owns a CapTP session that outlives
//! every render, so it must not reach into the tree. Shared controls keep one
//! visual grammar, the opening screen's states have a writer, the stylesheet
//! imports are complete, and the layout breakpoint is one number the store and
//! the stylesheet agree on.
//!
//! Written down, each is a rule someone has to remember. Here they are the
//! build's answer instead. Wired by the source-check driver
//! (`tools/check/source_check.zig`).

const std = @import("std");
const violation_log = @import("violation_log.zig");
const ui_sources = @import("rooms_ui/ui_sources.zig");

const appendViolation = violation_log.appendViolation;
pub const ui_dir = ui_sources.ui_dir;
const styles_dir = ui_sources.styles_dir;
const keepRoomsSheet = ui_sources.keepRoomsSheet;
pub const loadRoomsCss = ui_sources.loadRoomsCss;
const codeOnly = ui_sources.codeOnly;

pub const checkRoomsTextCatalog = @import("rooms_ui/text_catalog.zig").checkRoomsTextCatalog;
pub const checkRoomsTextVoice = @import("rooms_ui/text_voice.zig").checkRoomsTextVoice;
pub const checkRoomsCustomProperties = @import("rooms_ui/tokens.zig").checkRoomsCustomProperties;
pub const checkRoomsCardWidths = @import("rooms_ui/tokens.zig").checkRoomsCardWidths;
pub const checkRoomsTypeRamp = @import("rooms_ui/tokens.zig").checkRoomsTypeRamp;
pub const checkRoomsGapSteps = @import("rooms_ui/tokens.zig").checkRoomsGapSteps;
pub const checkRoomsComposedTokens = @import("rooms_ui/tokens.zig").checkRoomsComposedTokens;
pub const checkRoomsRequestDeadlines = @import("rooms_ui/tokens.zig").checkRoomsRequestDeadlines;

/// Who writes the opening screen's state, for `checkRoomsBootStates`.
const boot_writers = [_][]const u8{ ui_dir ++ "/page.html", ui_dir ++ "/browser/opening_screen.ts" };

/// What a module may not mention, and why it may not.
const Ban = struct {
    file: []const u8,
    needles: []const []const u8,
    because: []const u8,
};

const dom_needles = [_][]const u8{
    "document.",
    "getElementById",
    "querySelector",
    "innerHTML",
    "createElement",
    "classList",
};

const bans = [_]Ban{
    .{
        .file = ui_dir ++ "/session/state_writer.ts",
        .needles = &dom_needles,
        .because = "Rust observations update the presentation store without reading the DOM",
    },
    .{
        .file = ui_dir ++ "/content/notify.ts",
        .needles = &dom_needles,
        .because = "whether the tab is being looked at is a store field with one writer",
    },
};

const tree_bans = [_]Ban{
    .{
        .file = ui_dir ++ "/state",
        .needles = &dom_needles,
        .because = "the store is the one authority for what the page shows, so reading the page back would make it the second",
    },
};

fn checkBanSource(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    source: []const u8,
    ban: Ban,
) !void {
    const code = try codeOnly(gpa, source);
    defer gpa.free(code);
    for (ban.needles) |needle| {
        if (std.mem.find(u8, code, needle) != null) {
            try appendViolation(
                gpa,
                violations,
                "{s} mentions `{s}`: {s}",
                .{ path, needle, ban.because },
            );
        }
    }
}

/// The files that must not touch the document.
pub fn checkRoomsLayerBans(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    for (bans) |ban| {
        const source = root.readFileAlloc(io, ban.file, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: could not read for the DOM ban with {s}", .{ ban.file, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        try checkBanSource(gpa, violations, ban.file, source, ban);
    }

    for (tree_bans) |ban| {
        var dir = root.openDir(io, ban.file, .{ .iterate = true }) catch |err| {
            try appendViolation(gpa, violations, "{s}: could not open for the DOM ban with {s}", .{ ban.file, @errorName(err) });
            continue;
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".ts")) continue;
            const path = try gpa.print("{s}/{s}", .{ ban.file, entry.path });
            defer gpa.free(path);
            const source = root.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
                try appendViolation(gpa, violations, "{s}: could not read for the DOM ban with {s}", .{ path, @errorName(err) });
                continue;
            };
            defer gpa.free(source);
            try checkBanSource(gpa, violations, path, source, ban);
        }
    }
}

const operations_dir = "operations";

/// Modal and Operations controls share one visual grammar.
///
/// A modal's `card-plane` supplies field and button geometry as well as its
/// surface. Operations uses the same components and `.field` class. Letting a
/// caller recreate either locally is how two controls with the same meaning
/// acquire different heights, focus rings, and pending states.
pub fn checkRoomsControlSurfaces(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var dir = root.openDir(io, ui_dir, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: could not open for the shared-control check with {s}", .{ ui_dir, @errorName(err) });
        return;
    };
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var read_operations = false;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".tsx")) continue;
        const path = try gpa.print("{s}/{s}", .{ ui_dir, entry.path });
        defer gpa.free(path);
        const source = root.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: could not read for the shared-control check with {s}", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        const code = try codeOnly(gpa, source);
        defer gpa.free(code);

        // Inspect string literals individually. A ternary may put two class
        // strings on one line, so a line-wide search would let the good arm
        // conceal the bad one.
        var at: usize = 0;
        while (at < code.len) {
            const quote = code[at];
            if (quote != '"' and quote != '\'' and quote != '`') {
                at += 1;
                continue;
            }
            const start = at + 1;
            at = start;
            while (at < code.len and code[at] != quote) {
                if (code[at] == '\\' and at + 1 < code.len) at += 2 else at += 1;
            }
            const literal = code[start..@min(at, code.len)];
            if (std.mem.find(u8, literal, "modal-card") != null and
                std.mem.find(u8, literal, "card-plane") == null)
            {
                try appendViolation(
                    gpa,
                    violations,
                    "{s} gives a modal `modal-card` without `card-plane`; every modal inherits its surface and control geometry from the shared card plane",
                    .{path},
                );
            }
            at = @min(at + 1, code.len);
        }

        if (!std.mem.startsWith(u8, entry.path, operations_dir ++ "/")) continue;
        read_operations = true;
        if (std.mem.find(u8, code, "<button") != null) {
            try appendViolation(
                gpa,
                violations,
                "{s} draws a raw `<button`; Operations actions use Button or IconButton so size, semantics, focus, and pending feedback stay shared",
                .{path},
            );
        }
        for ([_][]const u8{ "<input", "<select" }) |tag| {
            var found_at: usize = 0;
            while (std.mem.findPos(u8, code, found_at, tag)) |found| {
                const end = std.mem.findPos(u8, code, found, ">") orelse code.len;
                const element = code[found..end];
                if (std.mem.find(u8, element, "className=\"field\"") == null) {
                    try appendViolation(
                        gpa,
                        violations,
                        "{s} draws `{s}` without the shared `field` class; Operations inputs and selects keep one height, focus treatment, and disabled state",
                        .{ path, tag },
                    );
                }
                found_at = @min(end + 1, code.len);
            }
        }
    }
    if (!read_operations) {
        try appendViolation(gpa, violations, "{s}/{s}: holds no component to check; when Operations moves, move `operations_dir` with it", .{ ui_dir, operations_dir });
    }
}

test "Operations draws shared controls, and a moved folder is reported" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |item| gpa.free(item);
        violations.deinit(gpa);
    }
    try tmp.dir.createDirPath(io, ui_dir ++ "/" ++ operations_dir);
    try checkRoomsControlSurfaces(io, gpa, tmp.dir, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expect(std.mem.find(u8, violations.items[0], "holds no component") != null);

    try tmp.dir.writeFile(io, .{
        .sub_path = ui_dir ++ "/" ++ operations_dir ++ "/Row.tsx",
        .data = "<button /><input className=\"field\" /><select />",
    });
    try checkRoomsControlSurfaces(io, gpa, tmp.dir, &violations);
    try std.testing.expectEqual(@as(usize, 3), violations.items.len);
    try std.testing.expect(std.mem.find(u8, violations.items[1], "raw `<button`") != null);
    try std.testing.expect(std.mem.find(u8, violations.items[2], "`<select`") != null);
}

/// The opening screen is drawn for states something writes, on an
/// attribute something stamps.
///
/// That screen's state machine spans three files with no compiler between them.
/// page.html stamps `data-boot` as the document is parsed and again if the
/// bundle never arrives, ui/browser/opening_screen.ts writes it when the page is
/// running and when it hands the page over, and page.css decides what each of those looks like.
/// Rename a state on either side and the sheet keeps a rule that matches
/// nothing: a screen that never explains itself, or one that never goes away.
/// Rename the attribute and the damage is the other way round, because the
/// sheet asks about its absence too, `:root:not([data-boot])` is how a browser
/// with scripting off is recognised, and against an attribute nobody writes it
/// matches every page, so every reader is told this page needs JavaScript. Both
/// still load, so nothing else notices.
///
/// Only this direction is worth checking. A state the sheet does not draw is no
/// defect: `running` exists to tell the watcher the bundle arrived, and nobody
/// is meant to see it.
pub fn checkRoomsBootStates(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const sheet = (try loadRoomsCss(io, gpa, root, violations)) orelse return;
    defer gpa.free(sheet);

    var written: std.ArrayList(u8) = .empty;
    defer written.deinit(gpa);
    for (boot_writers) |writer| {
        const source = root.readFileAlloc(io, writer, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: could not be read with {s}", .{ writer, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        try written.appendSlice(gpa, source);
    }

    // The sheet spells it `data-boot`; a script writing it spells the same
    // attribute `dataset.boot`. One name, two syntaxes, so the check has to
    // carry the translation between them.
    if (std.mem.find(u8, sheet, "[data-boot") != null and
        std.mem.find(u8, written.items, "dataset.boot") == null)
    {
        try appendViolation(
            gpa,
            violations,
            "{s} stylesheets key the opening screen on `data-boot`, but neither {s} nor {s} stamps `dataset.boot`; the sheet's absence rule would then match every page and tell every reader this one needs JavaScript",
            .{ ui_dir, boot_writers[0], boot_writers[1] },
        );
    }

    const drawn = "[data-boot=\"";
    var at: usize = 0;
    while (std.mem.findPos(u8, sheet, at, drawn)) |found| {
        const start = found + drawn.len;
        const end = std.mem.findScalarPos(u8, sheet, start, '"') orelse break;
        at = end;
        const quoted = try gpa.print("\"{s}\"", .{sheet[start..end]});
        defer gpa.free(quoted);
        if (std.mem.find(u8, written.items, quoted) == null) {
            try appendViolation(
                gpa,
                violations,
                "{s} stylesheets draw the opening screen's {s} state, but neither {s} nor {s} writes it; the rule matches nothing and the screen goes on showing whatever it was showing",
                .{ ui_dir, quoted, boot_writers[0], boot_writers[1] },
            );
        }
    }
}

/// The stylesheet import list, then the layout breakpoint.
///
/// `page.css` is the only sheet the browser loads, so a sheet it does not
/// import is dead.
pub fn checkRoomsConfig(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    {
        const page = root.readFileAlloc(io, styles_dir ++ "/page.css", gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}/page.css: could not be read with {s}", .{ styles_dir, @errorName(err) });
            return;
        };
        defer gpa.free(page);
        var dir = root.openDir(io, styles_dir, .{ .iterate = true }) catch |err| {
            try appendViolation(gpa, violations, "{s}: could not be opened with {s}", .{ styles_dir, @errorName(err) });
            return;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(io) catch |err| {
                try appendViolation(
                    gpa,
                    violations,
                    "{s}: failed while listing stylesheets with {s}",
                    .{ styles_dir, @errorName(err) },
                );
                break;
            }) orelse break;
            if (entry.kind == .directory) continue;
            if (!keepRoomsSheet(entry.name)) continue;
            if (std.mem.eql(u8, entry.name, "page.css")) continue;
            const needle = try gpa.print("@import url(\"{s}\")", .{entry.name});
            defer gpa.free(needle);
            if (std.mem.find(u8, page, needle) == null) {
                try appendViolation(
                    gpa,
                    violations,
                    "{s}/page.css does not import {s}; the browser would never load that sheet",
                    .{ styles_dir, entry.name },
                );
            }
        }
    }

    try checkLayoutBreakpoint(io, gpa, root, violations);
}

/// One number for the layout breakpoint.
///
/// The store's `mobileQuery`, the layout `@media` block in `stream.css`, and
/// every other width query within `breakpoint_reach` pixels of it are
/// forms of the same breakpoint. A narrow query is `max-width: N` and a
/// wide one is `min-width: N+1`. `stream.css` has to carry the layout block so
/// the number cannot vanish from the sheets.
fn checkLayoutBreakpoint(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const store_path = ui_dir ++ "/state/store.ts";
    const sheet_path = styles_dir ++ "/stream.css";
    const store = root.readFileAlloc(io, store_path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: cannot be read for the layout breakpoint ({s})", .{ store_path, @errorName(err) });
        return;
    };
    defer gpa.free(store);
    const sheet = root.readFileAlloc(io, sheet_path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: cannot be read for the layout breakpoint ({s})", .{ sheet_path, @errorName(err) });
        return;
    };
    defer gpa.free(sheet);
    const store_code = try codeOnly(gpa, store);
    defer gpa.free(store_code);
    const sheet_code = try codeOnly(gpa, sheet);
    defer gpa.free(sheet_code);
    const in_store = breakpointPx(store_code, store_media_marker);
    const in_sheet = breakpointPx(sheet_code, sheet_media_marker);
    if (in_store == null or in_sheet == null or in_store.? != in_sheet.?) {
        try appendViolation(
            gpa,
            violations,
            "the layout breakpoint must be one number: {s} `mobileQuery` says {?d}px and the {s} layout `@media` block says {?d}px; they are two places that have to agree",
            .{ store_path, in_store, sheet_path, in_sheet },
        );
    }
    const narrow = in_store orelse return;
    var dir = root.openDir(io, styles_dir, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: could not be opened with {s}", .{ styles_dir, @errorName(err) });
        return;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch |err| {
            try appendViolation(gpa, violations, "{s}: failed while listing stylesheets with {s}", .{ styles_dir, @errorName(err) });
            return;
        }) orelse break;
        if (entry.kind == .directory) continue;
        if (!keepRoomsSheet(entry.name)) continue;
        const path = try gpa.print("{s}/{s}", .{ styles_dir, entry.name });
        defer gpa.free(path);
        const css = root.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: cannot be read for the layout breakpoint ({s})", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(css);
        const code = try codeOnly(gpa, css);
        defer gpa.free(code);
        try appendStrayWidthQueries(gpa, violations, path, code, narrow);
    }
}

/// How many pixels around the breakpoint a width query counts as a form of
/// it. A query farther away is a different breakpoint with its own purpose.
const breakpoint_reach = 10;

/// One violation for each width query in `code` that sits within
/// `breakpoint_reach` pixels of `narrow` and is not `max-width: narrow` or
/// `min-width: narrow + 1`, in source order within each kind.
///
/// It reads only the forms `(max-width: <digits>px)` and `(min-width: <digits>px)`,
/// with any whitespace after the colon. Decimals, other units, a space before the
/// colon, uppercase, and range syntax such as `width <= 820px` are not read.
/// The marker's paren occurs only in a media or container condition, so no
/// at-rule check is needed.
fn appendStrayWidthQueries(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    code: []const u8,
    narrow: u32,
) !void {
    const kinds = [_]struct { name: []const u8, marker: []const u8, expected: u32 }{
        .{ .name = "max-width", .marker = "(max-width:", .expected = narrow },
        .{ .name = "min-width", .marker = "(min-width:", .expected = narrow +| 1 },
    };
    for (kinds) |kind| {
        var at: usize = 0;
        while (std.mem.findPos(u8, code, at, kind.marker)) |found| {
            at = found + kind.marker.len;
            const px = pxAt(code[at..]) orelse continue;
            if (px == kind.expected) continue;
            if (@abs(@as(i64, px) - @as(i64, narrow)) > breakpoint_reach) continue;
            try appendViolation(
                gpa,
                violations,
                "{s}: `{s}: {d}px` is within {d}px of the {d}px layout breakpoint but is not `{s}: {d}px`. Use {d}px to switch with the layout, or move it further away if it is a different breakpoint",
                .{ path, kind.name, px, breakpoint_reach, narrow, kind.name, kind.expected, kind.expected },
            );
        }
    }
}

/// What opens the store's breakpoint, up to the number.
const store_media_marker = "mobileQuery = matchMedia(\"(max-width:";

/// What opens the stylesheet's layout block, up to the number.
const sheet_media_marker = "@media (max-width:";

/// The pixel count written right after the first `marker`, or null when the
/// marker is absent or no whole `<digits>px` follows it.
fn breakpointPx(code: []const u8, marker: []const u8) ?u32 {
    const at = std.mem.find(u8, code, marker) orelse return null;
    return pxAt(code[at + marker.len ..]);
}

/// The whole `<digits>px` at the start of `rest`, after any whitespace, or null.
fn pxAt(rest_in: []const u8) ?u32 {
    const rest = std.mem.trimStart(u8, rest_in, " \t\r\n");
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    if (end == 0 or !std.mem.startsWith(u8, rest[end..], "px")) return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

test "breakpointPx reads the number after a media marker" {
    try std.testing.expectEqual(@as(?u32, 820), breakpointPx("@media (max-width: 820px) {", sheet_media_marker));
    try std.testing.expectEqual(@as(?u32, 820), breakpointPx("const mobileQuery = matchMedia(\"(max-width: 820px)\");", store_media_marker));
    try std.testing.expectEqual(@as(?u32, null), breakpointPx("@media (max-width: 34rem) {", sheet_media_marker));
    try std.testing.expectEqual(@as(?u32, null), breakpointPx("@media (hover: none) {", sheet_media_marker));
}

test "appendStrayWidthQueries flags a width query that drifts from the breakpoint" {
    const gpa = std.testing.allocator;
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |item| gpa.free(item);
        violations.deinit(gpa);
    }
    const code =
        \\@media (max-width: 820px) { a { top: 0 } }
        \\@media (min-width:
        \\    821px) { a { top: 0 } }
        \\@container (max-width:   820px) { a { top: 0 } }
        \\@media (min-width: 521px) and (max-width: 820px) { a { top: 0 } }
        \\@media (max-width: 520px) { a { top: 0 } }
        \\@media (min-width: 900px) { a { top: 0 } }
        \\@media (max-width: 34rem) { a { top: 0 } }
        \\a { max-width: 821px }
        \\@media (max-width: 821px) { a { top: 0 } }
        \\@container (min-width: 822px) { a { top: 0 } }
        \\@media (min-width: 820px) { a { top: 0 } }
    ;
    try appendStrayWidthQueries(gpa, &violations, "x.css", code, 820);
    try std.testing.expectEqual(@as(usize, 3), violations.items.len);
    const flagged = [_][]const u8{ "`max-width: 821px` is within 10px", "`min-width: 822px` is within 10px", "`min-width: 820px` is within 10px" };
    for (flagged) |needle| {
        var seen = false;
        for (violations.items) |item| seen = seen or std.mem.find(u8, item, needle) != null;
        try std.testing.expect(seen);
    }
    try std.testing.expect(std.mem.find(u8, violations.items[0], "Use 820px to switch with the layout") != null);
}
