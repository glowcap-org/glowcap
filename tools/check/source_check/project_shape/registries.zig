//! Registered inventories: the oracle corpus, the protocol cheatsheet's
//! wire tokens, Zig sources, generated-state ignores, and the repository URL.

const std = @import("std");
const violation_log = @import("../violation_log.zig");

const appendViolation = violation_log.appendViolation;

/// The Syrup byte corpus is the oracle the codec is checked against, and
/// `test/oracle/protocol_oracle.zig` is its registry. A `.bin` dropped into
/// `test/oracle/corpus/` without a `fixture("…")` row is embedded
/// nowhere and pressures nothing, silently. Forward: every registered name
/// has its file on disk (a clearer failure than the `@embedFile` compile
/// error). Reverse: every `.bin` on disk has a registry row.
pub fn checkOracleCorpusRegistry(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const registry_path = "test/oracle/protocol_oracle.zig";
    const corpus_path = "test/oracle/corpus";

    const registry_src = root.readFileAlloc(io, registry_path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read for fixture-registry check with {s}", .{ registry_path, @errorName(err) });
        return;
    };
    defer gpa.free(registry_src);

    // Registered names: every `fixture("<name>")` call in the registry array.
    var registered = std.StringHashMap(void).init(gpa);
    defer registered.deinit();
    var rest = registry_src;
    while (std.mem.find(u8, rest, "fixture(\"")) |start| {
        const after = rest[start + "fixture(\"".len ..];
        const end = std.mem.findScalar(u8, after, '"') orelse break;
        try registered.put(after[0..end], {});
        rest = after[end..];
    }

    var corpus = root.openDir(io, corpus_path, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to open for fixture-registry check with {s}", .{ corpus_path, @errorName(err) });
        return;
    };
    defer corpus.close(io);

    // Reverse: every fixture on disk is registered.
    var on_disk = std.StringHashMap(void).init(gpa);
    defer on_disk.deinit();
    var names_arena = std.heap.ArenaAllocator.init(gpa);
    defer names_arena.deinit();
    var it = corpus.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".bin")) continue;
        try on_disk.put(try names_arena.allocator().dupe(u8, entry.name), {});
        if (!registered.contains(entry.name)) {
            try appendViolation(gpa, violations, "{s}/{s}: fixture is not registered in {s}; it is embedded nowhere and pressures nothing", .{ corpus_path, entry.name, registry_path });
        }
    }

    // Forward: every registered name resolves to a fixture on disk.
    var names = registered.keyIterator();
    while (names.next()) |name| {
        if (!on_disk.contains(name.*)) {
            try appendViolation(gpa, violations, "{s}: registers fixture `{s}` but {s}/{s} does not exist", .{ registry_path, name.*, corpus_path, name.* });
        }
    }
}

/// The site's protocol cheatsheet (`site/content/protocol.smd`) is a static
/// doc: it names every wire label glowcap speaks: the `op:` messages, the
/// `desc:` reference descriptors, and the `ocapn-` locator records that address a
/// peer. The Syrup codec is the authority for that vocabulary, because OCapN settles the
/// wire as Syrup, so every such record label appears there as a string literal.
/// This check pins the page to the codec both ways: a label documented on the page
/// that the codec does not speak is a stale or invented claim, and a label the
/// codec speaks that the page omits is an undocumented part of the surface. Either
/// fails the gate, so the cheatsheet cannot drift from the protocol it describes.
pub fn checkProtocolCheatsheet(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const page_path = "site/content/protocol.smd";
    const codec_dir_path = "src/ocapn/codec/syrup";

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Authority: every quoted `op:`/`desc:` literal the Syrup codec reads or writes.
    var known = std.StringHashMap(void).init(gpa);
    defer known.deinit();

    var codec_dir = root.openDir(io, codec_dir_path, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to open for protocol-cheatsheet check with {s}", .{ codec_dir_path, @errorName(err) });
        return;
    };
    defer codec_dir.close(io);

    var walker = try codec_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const src = codec_dir.readFileAlloc(io, entry.path, gpa, .limited(1 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}/{s}: failed to read for protocol-cheatsheet check with {s}", .{ codec_dir_path, entry.path, @errorName(err) });
            continue;
        };
        defer gpa.free(src);
        try collectWireTokens(arena, &known, src, true);
    }

    if (known.count() == 0) {
        try appendViolation(gpa, violations, "{s}: found no wire tokens; protocol-cheatsheet check cannot anchor to the codec", .{codec_dir_path});
        return;
    }

    // The page must present exactly that set: no invented token, none missing.
    const page = root.readFileAlloc(io, page_path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read for protocol-cheatsheet check with {s}", .{ page_path, @errorName(err) });
        return;
    };
    defer gpa.free(page);

    var on_page = std.StringHashMap(void).init(gpa);
    defer on_page.deinit();
    try collectWireTokens(arena, &on_page, page, false);

    var page_it = on_page.keyIterator();
    while (page_it.next()) |tok| {
        if (!known.contains(tok.*)) {
            try appendViolation(gpa, violations, "{s}: documents wire token `{s}` that the Syrup codec ({s}) does not speak", .{ page_path, tok.*, codec_dir_path });
        }
    }
    var known_it = known.keyIterator();
    while (known_it.next()) |tok| {
        if (!on_page.contains(tok.*)) {
            try appendViolation(gpa, violations, "{s}: Syrup codec speaks `{s}` but the cheatsheet does not list it", .{ page_path, tok.* });
        }
    }
}

/// Collect `op:<body>` / `desc:<body>` / `ocapn-<body>` tokens from `text` into
/// `out` (deduped, arena-owned). When `quoted_only` is set, the token must be a
/// string literal wrapped in double quotes, so codec source counts only real
/// wire labels, not tokens mentioned in comments. The cheatsheet carries its
/// tokens in Markdown backticks, so it scans unquoted. The `ocapn-` prefix matches
/// the location records (`ocapn-peer`, `ocapn-sturdyref`) and never the `ocapn://`
/// URI scheme, whose `:` is not a wire-token char.
fn collectWireTokens(
    arena: std.mem.Allocator,
    out: *std.StringHashMap(void),
    text: []const u8,
    quoted_only: bool,
) !void {
    const prefixes = [_][]const u8{ "op:", "desc:", "ocapn-" };
    for (prefixes) |prefix| {
        var i: usize = 0;
        while (std.mem.findPos(u8, text, i, prefix)) |pos| {
            var end = pos + prefix.len;
            while (end < text.len and isWireTokenChar(text[end])) end += 1;
            const has_body = end > pos + prefix.len;
            const quoted = pos > 0 and text[pos - 1] == '"' and end < text.len and text[end] == '"';
            if (has_body and (!quoted_only or quoted)) {
                try out.put(try arena.dupe(u8, text[pos..end]), {});
            }
            i = pos + prefix.len;
        }
    }
}

fn isWireTokenChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or c == '-';
}

/// Paths that must never be committed: build output, caches, and exports. This
/// table is the one list, and the cli rule's Generated State section names it.
/// `generatedStateHolding` answers from it for a check that must know whether
/// a path a source names is generated.
const generated_state = [_][]const u8{
    ".zig-cache/",
    "zig-out/",
    "zig-pkg/",
    ".serena/cache/",
    ".serena/logs/",
    ".serena/memories/",
    ".local/",
    "bindings/rust/target/",
    "bindings/rust/relay/target/",
    "apps/rooms/node_modules/",
    "bench/interface/target/",
    "site/assets/rooms/",
    "site/assets/ocapnviz/",
    "apps/ocapnviz/dist/",
};

/// The table entry a repository-relative path names or sits under, if any.
pub fn generatedStateHolding(path: []const u8) ?[]const u8 {
    for (generated_state) |entry| {
        if (std.mem.eql(u8, path, entry)) return entry;
        if (entry[entry.len - 1] != '/') continue;
        if (std.mem.startsWith(u8, path, entry)) return entry;
        if (std.mem.eql(u8, path, entry[0 .. entry.len - 1])) return entry;
    }
    return null;
}

/// Whether `name` is a table entry made of that one directory name, which
/// generated state is at any depth: a build in a nested package writes its own
/// `zig-out/`.
pub fn generatedStateNamedAnywhere(name: []const u8) bool {
    for (generated_state) |entry| {
        const bare = std.mem.trimEnd(u8, entry, "/");
        if (std.mem.findScalar(u8, bare, '/') == null and std.mem.eql(u8, bare, name)) return true;
    }
    return false;
}

test "a single-name entry is generated at any depth and a path entry is not" {
    try std.testing.expect(generatedStateNamedAnywhere("zig-out"));
    try std.testing.expect(generatedStateNamedAnywhere(".local"));
    try std.testing.expect(!generatedStateNamedAnywhere("node_modules"));
    try std.testing.expect(!generatedStateNamedAnywhere("rooms"));
    try std.testing.expect(!generatedStateNamedAnywhere("zig-out-notes"));
}

test "a path under a generated directory, and the directory itself, belong to its entry" {
    try std.testing.expectEqualStrings("apps/rooms/node_modules/", generatedStateHolding("apps/rooms/node_modules").?);
    try std.testing.expectEqualStrings("apps/rooms/node_modules/", generatedStateHolding("apps/rooms/node_modules/vite/package.json").?);
    try std.testing.expect(generatedStateHolding("apps/rooms/node_modules_kept") == null);
    try std.testing.expect(generatedStateHolding("apps/rooms/deno.json") == null);
    try std.testing.expect(generatedStateHolding("bindings/rust/Cargo.lock") == null);
}

// Zig package caches under `site/zig-pkg/` and `tools/consumer/zig-pkg/`
// are generated and never formatted. Name the authored files and
// directories instead of their parents.
pub const zig_paths = [_][]const u8{
    "build.zig",
    "build.zig.zon",
    "src",
    "test",
    "bindings/ffi_omissions",
    "tools/ab",
    "tools/build",
    "tools/check",
    "tools/consumer/build.zig",
    "tools/consumer/build.zig.zon",
    "tools/consumer/main.zig",
    "tools/consumer/optional.zig",
    "tools/fuzz",
    "tools/gen",
    "tools/interface",
    "tools/profile",
    "bench",
    "conformance",
    "interop",
    "examples",
    "site/examples",
    "site/build.zig",
    "site/build.zig.zon",
    "cli",
    "apps",
};

fn coveredByZigLint(path: []const u8) bool {
    for (zig_paths) |input| {
        if (!std.mem.startsWith(u8, path, input)) continue;
        if (path.len == input.len or path[input.len] == '/') return true;
    }
    return false;
}

test "the Zig inventory matches whole paths" {
    try std.testing.expect(coveredByZigLint("build.zig"));
    try std.testing.expect(coveredByZigLint("site/examples/dial/tcp.zig"));
    try std.testing.expect(!coveredByZigLint("site/examples-extra/tcp.zig"));
    try std.testing.expect(!coveredByZigLint("site/zig-pkg/example/build.zig"));
}

/// Read Git's inventory once for the checks that need tracked files.
pub fn checkTrackedFiles(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const tracked_files = try gitOutput(io, gpa, root, violations, &.{ "git", "ls-files", "-z" }, 0) orelse return;
    defer gpa.free(tracked_files);
    var files = std.mem.splitScalar(u8, tracked_files, 0);
    while (files.next()) |path| {
        if (!std.mem.endsWith(u8, path, ".zig") and !std.mem.endsWith(u8, path, ".zig.zon")) continue;
        if (!coveredByZigLint(path)) try appendViolation(gpa, violations, "{s}: outside Zig formatting and linting. Add its source path to zig_paths in project_shape/registries.zig", .{path});
    }
    try repositoryUrls(io, gpa, root, violations, tracked_files);
    try generatedStateIgnores(io, gpa, root, violations, tracked_files);
}

fn generatedStateIgnores(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    tracked_files: []const u8,
) !void {
    // `--no-index` asks about the rules alone, so a tracked entry still gets
    // its ignore answer. A directory entry is asked about as the directory,
    // because a rule that ignores only one file inside it leaves the rest
    // unignored. Exit 1 means no entry matched any rule.
    const check_ignore = [_][]const u8{ "git", "check-ignore", "--no-index", "-v", "--" } ++ generated_state;
    if (try gitOutput(io, gpa, root, violations, &check_ignore, 1)) |matches| {
        defer gpa.free(matches);
        try reportUnignored(gpa, violations, &generated_state, matches, tracked_files);
    }

    for (generated_state) |span| {
        const is_dir = std.mem.endsWith(u8, span, "/");
        var tracked_it = std.mem.splitScalar(u8, tracked_files, 0);
        while (tracked_it.next()) |tracked| {
            if (tracked.len == 0) continue;
            const hit = if (is_dir)
                std.mem.startsWith(u8, tracked, span)
            else
                std.mem.eql(u8, tracked, span);
            if (hit) {
                try appendViolation(gpa, violations, "generated-state entry `{s}` is tracked by git (`{s}`); untrack it, because an ignore rule alone cannot fix a committed path", .{ span, tracked });
                break;
            }
        }
    }
}

/// One read-only git command's output, owned by the caller. An exit code above
/// `highest_exit`, a signal, or a git that does not start is a violation that
/// quotes git's first line of complaint, and answers null.
fn gitOutput(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    argv: []const []const u8,
    highest_exit: u8,
) !?[]u8 {
    const verb = argv[1];
    const ran = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = root }, .stdout_limit = .limited(64 << 20) }) catch |err| {
        try appendViolation(gpa, violations, "git {s}: failed to run for tracked-file check with {s}", .{ verb, @errorName(err) });
        return null;
    };
    defer gpa.free(ran.stderr);
    errdefer gpa.free(ran.stdout);
    const exited = switch (ran.term) {
        .exited => |code| code,
        else => {
            try appendViolation(gpa, violations, "git {s}: terminated abnormally during tracked-file check", .{verb});
            gpa.free(ran.stdout);
            return null;
        },
    };
    if (exited > highest_exit) {
        var lines = std.mem.splitScalar(u8, ran.stderr, '\n');
        const said = if (ran.stderr.len == 0) "git said nothing" else lines.first();
        try appendViolation(gpa, violations, "git {s}: exited with code {d} during tracked-file check: {s}", .{ verb, exited, said });
        gpa.free(ran.stdout);
        return null;
    }
    return ran.stdout;
}

/// Reads `git check-ignore -v` lines (`<source>:<line>:<pattern>\t<path>`) and
/// reports each entry no committed rule ignores. The rule's file
/// must be one of `tracked`, the NUL-separated `git ls-files -z` list, so a
/// personal excludes file, the repository's private `info/exclude`, and an
/// ignore file a tool wrote into its own output directory do not count.
fn reportUnignored(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    entries: []const []const u8,
    matches: []const u8,
    tracked: []const u8,
) !void {
    for (entries) |entry| {
        var ignored = false;
        var lines = std.mem.splitScalar(u8, matches, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.findScalarLast(u8, line, '\t') orelse continue;
            if (!std.mem.eql(u8, line[tab + 1 ..], entry)) continue;
            var fields = std.mem.splitScalar(u8, line[0..tab], ':');
            const source = fields.first();
            _ = fields.next() orelse continue;
            const pattern = fields.rest();
            if (pattern.len == 0 or pattern[0] == '!') continue;
            var files = std.mem.splitScalar(u8, tracked, 0);
            while (files.next()) |file| {
                if (file.len != 0 and std.mem.eql(u8, file, source)) ignored = true;
            }
        }
        if (!ignored) {
            try appendViolation(gpa, violations, "generated-state entry `{s}` is not ignored by a committed .gitignore (`git check-ignore --no-index -v {s}` matched no such rule); add the rule", .{ entry, entry });
        }
    }
}

test "an entry no committed rule ignores is a violation" {
    const gpa = std.testing.allocator;
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |v| gpa.free(v);
        violations.deinit(gpa);
    }
    const entries = [_][]const u8{ "zig-out/", ".serena/cache/", "bindings/rust/target/" };
    const all =
        ".gitignore:2:zig-out/\tzig-out/\n" ++
        ".serena/.gitignore:2:/cache\t.serena/cache/\n" ++
        ".gitignore:26:bindings/rust/target/\tbindings/rust/target/\n";
    const tracked = "README.md\x00.gitignore\x00.serena/.gitignore\x00";
    try reportUnignored(gpa, &violations, &entries, all, tracked);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    try reportUnignored(gpa, &violations, &entries, ".gitignore:2:zig-out/\tzig-out/\n", tracked);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);
    try std.testing.expect(std.mem.find(u8, violations.items[0], "`.serena/cache/`") != null);
    try std.testing.expect(std.mem.find(u8, violations.items[1], "`bindings/rust/target/`") != null);
}

test "only a committed rule that ignores counts" {
    const gpa = std.testing.allocator;
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |v| gpa.free(v);
        violations.deinit(gpa);
    }
    const entries = [_][]const u8{"zig-out/"};
    const refused = [_][]const u8{
        "",
        ".gitignore:3:!zig-out/\tzig-out/\n",
        ".gitignore:2:zig-out/probe\tzig-out/probe\n",
        ".git/info/exclude:1:zig-out/\tzig-out/\n",
        "/home/someone/.config/git/ignore:4:zig-out/\tzig-out/\n",
        "/home/someone/.gitignore:4:zig-out/\tzig-out/\n",
        "zig-out/.gitignore:1:*\tzig-out/\n",
        ".gitignore:2:\tzig-out/\n",
        ":2:zig-out/\tzig-out/\n",
        ".gitignore:2:zig-out/\tzig-out/other\n",
        "::\tzig-out/\n",
    };
    const tracked = ".gitignore\x00bench/.gitignore\x00";
    for (refused, 1..) |matches, count| {
        try reportUnignored(gpa, &violations, &entries, matches, tracked);
        try std.testing.expectEqual(count, violations.items.len);
    }
    try reportUnignored(gpa, &violations, &entries, "bench/.gitignore:9:**/zig-out/\tzig-out/\n", tracked);
    try std.testing.expectEqual(refused.len, violations.items.len);
}

/// The one URL that names this repository. Everything that links to glowcap:
/// the fetch line, the issue tracker, a deep link into a source file, an OCI
/// image label, starts with this.
///
/// It is declared once because it is one fact written across dozens of files,
/// and because the project has already decided it may move again: glowcap is on
/// GitHub deliberately (see `PROVENANCE.md`), and whether it stays is open. A
/// move that lands in twenty-eight files and misses two leaves a reader
/// following a dead link on the page that argues the project is careful, which
/// is the worst possible place to be sloppy. Change this constant and the check
/// below names every straggler.
const repo_url = "https://github.com/glowcap-org/glowcap";

/// Forge-specific deep-link syntax, which does not survive a move. Forgejo and
/// Gitea spell a path into a branch `/src/branch/main/x`, and GitHub spells it
/// `/blob/main/x`. A URL carrying the wrong one resolves to nothing even when
/// the host is right, so the form is checked alongside the host rather than
/// left for a reader to discover.
const foreign_deep_link = "/src/branch/";

/// The declared host's own deep-link prefix, the form a link into a file takes.
const deep_link_prefix = "/blob/main/";

/// Where a URL stops inside prose: whitespace, Markdown and HTML punctuation.
fn isUrlTerminator(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '"', '\'', '<', '>', ')', ']', '`', '|' => true,
        else => false,
    };
}

/// Whether the slug at `hit` follows the declared host behind a path or query
/// delimiter: the form a page on another site takes when it names this
/// repository, such as a Scorecard viewer (`?uri=github.com/<slug>`) or badge
/// (`/projects/github.com/<slug>`). Such a URL points at the right place, and
/// a host that merely ends in the declared one (`evilgithub.com`) does not pass.
fn namesDeclaredHost(body: []const u8, hit: usize, host: []const u8) bool {
    if (hit < host.len + 1) return false;
    if (!std.mem.eql(u8, body[hit - host.len .. hit], host)) return false;
    return switch (body[hit - host.len - 1]) {
        '/', '=' => true,
        else => false,
    };
}

/// Gate that every link to this repository names the declared URL, in the
/// declared form.
///
/// Two failures this catches, both of which have a public cost. A half-landed
/// forge move: the tree says the project lives in one place and a straggler
/// points somewhere it has left. And a hand-typed variant (a different
/// owner spelling, an old host, a deep link in another forge's path syntax)
/// which no compiler sees because it is prose.
fn repositoryUrls(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
    tracked_files: []const u8,
) !void {
    // The repository's own name, without a host, is what a stray URL still has
    // to contain. Matching on it rather than on a host finds a link to any
    // forge, including one nobody has thought of.
    const slug = repo_url["https://".len..];
    const host = slug[0..std.mem.findScalar(u8, slug, '/').?];
    const bare = slug[host.len..];

    var tracked_it = std.mem.splitScalar(u8, tracked_files, 0);
    while (tracked_it.next()) |path| {
        if (path.len == 0) continue;
        // The upstream submodules carry their own projects' links, and this
        // file declares the constant it is checking.
        if (std.mem.startsWith(u8, path, "conformance/")) continue;
        if (std.mem.endsWith(u8, path, "project_shape.zig")) continue;

        const body = root.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch |err| {
            // Tolerant: overlay rows may name a directory symlink, and Git's
            // index still names a tracked file deliberately deleted in this
            // working tree. Neither has a body left for this content scan.
            if (err == error.IsDir or err == error.FileNotFound) continue;
            try appendViolation(gpa, violations, "{s}: cannot be read for the constant-parity check ({s})", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(body);

        var at: usize = 0;
        while (std.mem.findPos(u8, body, at, bare)) |hit| {
            at = hit + bare.len;
            // Walk back to the scheme so the whole URL can be judged, not the
            // slug that every candidate shares.
            const line_start = if (std.mem.findScalarLast(u8, body[0..hit], '\n')) |nl| nl + 1 else 0;
            const scheme = std.mem.findLast(u8, body[line_start..hit], "https://") orelse continue;
            const url_start = line_start + scheme;
            if (!std.mem.startsWith(u8, body[url_start..], repo_url)) {
                if (namesDeclaredHost(body, hit, host)) continue;
                const end = @min(url_start + repo_url.len + 16, body.len);
                try appendViolation(gpa, violations, "{s}: links to this repository as `{s}…`, but the declared URL is `{s}` (tools/check/source_check/project_shape.zig)", .{ path, body[url_start..end], repo_url });
                continue;
            }
            const rest = body[url_start + repo_url.len ..];
            if (std.mem.startsWith(u8, rest, foreign_deep_link)) {
                try appendViolation(gpa, violations, "{s}: deep link uses another forge's `{s}` path syntax, which resolves to nothing on the declared host", .{ path, foreign_deep_link });
                continue;
            }
            // A deep link names a file, and a rename makes it a 404 on a page
            // the public reads. The compiler never sees these, and neither
            // does the Markdown link checker, which only resolves relative
            // paths.
            if (std.mem.startsWith(u8, rest, deep_link_prefix)) {
                const tail = rest[deep_link_prefix.len..];
                var stop: usize = 0;
                while (stop < tail.len and !isUrlTerminator(tail[stop])) stop += 1;
                var target = std.mem.trimEnd(u8, tail[0..stop], ".,;:)");
                if (std.mem.findAny(u8, target, "?#")) |suffix| target = target[0..suffix];
                if (target.len == 0) continue;
                const clean = std.mem.trimEnd(u8, target, "/");
                if (clean.len == 0) continue;
                root.access(io, clean, .{}) catch {
                    try appendViolation(gpa, violations, "{s}: deep link names `{s}`, which is not in the repository — it would 404 for every reader", .{ path, clean });
                };
            }
        }
    }
}
