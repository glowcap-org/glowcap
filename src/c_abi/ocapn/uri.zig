//! The OCapN locator-to-URI grammar, in both directions, for C.
//!
//! This is the one C surface over `model.uri`: the `ocapn://<designator>.<transport>[/s/<swiss>][?hints]`
//! bootstrap form a peer or sturdyref address travels in. It is core OCapN
//! vocabulary, not a transport feature: the grammar is transport-agnostic, so a
//! TCP-only binding reaches it the same as the iroh companion library, and no binding
//! hand-rolls a percent codec. It is pure Zig with no I/O and lands in
//! `libglowcap_ocapn`'s `glowcap_ocapn.h`.
//!
//! The split mirrors the core module it fronts. `model.uri` is the grammar:
//! the verbs that turn a string into a structure and back. `model.PeerLocator` / `SturdyRef` are the values
//! it produces (the noun). So the verbs are `glowcap_uri_*` (parse/format) and
//! the nouns are distinct `GlowcapLocator` and `GlowcapSturdyRef` handles. A
//! sturdyref embeds a peer locator plus authority-bearing swiss bytes. Keeping
//! those types distinct prevents a peer-view operation from silently dropping
//! the swissnum.
//!
//! Parsing/formatting (here) is separate from dialing (a transport's `connect`):
//! a binding parses a URI, reads `transport`, then calls the matching transport.

const std = @import("std");

const model = @import("model");

const c = @import("mod.zig");
const shared = @import("c_abi_shared");
const locator_abi = shared.locator;
const locator_adapter = shared.locator_adapter;
const ctx = @import("context.zig");
const accessors = @import("uri/accessors.zig");
const format = @import("uri/format.zig");
const ownership = @import("uri/ownership.zig");

const GlowcapLocator = c.GlowcapLocator;
const GlowcapSturdyRef = c.GlowcapSturdyRef;
const GlowcapContext = c.GlowcapContext;

const setLastError = c.setLastError;

const GLOWCAP_OK = c.GLOWCAP_OK;
const GLOWCAP_ERR_NULL_POINTER = c.GLOWCAP_ERR_NULL_POINTER;
const GLOWCAP_ERR_INVALID_ARGUMENT = c.GLOWCAP_ERR_INVALID_ARGUMENT;
const GLOWCAP_ERR_INTERNAL = c.GLOWCAP_ERR_INTERNAL;
const LocatorPayload = ownership.LocatorPayload;
const locFromOpaque = ownership.locFromOpaque;
const sturdyFromOpaque = ownership.sturdyFromOpaque;
const adoptPeer = ownership.adoptPeer;
const adoptSturdyRef = ownership.adoptSturdyRef;

/// Map a `model.uri` parse failure to a C code. A grammar failure is a bad
/// input argument (the bytes are not an OCapN URI), with the concrete reason in
/// `glowcap_last_error`. Only allocation faults are internal.
fn parseErrToCode(err: model.uri.Error) i32 {
    return switch (err) {
        error.OutOfMemory => blk: {
            setLastError("uri parse: OutOfMemory", .{});
            break :blk GLOWCAP_ERR_INTERNAL;
        },
        else => blk: {
            setLastError("uri parse: {s}", .{@errorName(err)});
            break :blk GLOWCAP_ERR_INVALID_ARGUMENT;
        },
    };
}

// ── Parse: string to owned locator handle ─────────────────────────────────────

/// Parse an `ocapn://` peer URI into an owned locator handle. The bytes are
/// borrowed for the call. Returns GLOWCAP_ERR_INVALID_ARGUMENT (see
/// glowcap_last_error) for a malformed URI. Release with glowcap_locator_release.
fn uriParsePeerIn(allocator: std.mem.Allocator, uri: ?[*]const u8, uri_len: usize, out_locator: ?*?*GlowcapLocator) i32 {
    const uri_ptr = uri orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_locator orelse return GLOWCAP_ERR_NULL_POINTER;
    const peer = model.uri.parsePeer(allocator, uri_ptr[0..uri_len]) catch |err| return parseErrToCode(err);
    const payload = adoptPeer(allocator, peer) catch {
        setLastError("uri parse: OutOfMemory", .{});
        return GLOWCAP_ERR_INTERNAL;
    };
    slot.* = @ptrCast(payload);
    return GLOWCAP_OK;
}

pub export fn glowcap_uri_parse_peer(uri: ?[*]const u8, uri_len: usize, out_locator: ?*?*GlowcapLocator) i32 {
    shared.lastErrorClear();
    return uriParsePeerIn(ctx.library_allocator, uri, uri_len, out_locator);
}

pub export fn glowcap_uri_parse_peer_in(
    context: ?*GlowcapContext,
    uri: ?[*]const u8,
    uri_len: usize,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    shared.lastErrorClear();
    const context_payload = ctx.ctxFromOpaque(context) orelse return GLOWCAP_ERR_NULL_POINTER;
    return uriParsePeerIn(context_payload.allocator(), uri, uri_len, out_locator);
}

/// Parse an `ocapn://…/s/<swiss>` sturdyref URI into an owned locator handle
/// carrying its swissnum. Same borrow, error, and release contract as
/// glowcap_uri_parse_peer. `captp_version` selects the profile-specific
/// swissnum path spelling. An unknown value is refused.
fn uriParseSturdyrefIn(
    allocator: std.mem.Allocator,
    captp_version: u32,
    uri: ?[*]const u8,
    uri_len: usize,
    out_sturdyref: ?*?*GlowcapSturdyRef,
) i32 {
    const uri_ptr = uri orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_sturdyref orelse return GLOWCAP_ERR_NULL_POINTER;
    const profile = shared.captpVersionFromC(captp_version) orelse {
        shared.setLastError("uri: captp_version must be a GLOWCAP_CAPTP_* value", .{});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    };
    const sturdyref = model.uri.parseSturdyrefForProfile(
        allocator,
        profile,
        uri_ptr[0..uri_len],
    ) catch |err| return parseErrToCode(err);
    const payload = adoptSturdyRef(allocator, sturdyref) catch {
        setLastError("sturdyref parse: OutOfMemory", .{});
        return GLOWCAP_ERR_INTERNAL;
    };
    slot.* = @ptrCast(payload);
    return GLOWCAP_OK;
}

pub export fn glowcap_uri_parse_sturdyref(
    captp_version: u32,
    uri: ?[*]const u8,
    uri_len: usize,
    out_sturdyref: ?*?*GlowcapSturdyRef,
) i32 {
    shared.lastErrorClear();
    return uriParseSturdyrefIn(ctx.library_allocator, captp_version, uri, uri_len, out_sturdyref);
}

pub export fn glowcap_uri_parse_sturdyref_in(
    context: ?*GlowcapContext,
    captp_version: u32,
    uri: ?[*]const u8,
    uri_len: usize,
    out_sturdyref: ?*?*GlowcapSturdyRef,
) i32 {
    shared.lastErrorClear();
    const context_payload = ctx.ctxFromOpaque(context) orelse return GLOWCAP_ERR_NULL_POINTER;
    return uriParseSturdyrefIn(context_payload.allocator(), captp_version, uri, uri_len, out_sturdyref);
}

/// Release a locator handle and the parse allocations it owns. NULL is a no-op.
pub export fn glowcap_locator_release(loc: ?*GlowcapLocator) void {
    const payload = locFromOpaque(loc) orelse return;
    payload.deinit();
}

/// Release a sturdyref and its embedded peer locator. NULL is a no-op.
pub export fn glowcap_sturdyref_release(sturdyref: ?*GlowcapSturdyRef) void {
    const payload = sturdyFromOpaque(sturdyref) orelse return;
    payload.deinit();
}

fn requiredSlice(ptr: ?[*]const u8, len: usize) ![]const u8 {
    if (len == 0) return error.InvalidArgument;
    return (ptr orelse return error.NullPointer)[0..len];
}

fn locatorErrToCode(err: anyerror) i32 {
    return switch (err) {
        error.NullPointer => GLOWCAP_ERR_NULL_POINTER,
        error.OutOfMemory => blk: {
            setLastError("locator: OutOfMemory", .{});
            break :blk GLOWCAP_ERR_INTERNAL;
        },
        else => blk: {
            setLastError("locator: {s}", .{@errorName(err)});
            break :blk GLOWCAP_ERR_INVALID_ARGUMENT;
        },
    };
}

/// Construct one owned peer locator. The handle owns all subsequently added
/// hints and projects a stable borrowed view until its next mutation.
fn locatorNewIn(
    allocator: std.mem.Allocator,
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
    hint_wire_form: u32,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    const slot = out_locator orelse return GLOWCAP_ERR_NULL_POINTER;
    const t = requiredSlice(transport, transport_len) catch |err| return locatorErrToCode(err);
    const d = requiredSlice(designator, designator_len) catch |err| return locatorErrToCode(err);
    const wire_form: model.Hints.WireForm = switch (hint_wire_form) {
        locator_abi.GLOWCAP_HINTS_MAP => .map,
        locator_abi.GLOWCAP_HINTS_BOOLEAN_FALSE => .boolean_false,
        else => return locatorErrToCode(error.InvalidHintWireForm),
    };
    model.validatePeerLocator(.{
        .transport = t,
        .designator = d,
        .hints = .{ .entries = &.{}, .wire_form = wire_form },
    }) catch |err| return locatorErrToCode(err);
    const owned_transport = allocator.dupe(u8, t) catch return locatorErrToCode(error.OutOfMemory);
    const owned_designator = allocator.dupe(u8, d) catch {
        allocator.free(owned_transport);
        return locatorErrToCode(error.OutOfMemory);
    };
    const entries = allocator.alloc(model.HintEntry, 0) catch {
        allocator.free(owned_designator);
        allocator.free(owned_transport);
        return locatorErrToCode(error.OutOfMemory);
    };
    const payload = adoptPeer(allocator, .{
        .transport = owned_transport,
        .designator = owned_designator,
        .hints = .{ .entries = entries, .wire_form = wire_form },
    }) catch return locatorErrToCode(error.OutOfMemory);
    slot.* = @ptrCast(payload);
    return GLOWCAP_OK;
}

pub export fn glowcap_locator_new(
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
    hint_wire_form: u32,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    shared.lastErrorClear();
    return locatorNewIn(ctx.library_allocator, transport, transport_len, designator, designator_len, hint_wire_form, out_locator);
}

pub export fn glowcap_locator_new_in(
    context: ?*GlowcapContext,
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
    hint_wire_form: u32,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    shared.lastErrorClear();
    const context_payload = ctx.ctxFromOpaque(context) orelse return GLOWCAP_ERR_NULL_POINTER;
    return locatorNewIn(context_payload.allocator(), transport, transport_len, designator, designator_len, hint_wire_form, out_locator);
}

/// Clone one versioned borrowed locator view into an OCapN-owned handle.
fn locatorCloneIn(
    allocator: std.mem.Allocator,
    view: ?*const shared.GlowcapLocatorView,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    const source = view orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_locator orelse return GLOWCAP_ERR_NULL_POINTER;
    const peer = locator_adapter.cloneView(allocator, source) catch |err| return locatorErrToCode(err);
    const payload = adoptPeer(allocator, peer) catch return locatorErrToCode(error.OutOfMemory);
    slot.* = @ptrCast(payload);
    return GLOWCAP_OK;
}

pub export fn glowcap_locator_clone(
    view: ?*const shared.GlowcapLocatorView,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    shared.lastErrorClear();
    return locatorCloneIn(ctx.library_allocator, view, out_locator);
}

pub export fn glowcap_locator_clone_in(
    context: ?*GlowcapContext,
    view: ?*const shared.GlowcapLocatorView,
    out_locator: ?*?*GlowcapLocator,
) i32 {
    shared.lastErrorClear();
    const context_payload = ctx.ctxFromOpaque(context) orelse return GLOWCAP_ERR_NULL_POINTER;
    return locatorCloneIn(context_payload.allocator(), view, out_locator);
}

/// Borrow the handle's complete stable view. It remains valid until the next
/// hint addition or release.
pub export fn glowcap_locator_borrow_view(
    loc: ?*const GlowcapLocator,
    out_view: ?*?*const shared.GlowcapLocatorView,
) i32 {
    shared.lastErrorClear();
    const payload = locFromOpaque(loc) orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_view orelse return GLOWCAP_ERR_NULL_POINTER;
    slot.* = &payload.view;
    return GLOWCAP_OK;
}

/// Borrow the embedded peer locator view without discarding the sturdyref's
/// swissnum. The sturdyref remains the owner of both views.
pub export fn glowcap_sturdyref_borrow_locator(
    sturdyref: ?*const GlowcapSturdyRef,
    out_view: ?*?*const shared.GlowcapLocatorView,
) i32 {
    shared.lastErrorClear();
    const payload = sturdyFromOpaque(sturdyref) orelse return GLOWCAP_ERR_NULL_POINTER;
    const slot = out_view orelse return GLOWCAP_ERR_NULL_POINTER;
    slot.* = &payload.locator.view;
    return GLOWCAP_OK;
}

fn appendHint(payload: *LocatorPayload, name: []const u8, value: model.HintValue) !void {
    try model.validateLocatorHintAddition(payload.peer(), name);
    try payload.hints.ensureUnusedCapacity(payload.allocator, 1);
    try payload.hint_views.ensureUnusedCapacity(payload.allocator, 1);
    // Growth moved the rows the borrowed view names, so it follows them now
    // and a later refusal leaves it reading live rows.
    if (payload.hint_views.items.len != 0) payload.view.hints = payload.hint_views.items.ptr;
    const owned_name = try payload.allocator.dupe(u8, name);
    errdefer payload.allocator.free(owned_name);
    const owned_value = try model.cloneHintValue(payload.allocator, value);
    errdefer model.freeHintValue(payload.allocator, owned_value);
    payload.hints.appendAssumeCapacity(.{ .name = owned_name, .value = owned_value });
    payload.refreshView() catch |err| {
        // Projection is the commit point for a C-visible mutation. Keep the
        // already borrowed view authoritative if validation ever grows a
        // new refusal. The just-appended ownership is still ours to undo, and
        // no library-side invariant may terminate the process.
        const appended = payload.hints.pop().?;
        model.freeHintEntry(payload.allocator, appended);
        payload.hint_views.shrinkRetainingCapacity(payload.hints.items.len);
        return err;
    };
}

fn addBytesHint(
    loc: ?*GlowcapLocator,
    name: ?[*]const u8,
    name_len: usize,
    value: ?[*]const u8,
    value_len: usize,
    comptime kind: enum { string, bytes },
) i32 {
    const payload = locFromOpaque(loc) orelse return GLOWCAP_ERR_NULL_POINTER;
    const n = requiredSlice(name, name_len) catch |err| return locatorErrToCode(err);
    const bytes = shared.sliceFromC(value, value_len) catch |err| return locatorErrToCode(err);
    const hint_value: model.HintValue = switch (kind) {
        .string => .{ .string = bytes },
        .bytes => .{ .bytes = bytes },
    };
    appendHint(payload, n, hint_value) catch |err| return locatorErrToCode(err);
    return GLOWCAP_OK;
}

pub export fn glowcap_locator_add_string(
    loc: ?*GlowcapLocator,
    name: ?[*]const u8,
    name_len: usize,
    value: ?[*]const u8,
    value_len: usize,
) i32 {
    shared.lastErrorClear();
    return addBytesHint(loc, name, name_len, value, value_len, .string);
}

pub export fn glowcap_locator_add_bytes(
    loc: ?*GlowcapLocator,
    name: ?[*]const u8,
    name_len: usize,
    value: ?[*]const u8,
    value_len: usize,
) i32 {
    shared.lastErrorClear();
    return addBytesHint(loc, name, name_len, value, value_len, .bytes);
}

pub export fn glowcap_locator_add_boolean(
    loc: ?*GlowcapLocator,
    name: ?[*]const u8,
    name_len: usize,
    value: u8,
) i32 {
    shared.lastErrorClear();
    const payload = locFromOpaque(loc) orelse return GLOWCAP_ERR_NULL_POINTER;
    const n = requiredSlice(name, name_len) catch |err| return locatorErrToCode(err);
    if (value > 1) return locatorErrToCode(error.InvalidBoolean);
    appendHint(payload, n, .{ .boolean = value == 1 }) catch |err| return locatorErrToCode(err);
    return GLOWCAP_OK;
}

pub export fn glowcap_locator_add_integer(
    loc: ?*GlowcapLocator,
    name: ?[*]const u8,
    name_len: usize,
    value: i64,
) i32 {
    shared.lastErrorClear();
    const payload = locFromOpaque(loc) orelse return GLOWCAP_ERR_NULL_POINTER;
    const n = requiredSlice(name, name_len) catch |err| return locatorErrToCode(err);
    appendHint(payload, n, .{ .integer = value }) catch |err| return locatorErrToCode(err);
    return GLOWCAP_OK;
}

// ── Locator accessors: borrowed views into the handle ────────────────────────

pub export fn glowcap_locator_transport(loc: ?*GlowcapLocator, out_ptr: ?*?[*]const u8, out_len: ?*usize) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_transport(loc, out_ptr, out_len);
}

pub export fn glowcap_locator_designator(loc: ?*GlowcapLocator, out_ptr: ?*?[*]const u8, out_len: ?*usize) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_designator(loc, out_ptr, out_len);
}

pub export fn glowcap_locator_host_port(loc: ?*GlowcapLocator, out_host: ?*?[*]const u8, out_host_len: ?*usize, out_port: ?*u16) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_host_port(loc, out_host, out_host_len, out_port);
}

pub export fn glowcap_designator_host_port(designator: ?[*]const u8, designator_len: usize, out_host: ?*?[*]const u8, out_host_len: ?*usize, out_port: ?*u16) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_designator_host_port(designator, designator_len, out_host, out_host_len, out_port);
}

pub export fn glowcap_sturdyref_swissnum(sturdyref: ?*GlowcapSturdyRef, out_ptr: ?*?[*]const u8, out_len: ?*usize) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_sturdyref_swissnum(sturdyref, out_ptr, out_len);
}

pub export fn glowcap_locator_hint(loc: ?*GlowcapLocator, key: ?[*]const u8, key_len: usize, out_hint: ?*shared.GlowcapLocatorHintView) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_hint(loc, key, key_len, out_hint);
}

pub export fn glowcap_locator_hint_count(loc: ?*GlowcapLocator, out_count: ?*usize) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_hint_count(loc, out_count);
}

pub export fn glowcap_locator_hint_at(loc: ?*GlowcapLocator, idx: usize, out_hint: ?*shared.GlowcapLocatorHintView) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_hint_at(loc, idx, out_hint);
}

pub export fn glowcap_locator_hint_wire_form(loc: ?*GlowcapLocator, out_wire_form: ?*u32) i32 {
    shared.lastErrorClear();
    return accessors.glowcap_locator_hint_wire_form(loc, out_wire_form);
}

// ── Format: structure to string ───────────────────────────────────────────────

const BuildError = error{ OutOfMemory, NullPointer, TooManyHints };

/// Borrow the i-th string from a parallel (pointers, lengths) pair. A zero
/// length is the empty string. A non-zero length behind a NULL pointer is a
/// caller bug and is refused.
fn viewAt(arr: [*]const ?[*]const u8, lens: [*]const usize, i: usize) BuildError![]const u8 {
    const len = lens[i];
    if (len == 0) return &.{};
    const ptr = arr[i] orelse return error.NullPointer;
    return ptr[0..len];
}

/// Build a borrowed `HintEntry` slice from the parallel key/value string arrays.
/// The entries view the caller's bytes for the call only. The slice itself is
/// owned and must be freed. An empty set returns an empty slice (no allocation).
fn buildHints(
    alloc: std.mem.Allocator,
    keys: ?[*]const ?[*]const u8,
    key_lens: ?[*]const usize,
    vals: ?[*]const ?[*]const u8,
    val_lens: ?[*]const usize,
    count: usize,
) BuildError![]model.HintEntry {
    if (count == 0) return &.{};
    if (count > model.max_locator_hint_count) return error.TooManyHints;
    const ks = keys orelse return error.NullPointer;
    const kls = key_lens orelse return error.NullPointer;
    const vs = vals orelse return error.NullPointer;
    const vls = val_lens orelse return error.NullPointer;

    const entries = try alloc.alloc(model.HintEntry, count);
    errdefer alloc.free(entries);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        entries[i] = .{ .name = try viewAt(ks, kls, i), .value = .{ .string = try viewAt(vs, vls, i) } };
    }
    return entries;
}

fn buildErrToCode(err: BuildError) i32 {
    return switch (err) {
        error.OutOfMemory => blk: {
            setLastError("uri hints: OutOfMemory", .{});
            break :blk GLOWCAP_ERR_INTERNAL;
        },
        error.NullPointer => GLOWCAP_ERR_NULL_POINTER,
        error.TooManyHints => GLOWCAP_ERR_INVALID_ARGUMENT,
    };
}

/// Format a peer locator as an `ocapn://` URI into `out`. Hints are parallel
/// key/value string arrays of `hint_count` entries. All inputs are borrowed.
/// `out_len` receives the full URI length. A buffer too small is
/// GLOWCAP_ERR_BUFFER_TOO_SMALL with the length still reported. A null output is
/// allowed only with `cap == 0` to query the size.
pub export fn glowcap_uri_format_peer(
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
    hint_keys: ?[*]const ?[*]const u8,
    hint_key_lens: ?[*]const usize,
    hint_vals: ?[*]const ?[*]const u8,
    hint_val_lens: ?[*]const usize,
    hint_count: usize,
    out: ?[*]u8,
    cap: usize,
    out_len: ?*usize,
) i32 {
    shared.lastErrorClear();
    if (out_len == null) return GLOWCAP_ERR_NULL_POINTER;
    if (out == null and cap != 0) {
        setLastError("uri format: out is null with nonzero capacity", .{});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    const t = transport orelse return GLOWCAP_ERR_NULL_POINTER;
    const d = designator orelse return GLOWCAP_ERR_NULL_POINTER;
    const alloc = ctx.library_allocator;

    const entries = buildHints(alloc, hint_keys, hint_key_lens, hint_vals, hint_val_lens, hint_count) catch |err| return buildErrToCode(err);
    defer if (entries.len > 0) alloc.free(entries);

    const locator = model.PeerLocator{
        .transport = t[0..transport_len],
        .designator = d[0..designator_len],
        .hints = .{ .entries = entries, .wire_form = .map },
    };
    return format.peer(locator, out, cap, out_len);
}

/// Format a sturdyref locator (peer + swissnum) as an `ocapn://…/s/<swiss>` URI.
/// Same hint-array and buffer contract as glowcap_uri_format_peer. `swissnum` is
/// borrowed, and it may be null when `swissnum_len` is 0. `captp_version`
/// selects the profile-specific swissnum spelling. An unknown value is refused.
pub export fn glowcap_uri_format_sturdyref(
    captp_version: u32,
    transport: ?[*]const u8,
    transport_len: usize,
    designator: ?[*]const u8,
    designator_len: usize,
    swissnum: ?[*]const u8,
    swissnum_len: usize,
    hint_keys: ?[*]const ?[*]const u8,
    hint_key_lens: ?[*]const usize,
    hint_vals: ?[*]const ?[*]const u8,
    hint_val_lens: ?[*]const usize,
    hint_count: usize,
    out: ?[*]u8,
    cap: usize,
    out_len: ?*usize,
) i32 {
    shared.lastErrorClear();
    if (out_len == null) return GLOWCAP_ERR_NULL_POINTER;
    if (out == null and cap != 0) {
        setLastError("uri format: out is null with nonzero capacity", .{});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    }
    const profile = shared.captpVersionFromC(captp_version) orelse {
        shared.setLastError("uri: captp_version must be a GLOWCAP_CAPTP_* value", .{});
        return GLOWCAP_ERR_INVALID_ARGUMENT;
    };
    const t = transport orelse return GLOWCAP_ERR_NULL_POINTER;
    const d = designator orelse return GLOWCAP_ERR_NULL_POINTER;
    // An empty swissnum is a name like any other, and a caller with no bytes
    // to point at may pass null for it.
    const sw: []const u8 = if (swissnum_len == 0) &.{} else (swissnum orelse return GLOWCAP_ERR_NULL_POINTER)[0..swissnum_len];
    const alloc = ctx.library_allocator;

    const entries = buildHints(alloc, hint_keys, hint_key_lens, hint_vals, hint_val_lens, hint_count) catch |err| return buildErrToCode(err);
    defer if (entries.len > 0) alloc.free(entries);

    const sturdyref = model.SturdyRef{
        .peer = .{
            .transport = t[0..transport_len],
            .designator = d[0..designator_len],
            .hints = .{ .entries = entries, .wire_form = .map },
        },
        .swissnum = sw,
    };
    return format.sturdyref(profile, sturdyref, out, cap, out_len);
}
