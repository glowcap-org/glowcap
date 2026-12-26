//! Data-driven ban engine for `source-check`: one table row per needle claim,
//! one runner that resolves scopes, caches file reads, and appends violations.
//! `tools/check/source_check.zig` runs `all` once per gate invocation. Checks
//! that need more than substring presence stay in the module that owns their
//! concern.

const std = @import("std");
const violation_log = @import("violation_log.zig");
const scope = @import("bans/scope.zig");

const appendViolation = violation_log.appendViolation;
pub const Where = scope.Where;
pub const collectFiles = scope.collectFiles;

/// One needle claim over a scope.
pub const Ban = struct {
    where: Where,
    kind: Kind,
    /// OR-set: `forbid` fires per present needle, `require` passes when any
    /// needle is present and names `needles[0]` when none is.
    needles: []const []const u8 = &.{},
    insensitive: bool = false,
    /// Forbid only when this substring is absent from the whole file.
    unless_contains: ?[]const u8 = null,
    on_missing: OnMissing = .violate,
    /// Tag for read-failure messages ("failed to read for {check} check").
    check: []const u8,
    why: []const u8,

    pub const Kind = enum { forbid, require, file_present };
    const OnMissing = enum { violate, skip };
};

const read_limit: std.Io.Limit = .limited(4 << 20);

/// A cached read outcome: contents on success, the error otherwise. A failed
/// read is reported at most once per `runBans` call, by the first row whose
/// `on_missing` is `.violate`.
const CacheEntry = struct {
    contents: ?[]const u8,
    err: anyerror = error.Unexpected,
    reported: bool = false,
};

/// Run every row, reading each scanned file at most once.
pub fn runBans(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    rows: []const Ban,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cache: std.StringHashMapUnmanaged(CacheEntry) = .empty;
    var tree_failures: std.StringHashMapUnmanaged(CacheEntry) = .empty;
    var tree_files: std.StringHashMapUnmanaged([]const []const u8) = .empty;

    for (rows) |row| {
        switch (row.where) {
            .file => |path| try applyRowToFile(io, gpa, arena, root, &cache, violations, row, path),
            .files => |paths| for (paths) |path| {
                try applyRowToFile(io, gpa, arena, root, &cache, violations, row, path);
            },
            .tree => |tree| {
                var paths: std.ArrayList([]const u8) = .empty;
                defer paths.deinit(arena);
                scope.collectRowFiles(io, arena, root, tree, &tree_files, &paths) catch |err| {
                    const gop = try tree_failures.getOrPut(arena, tree.dir);
                    if (!gop.found_existing) gop.value_ptr.* = .{ .contents = null, .err = err };
                    if (row.on_missing == .violate and !gop.value_ptr.reported) {
                        gop.value_ptr.reported = true;
                        try appendViolation(gpa, violations, "{s}: failed to open for {s} check with {s}", .{
                            tree.dir, row.check, @errorName(gop.value_ptr.err),
                        });
                    }
                    continue;
                };
                for (paths.items) |path| {
                    try applyRowToFile(io, gpa, arena, root, &cache, violations, row, path);
                }
            },
        }
    }
}

fn applyRowToFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: std.Io.Dir,
    cache: *std.StringHashMapUnmanaged(CacheEntry),
    violations: *std.ArrayList([]const u8),
    row: Ban,
    path: []const u8,
) !void {
    switch (row.kind) {
        .file_present => {
            root.access(io, path, .{}) catch {
                try appendViolation(gpa, violations, "{s}: file must exist — {s}", .{ path, row.why });
            };
            return;
        },
        .forbid, .require => {},
    }

    const gop = try cache.getOrPut(arena, path);
    if (!gop.found_existing) {
        if (root.readFileAlloc(io, path, arena, read_limit)) |contents| {
            gop.value_ptr.* = .{ .contents = contents };
        } else |err| {
            gop.value_ptr.* = .{ .contents = null, .err = err };
        }
    }
    const contents = gop.value_ptr.contents orelse {
        if (row.on_missing == .violate and !gop.value_ptr.reported) {
            gop.value_ptr.reported = true;
            try appendViolation(gpa, violations, "{s}: failed to read for {s} check with {s}", .{
                path, row.check, @errorName(gop.value_ptr.err),
            });
        }
        return;
    };

    switch (row.kind) {
        .forbid => {
            if (row.unless_contains) |guard| {
                if (std.mem.find(u8, contents, guard) != null) return;
            }
            for (row.needles) |needle| {
                if (contains(contents, needle, row.insensitive)) {
                    try appendViolation(gpa, violations, "{s}: contains `{s}` — {s}", .{ path, needle, row.why });
                }
            }
        },
        .require => {
            for (row.needles) |needle| {
                if (contains(contents, needle, row.insensitive)) return;
            }
            try appendViolation(gpa, violations, "{s}: missing `{s}` — {s}", .{ path, row.needles[0], row.why });
        },
        .file_present => unreachable,
    }
}

fn contains(haystack: []const u8, needle: []const u8, insensitive: bool) bool {
    if (insensitive) return std.ascii.findIgnoreCasePos(haystack, 0, needle) != null;
    return std.mem.find(u8, haystack, needle) != null;
}

// ─── Migrated tables ────────────────────────────────────────────────────────

/// A human-doc-voice scope: one `Where` plus how the arrow check and the
/// `.agents/` link ban treat it. The phrase rows below and the bespoke
/// `banConnectiveArrowOutsideFences` walk in `source_check.zig` both drive off
/// this one list, so the scopes exist once.
const HumanDocScope = struct {
    where: Where,
    on_missing: Ban.OnMissing = .violate,
    /// `CONTRIBUTING.md` and `.devcontainer/README.md` are contributor /
    /// operator routers: phrase bans apply, `.agents/` links are allowed.
    ban_agents_links: bool = true,
};

pub const human_doc_voice_scopes = [_]HumanDocScope{
    .{
        .where = .{ .files = &.{
            "README.md",
            "SECURITY.md",
            "bindings/README.md",
            "bindings/DEVELOPING.md",
            "bindings/PACKAGING.md",
            "bindings/rust/README.md",
            "bindings/ts/README.md",
            "bindings/python/README.md",
            "bindings/racket/README.md",
            "examples/README.md",
            "apps/README.md",
            "apps/rooms/README.md",
            "ui/README.md",
        } },
    },
    .{ .where = .{ .file = "CONTRIBUTING.md" }, .ban_agents_links = false },
    .{ .where = .{ .file = ".devcontainer/README.md" }, .ban_agents_links = false },
    .{ .where = .{ .tree = .{ .dir = "docs", .suffixes = &.{".md"}, .recursive = false } } },
    .{ .where = .{ .tree = .{ .dir = "docs/protocol-diagrams", .suffixes = &.{".md"} } } },
    .{ .where = .{ .tree = .{ .dir = "site/content", .suffixes = &.{".smd"} } } },
};

const transport = @import("bans/transport.zig");
const prose = @import("bans/prose.zig");
const layers = @import("bans/layers.zig");
const authority = @import("bans/authority.zig");
const surfaces = @import("bans/surfaces.zig");
const ts_double_cast = @import("bans/ts_double_cast.zig");
const ts_thrown_text = @import("bans/ts_thrown_text.zig");
const rooms = @import("bans/rooms.zig");
const entropy = @import("bans/entropy.zig");
const zig_deprecations = @import("bans/zig_deprecations.zig");

const deno_dependency_reproducibility = [_]Ban{
    .{
        .where = .{ .files = &.{
            "deno.lock",
            "bindings/ts/deno.lock",
            "apps/ocapnviz/deno.lock",
            "apps/rooms/deno.lock",
        } },
        .kind = .file_present,
        .check = "Deno dependency locks",
        .why = "the checked TypeScript graphs and Rooms production bundle use committed transitive dependency locks",
    },
    .{
        .where = .{ .files = &.{
            "deno.json",
            "bindings/ts/deno.json",
            "apps/ocapnviz/deno.json",
            "apps/rooms/deno.json",
        } },
        .kind = .require,
        .needles = &.{"\"frozen\": true"},
        .check = "Deno dependency locks",
        .why = "a committed lock is evidence only when ordinary checks refuse to rewrite it",
    },
};

const rust_sidecar_ffi_safety = [_]Ban{
    .{
        .where = .{ .tree = .{
            .dir = "transports",
            .suffixes = &.{".rs"},
        } },
        .kind = .forbid,
        .needles = &.{"pub extern \"C\" fn"},
        .check = "Rust sidecar FFI safety",
        .why = "a sidecar export crosses caller-owned raw pointers or handles, so its Rust signature must state the unsafe calling contract",
    },
    .{
        .where = .{ .tree = .{
            .dir = "transports",
            .suffixes = &.{".rs"},
            .exclude = &.{"transports/ffi_handles.rs"},
        } },
        .kind = .forbid,
        .needles = &.{ "from_raw_parts", "copy_nonoverlapping" },
        .check = "Rust sidecar caller buffers",
        .why = "a caller's `ptr + len` becomes a slice only through `caller_slice` and `caller_out` in `transports/ffi_handles.rs`, which refuse a null pointer and a byte size past `isize::MAX`",
    },
};

pub const all: []const Ban =
    ts_double_cast.rows ++
    ts_thrown_text.rows ++
    rooms.rows ++
    deno_dependency_reproducibility ++
    rust_sidecar_ffi_safety ++
    transport.transport_vocabulary ++
    prose.prerelease_prose ++
    prose.human_doc_voice ++
    prose.inbound_vocabulary ++
    prose.diagram_wire_vocabulary ++
    prose.landing_provenance ++
    layers.clock_seam ++
    layers.actors_layer_purity ++
    entropy.rows ++
    zig_deprecations.rows ++
    layers.goblins_runtime_portability ++
    layers.rooms_lib_layer ++
    layers.signature_arm_reads ++
    transport.transport_provider_architecture ++
    surfaces.deferral_markers ++
    surfaces.test_only_surface ++
    surfaces.rooms_env_namespace ++
    authority.callback_latch_owner ++
    authority.session_end_owner ++
    authority.id_issuer_owner ++
    authority.io_threads_owner ++
    authority.vow_row_retirement ++
    authority.c_abi_policy_projection ++
    authority.locator_sturdyref_split;

// ─── Tests ──────────────────────────────────────────────────────────────────

const TestRun = struct {
    tmp: std.testing.TmpDir,
    violations: std.ArrayList([]const u8),

    fn init() !TestRun {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const io = std.testing.io;
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello WORLD\nfoo\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "clean prose\n" });
        try tmp.dir.createDirPath(io, "sub");
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/c.md", .data = "a needle here\n" });
        return .{ .tmp = tmp, .violations = .empty };
    }

    fn deinit(self: *TestRun) void {
        for (self.violations.items) |msg| std.testing.allocator.free(msg);
        self.violations.deinit(std.testing.allocator);
        self.tmp.cleanup();
    }

    fn run(self: *TestRun, rows: []const Ban) !void {
        try runBans(std.testing.io, std.testing.allocator, self.tmp.dir, &self.violations, rows);
    }

    fn expectMessages(self: *TestRun, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.violations.items.len);
        for (expected, self.violations.items) |want, got| {
            try std.testing.expectEqualStrings(want, got);
        }
    }
};

test "bans: forbid fires on a present needle and stays quiet on an absent one" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"hello"}, .check = "t", .why = "no greetings" },
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"absent"}, .check = "t", .why = "unused" },
    });
    try t.expectMessages(&.{"a.txt: contains `hello` — no greetings"});
}

test "bans: require passes on a present needle and names needle0 on a miss" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .require, .needles = &.{"foo"}, .check = "t", .why = "keep foo" },
        .{ .where = .{ .file = "a.txt" }, .kind = .require, .needles = &.{ "bar", "baz" }, .check = "t", .why = "needs bar" },
    });
    try t.expectMessages(&.{"a.txt: missing `bar` — needs bar"});
}

test "bans: OR-needles — forbid names each present needle; require passes on any" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{ "nope", "WORLD", "foo" }, .check = "t", .why = "w" },
        .{ .where = .{ .file = "a.txt" }, .kind = .require, .needles = &.{ "nope", "foo" }, .check = "t", .why = "unused" },
    });
    try t.expectMessages(&.{
        "a.txt: contains `WORLD` — w",
        "a.txt: contains `foo` — w",
    });
}

test "bans: unless_contains suppresses the forbid when the guard is present" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"hello"}, .unless_contains = "foo", .check = "t", .why = "unused" },
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"hello"}, .unless_contains = "zzz", .check = "t", .why = "guard absent" },
    });
    try t.expectMessages(&.{"a.txt: contains `hello` — guard absent"});
}

test "bans: insensitive matches across case; sensitive does not" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"world"}, .insensitive = true, .check = "t", .why = "ci" },
        .{ .where = .{ .file = "a.txt" }, .kind = .forbid, .needles = &.{"world"}, .check = "t", .why = "unused" },
    });
    try t.expectMessages(&.{"a.txt: contains `world` — ci"});
}

test "bans: on_missing violates once per file or skips silently" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "missing.txt" }, .kind = .forbid, .needles = &.{"x"}, .on_missing = .skip, .check = "t", .why = "unused" },
        .{ .where = .{ .file = "missing.txt" }, .kind = .forbid, .needles = &.{"x"}, .check = "tag", .why = "unused" },
        .{ .where = .{ .file = "missing.txt" }, .kind = .require, .needles = &.{"x"}, .check = "tag2", .why = "unused" },
    });
    try t.expectMessages(&.{"missing.txt: failed to read for tag check with FileNotFound"});
}

test "bans: a session's end has one writer for each half of its record" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    for ([_][3][]const u8{
        .{ "src/driver/core/host", "src/driver/core/host/pump.zig", "session.flow.ended = .finished;\n" },
        .{ "src/driver/core/host/session", "src/driver/core/host/session/ended.zig", "session.flow.ended = how; peer.recordSessionEnd(err);\n" },
        .{ "src/driver/core", "src/driver/core/served.zig", "peer.recordSessionEnd(err);\n" },
        .{ "src/ocapn/engine/peer", "src/ocapn/engine/peer/session.zig", "abort.ended_session = true;\n" },
        .{ "src/ocapn/engine/peer", "src/ocapn/engine/peer/failures.zig", "abort.ended_session = true;\n" },
    }) |plant| {
        try t.tmp.dir.createDirPath(io, plant[0]);
        try t.tmp.dir.writeFile(io, .{ .sub_path = plant[1], .data = plant[2] });
    }
    try t.run(authority.session_end_owner);
    // A tree row reports in the order its directory walk met the files.
    std.mem.sort([]const u8, t.violations.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const how = "record how a session ended through ended.mark so every reader asks ended.is, which a failure overrides";
    const why = "end a session for a failure through Peer.failClosed or ended.fail, the two owners of the recorded end";
    try t.expectMessages(&.{
        "src/driver/core/host/pump.zig: contains `flow.ended = ` — " ++ how,
        "src/driver/core/served.zig: contains `recordSessionEnd(` — " ++ why,
        "src/ocapn/engine/peer/session.zig: contains `ended_session = ` — " ++ why,
    });
}

test "bans: one constructor starts a C ABI handle's I/O backend" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "src/c_abi/shared");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "src/c_abi/shared/io_threads.zig",
        .data = "var threaded: std.Io.Threaded = .init(gpa, .{});\n",
    });
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "src/c_abi/shared/other.zig",
        .data = "payload.threaded = std.Io.Threaded.init(gpa, .{});\n",
    });
    try t.run(authority.io_threads_owner);
    try t.expectMessages(&.{
        "src/c_abi/shared/other.zig: contains `Threaded.init(` — start a C ABI handle's I/O backend through c_abi_shared.io_threads.init, the one constructor whose release leaves process signal handlers installed",
    });
}

test "bans: one TypeScript module turns a thrown value into text" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "bindings/ts/runtime");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "bindings/ts/runtime/thrown.ts", .data = "return String(error);\n" });
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "bindings/ts/runtime/trampoline.ts",
        .data = "return turnBreak(turn, err instanceof Error ? err.message : String(err));\n",
    });
    try t.run(ts_thrown_text.rows);
    const why = "format a caught value through thrownMessage, thrownText, or describeThrown in runtime/thrown.ts, which cannot throw again";
    try t.expectMessages(&.{
        "bindings/ts/runtime/trampoline.ts: contains `.message : String(` — " ++ why,
        "bindings/ts/runtime/trampoline.ts: contains `String(err)` — " ++ why,
    });
}

test "bans: an attached Rooms controller cannot absorb browser authority" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "apps/rooms/web/ui/session/managed");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/web/ui/session/managed/controller.ts",
        .data = "export function attachedSession(browser: RoomsBrowserController) { return { ...browser }; }\n",
    });
    try t.run(&rooms.attached_session_authority);
    try t.expectMessages(&.{
        "apps/rooms/web/ui/session/managed/controller.ts: contains `...browser` — an attached session may call its explicit browser dependencies, never absorb browser or local-session authority",
    });
}

test "bans: WebRTC listener failures cannot fall back to console-only reporting" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "apps/rooms/rust/browser/src/attached/managed");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/rust/browser/src/attached/managed/signaling.rs",
        .data = "web_sys::console::error_1(&error.into());\n",
    });
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/rust/browser/src/attached/managed/inbox.rs",
        .data = "trouble.report(source, reason);\n",
    });
    try t.run(&rooms.browser_trouble_reporting);
    try t.expectMessages(&.{
        "apps/rooms/rust/browser/src/attached/managed/signaling.rs: contains `web_sys::console::error_1` — WebRTC listener failures enter the page trouble journal through the application-owned reporter",
    });
}

test "bans: a Rooms page reloads, and a proof spawns, through the one owner" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "apps/rooms/web/ui/settings");
    try t.tmp.dir.createDirPath(io, "apps/rooms/test/support");
    for ([_][2][]const u8{
        .{ "apps/rooms/web/ui/page_base.ts", "export const reloadPage = () => location.reload();\n" },
        .{ "apps/rooms/web/ui/settings/ServerCard.tsx", "location.reload();\n" },
        .{ "apps/rooms/test/support/children.ts", "const env = { ...Deno.env.toObject() };\n" },
        .{ "apps/rooms/test/page_proof.ts", "spawn({ env: Deno.env.toObject() });\n" },
    }) |file| try t.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    try t.run(&(rooms.page_reloads ++ rooms.proof_child_environment));
    try t.expectMessages(&.{
        "apps/rooms/web/ui/settings/ServerCard.tsx: contains `location.reload(` — " ++ rooms.page_reloads[0].why,
        "apps/rooms/test/page_proof.ts: contains `Deno.env.toObject()` — " ++ rooms.proof_child_environment[0].why,
    });
}

test "bans: Rooms runtime cannot restore the text catch-all" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "apps/rooms/rust/runtime/src/session/managed");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/rust/runtime/src/session/managed/error.rs",
        .data = "enum Error { Runtime(String) }\nfn map(e: String) { Error::runtime(e); }\n",
    });
    try t.tmp.dir.createDirPath(io, "apps/rooms/rust/runtime/src/session/managed/commands");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/rust/runtime/src/session/managed/commands/mod.rs",
        .data = "done: watch::Receiver<Option<Result<(), String>>>,\n",
    });
    try t.tmp.dir.createDirPath(io, "apps/rooms/rust/runtime/src/session/managed/grants");
    try t.tmp.dir.writeFile(io, .{
        .sub_path = "apps/rooms/rust/runtime/src/session/managed/grants/commands.rs",
        .data = "done: watch::Sender<Option<Result<(), String>>>,\n",
    });
    try t.run(&rooms.runtime_error_vocabulary);
    try std.testing.expectEqual(@as(usize, 4), t.violations.items.len);
    for ([_][]const u8{ "Runtime(String)", "Error::runtime", "watch::Receiver", "watch::Sender" }) |needle| {
        var found = false;
        for (t.violations.items) |message| found = found or std.mem.find(u8, message, needle) != null;
        try std.testing.expect(found);
    }
}

test "bans: file_present checks existence without reading" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .file = "a.txt" }, .kind = .file_present, .check = "t", .why = "unused" },
        .{ .where = .{ .file = "missing.txt" }, .kind = .file_present, .check = "t", .why = "must land" },
    });
    try t.expectMessages(&.{
        "missing.txt: file must exist — must land",
    });
}

test "bans: files scope scans every listed file" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{ .where = .{ .files = &.{ "a.txt", "b.md" } }, .kind = .forbid, .needles = &.{"clean"}, .check = "t", .why = "w" },
    });
    try t.expectMessages(&.{"b.md: contains `clean` — w"});
}

test "bans: tree scope honors suffixes, recursion, and exclude" {
    var t = try TestRun.init();
    defer t.deinit();
    // Recursive .md tree reaches sub/c.md; a.txt is filtered by suffix.
    try t.run(&.{
        .{
            .where = .{ .tree = .{ .dir = ".", .suffixes = &.{".md"} } },
            .kind = .forbid,
            .needles = &.{"needle"},
            .check = "t",
            .why = "deep",
        },
    });
    try t.expectMessages(&.{"./sub/c.md: contains `needle` — deep"});

    // Shallow tree never reaches sub/; exclude drops an exact path.
    var shallow = try TestRun.init();
    defer shallow.deinit();
    try shallow.run(&.{
        .{
            .where = .{ .tree = .{ .dir = ".", .suffixes = &.{".md"}, .recursive = false } },
            .kind = .forbid,
            .needles = &.{"needle"},
            .check = "t",
            .why = "unused",
        },
        .{
            .where = .{ .tree = .{ .dir = ".", .suffixes = &.{".md"}, .exclude = &.{"./sub/c.md"} } },
            .kind = .forbid,
            .needles = &.{"needle"},
            .check = "t",
            .why = "unused",
        },
    });
    try shallow.expectMessages(&.{});
}

test "bans: recursive scopes do not enter generated dependency trees" {
    var t = try TestRun.init();
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "target/deep");
    try t.tmp.dir.createDirPath(io, "node_modules/deep");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "target/deep/generated.ts", .data = "needle\n" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "node_modules/deep/vendor.ts", .data = "needle\n" });
    try t.run(&.{.{
        .where = .{ .tree = .{ .dir = ".", .suffixes = &.{".ts"} } },
        .kind = .forbid,
        .needles = &.{"needle"},
        .check = "generated traversal",
        .why = "generated trees are outside source authority",
    }});
    try t.expectMessages(&.{});
}

test "bans: repeated missing tree rows report one stable open failure" {
    var t = try TestRun.init();
    defer t.deinit();
    try t.run(&.{
        .{
            .where = .{ .tree = .{ .dir = "missing", .suffixes = &.{".zig"} } },
            .kind = .forbid,
            .needles = &.{"first"},
            .check = "first missing tree",
            .why = "fixture",
        },
        .{
            .where = .{ .tree = .{ .dir = "missing", .suffixes = &.{".zig"} } },
            .kind = .forbid,
            .needles = &.{"second"},
            .check = "second missing tree",
            .why = "fixture",
        },
    });
    try std.testing.expectEqual(@as(usize, 1), t.violations.items.len);
    try std.testing.expect(std.mem.find(u8, t.violations.items[0], "failed to open for first missing tree") != null);
}
