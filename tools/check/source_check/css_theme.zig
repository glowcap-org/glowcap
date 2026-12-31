//! The default dark theme of the surfaces that share `ui/`: the page draws it
//! unless a reader asked for light, each surface carries only the dark arm it
//! needs, and the desktop's own setting never picks the theme.

const std = @import("std");
const violation_log = @import("violation_log.zig");

const appendViolation = violation_log.appendViolation;

/// Where a marker sits relative to the declarations it introduces.
const BlockOf = enum {
    /// The marker is part of a selector, so that selector's own block holds the
    /// declarations: `[data-theme="dark"] { … }`.
    rule,
    /// The marker is part of an at-rule's prelude, so the declarations are in
    /// the rule nested inside it: `@media (…) { html { … } }`.
    at_rule,
};

/// The declaration block a marker at `from` introduces, balanced, or null if
/// the stylesheet does not have the shape the caller expects.
///
/// Braces inside comments and quoted strings are skipped, so a `content: "{"`
/// or a commented-out rule cannot shift the count.
fn declarationBlock(css: []const u8, from: usize, of: BlockOf) ?[]const u8 {
    const wanted: usize = switch (of) {
        .rule => 1,
        .at_rule => 2,
    };
    var scan: Scanner = .{ .css = css, .i = from };
    var seen: usize = 0;
    while (scan.next()) |i| {
        if (css[i] != '{') continue;
        seen += 1;
        if (seen < wanted) continue;
        var depth: usize = 1;
        var inner: Scanner = .{ .css = css, .i = i + 1 };
        while (inner.next()) |j| {
            if (css[j] == '{') depth += 1;
            if (css[j] == '}') {
                depth -= 1;
                if (depth == 0) return css[i + 1 .. j];
            }
        }
        return null;
    }
    return null;
}

/// Walks CSS one byte at a time, yielding only the indices that are code:
/// `/* … */` comments and quoted strings are stepped over whole.
const Scanner = struct {
    css: []const u8,
    i: usize,

    fn next(self: *Scanner) ?usize {
        while (self.i < self.css.len) {
            const c = self.css[self.i];
            if (c == '/' and self.i + 1 < self.css.len and self.css[self.i + 1] == '*') {
                const end = std.mem.findPos(u8, self.css, self.i + 2, "*/") orelse {
                    self.i = self.css.len;
                    return null;
                };
                self.i = end + 2;
                continue;
            }
            if (c == '"' or c == '\'') {
                self.i += 1;
                while (self.i < self.css.len and self.css[self.i] != c) {
                    // A backslash escapes the next byte, including the quote.
                    self.i += if (self.css[self.i] == '\\') @as(usize, 2) else 1;
                }
                self.i += 1;
                continue;
            }
            const at = self.i;
            self.i += 1;
            return at;
        }
        return null;
    }
};

/// Syrup is the default face, so the dark theme is reachable by a root nobody
/// has stamped and `data-theme="light"` is the only thing that turns it off.
/// One selector says exactly that, and this holds each surface to it: a dark
/// arm must be `:not([data-theme="light"])`, and no surface may hang theme
/// tokens off `prefers-color-scheme` instead, which would hand the decision
/// back to the desktop the default was chosen over.
///
/// Most of the palette folded onto `light-dark()`, which needs no arm of its
/// own. What remains is the diagram tints: they have no light value at all,
/// because each SVG names them as `var(--dia-…, #literal)` and several distinct
/// pale tints share one token.
///
/// The expectation is per surface and is checked both ways, so a file that
/// folds its last unfolded token fails here rather than quietly becoming a
/// check that cannot fail.
const UiSurface = struct { css: []const u8, dark: DarkArm };

/// What a surface's own dark arm holds.
const DarkArm = enum {
    /// No arm. The page loads `ui/tokens.css`, whose arm covers it.
    shared,
    /// The `color-scheme` alone, for a palette written with `light-dark()`.
    scheme,
    /// Dark tokens of the surface's own.
    tokens,
};

pub const surfaces = [_]UiSurface{
    .{ .css = "ui/tokens.css", .dark = .scheme },
    .{ .css = "site/assets/style.css", .dark = .tokens },
    .{ .css = "apps/rooms/web/ui/styles/page.css", .dark = .shared },
};

pub fn checkUiThemeParity(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    for (surfaces) |surface| {
        const path = surface.css;
        const css = root.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}: failed to read with {s}", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(css);

        const arm = std.mem.find(u8, css, ":not([data-theme=\"light\"])");
        if (surface.dark == .shared) {
            if (arm != null) {
                try appendViolation(gpa, violations, "{s}: repeats the default dark arm that ui/tokens.css gives it", .{path});
            }
        } else {
            const attr_at = arm orelse {
                try appendViolation(gpa, violations, "{s}: has no `:not([data-theme=\"light\"])` arm, so a reader who never touches the toggle never gets the default theme", .{path});
                continue;
            };
            const attr_body = declarationBlock(css, attr_at, .rule) orelse {
                try appendViolation(gpa, violations, "{s}: could not read the default dark block", .{path});
                continue;
            };

            var attr_decls = std.StringHashMap([]const u8).init(gpa);
            defer attr_decls.deinit();
            try collectDecls(attr_body, &attr_decls);

            // The expectation, checked both ways.
            const declares = attr_decls.count() != 0;
            if (surface.dark == .tokens and !declares) {
                try appendViolation(gpa, violations, "{s}: is listed as carrying its own dark tokens but declares none in the default arm, so this check cannot fail; fold it or update the surface table", .{path});
                continue;
            }
            if (surface.dark == .scheme and declares) {
                try appendViolation(gpa, violations, "{s}: folded onto `light-dark()` but still declares a token in the dark arm; fold it too, or mark the surface as carrying its own", .{path});
            }
        }

        // The desktop does not decide the theme, so nothing about the theme
        // may hang off it. A media query is still fine for anything else.
        var media_at = std.mem.find(u8, css, "prefers-color-scheme: dark");
        while (media_at) |at| {
            const media_body = declarationBlock(css, at, .at_rule) orelse {
                try appendViolation(gpa, violations, "{s}: could not read a dark media-query block", .{path});
                break;
            };
            if (std.mem.find(u8, media_body, "color-scheme:") != null or
                std.mem.find(u8, media_body, "data-theme") != null)
            {
                try appendViolation(gpa, violations, "{s}: sets the theme from `prefers-color-scheme`, which the default face replaced; put it under `:not([data-theme=\"light\"])`", .{path});
            }
            const next = at + "prefers-color-scheme: dark".len;
            media_at = if (next < css.len) blk: {
                const rest = std.mem.find(u8, css[next..], "prefers-color-scheme: dark") orelse break :blk null;
                break :blk next + rest;
            } else null;
        }
    }
}

fn collectDecls(body: []const u8, out: *std.StringHashMap([]const u8)) !void {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "--")) continue;
        const colon = std.mem.findScalar(u8, trimmed, ':') orelse continue;
        const name = trimmed[0..colon];
        var value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
        if (std.mem.endsWith(u8, value, ";")) value = value[0 .. value.len - 1];
        try out.put(name, std.mem.trim(u8, value, " \t"));
    }
}
