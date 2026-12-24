//! Borrowed Syrup `desc:sig-envelope` projection and owned give materialization.

const std = @import("std");

const model = @import("model");

const errors = @import("../../errors.zig");
const ops = @import("../../ops.zig");
const syntax = @import("../syntax.zig");
const locators = @import("../locator.zig");

const Error = errors.Error;

fn readBorrowedSignedHandoff(bytes: []const u8, cursor: *usize) Error!model.view.Handoff {
    const envelope_start = cursor.*;
    try syntax.readByte(bytes, cursor, '<');
    try syntax.expectSymbol(bytes, cursor, ops.sig_envelope);
    return finishSignedHandoff(bytes, cursor, envelope_start);
}

/// Project a `<desc:sig-envelope …>` the decoder framed structurally.
/// `Ctx.bytes` is the whole envelope, so a give's signed span is the region.
pub fn projectSignedHandoff(ctx: model.view.LazyHandoff.Ctx) model.view.ProjectError!model.view.Handoff {
    var cursor: usize = 0;
    const projected = readBorrowedSignedHandoff(ctx.bytes, &cursor) catch return error.MalformedView;
    if (cursor != ctx.bytes.len) return error.MalformedView;
    return projected;
}

/// Finish a `<desc:sig-envelope …>` whose opening `<` and label are already
/// consumed. `envelope_start` lets a give borrow its whole signed byte span.
fn finishSignedHandoff(bytes: []const u8, cursor: *usize, envelope_start: usize) Error!model.view.Handoff {
    try syntax.readByte(bytes, cursor, '<');
    if (syntax.readKnownLabel(bytes, cursor, ops.handoff_give))
        return .{ .give = try finishSignedGive(bytes, cursor, envelope_start) };

    if (syntax.readKnownLabel(bytes, cursor, ops.handoff_receive)) {
        var receive = try readBorrowedReceivePayload(bytes, cursor);
        try syntax.readByte(bytes, cursor, '>');
        const sig = try syntax.readSignatureView(bytes, cursor);
        receive.signature = .{ .halves = .{ .r = sig.r, .s = sig.s } };
        try syntax.readByte(bytes, cursor, '>');
        return .{ .receive = receive };
    }

    // Not a payload glowcap models: read the label in full for its verdict,
    // malformed before unsupported.
    _ = try syntax.readLabel(bytes, cursor);
    return Error.UnsupportedMessage;
}

/// Finish a signed give whose `<desc:sig-envelope <desc:handoff-give` prefix
/// is already consumed.
fn finishSignedGive(bytes: []const u8, cursor: *usize, envelope_start: usize) Error!model.view.HandoffGive {
    var give = try readBorrowedGivePayload(bytes, cursor);
    try syntax.readByte(bytes, cursor, '>');
    const sig = try syntax.readSignatureView(bytes, cursor);
    give.signature = .{ .halves = .{ .r = sig.r, .s = sig.s } };
    try syntax.readByte(bytes, cursor, '>');
    give.raw_signed = bytes[envelope_start..cursor.*];
    return give;
}

fn readBorrowedGivePayload(bytes: []const u8, cursor: *usize) Error!model.view.HandoffGive {
    const recipient_key = try syntax.readPeerKeyQ(bytes, cursor);
    const locator = try locators.readPeerLocatorView(bytes, cursor);
    const gifter_exporter_session = try syntax.readBytes(bytes, cursor);
    const gifter_side = try syntax.readBytes(bytes, cursor);
    const gift_id = try syntax.readBytes(bytes, cursor);
    return .{
        .recipient_key = recipient_key,
        .exporter = locator,
        .gifter_exporter_session = gifter_exporter_session,
        .gifter_side = gifter_side,
        .gift_id = gift_id,
        .signature = .{ .raw = &.{} },
    };
}

fn readBorrowedReceivePayload(bytes: []const u8, cursor: *usize) Error!model.view.HandoffReceive {
    const receiving_session = try syntax.readBytes(bytes, cursor);
    const receiving_side = try syntax.readBytes(bytes, cursor);
    const handoff_count = try syntax.readPositiveInt(bytes, cursor);
    // The wrapped envelope is read as a give directly: a receive inside a
    // receive is malformed, and reading it through the envelope arm would
    // recurse as deep as the bytes nest.
    const envelope_start = cursor.*;
    try syntax.readByte(bytes, cursor, '<');
    try syntax.expectSymbol(bytes, cursor, ops.sig_envelope);
    try syntax.readByte(bytes, cursor, '<');
    if (!syntax.readKnownLabel(bytes, cursor, ops.handoff_give)) return Error.MalformedFrame;
    const signed_give = try finishSignedGive(bytes, cursor, envelope_start);
    return .{
        .receiving_session = receiving_session,
        .receiving_side = receiving_side,
        .handoff_count = handoff_count,
        .signed_give = signed_give,
        .signature = .{ .raw = &.{} },
    };
}

/// The inner `<desc:handoff-give …>` span of a verbatim signed envelope, the
/// byte domain the gifter signed, read with the give grammar itself so a
/// forwarded envelope is re-verified over exactly what a decoder admits.
pub fn signedGivePayload(raw_signed: []const u8) Error![]const u8 {
    var cursor: usize = 0;
    try syntax.readByte(raw_signed, &cursor, '<');
    try syntax.expectSymbol(raw_signed, &cursor, ops.sig_envelope);
    const payload_start = cursor;
    try syntax.readByte(raw_signed, &cursor, '<');
    try syntax.expectSymbol(raw_signed, &cursor, ops.handoff_give);
    _ = try readBorrowedGivePayload(raw_signed, &cursor);
    try syntax.readByte(raw_signed, &cursor, '>');
    const payload_end = cursor;
    _ = try syntax.readSignatureView(raw_signed, &cursor);
    try syntax.readByte(raw_signed, &cursor, '>');
    try syntax.expectEnd(raw_signed, cursor);
    return raw_signed[payload_start..payload_end];
}

/// Read a standalone signed handoff-give as a view borrowing `bytes`. Its
/// typed fields are read from the envelope and `raw_signed` is the envelope,
/// so the two cannot disagree.
pub fn readSignedHandoffGiveView(bytes: []const u8) Error!model.view.HandoffGive {
    var cursor: usize = 0;
    const handoff = try readBorrowedSignedHandoff(bytes, &cursor);
    const give = switch (handoff) {
        .give => |g| g,
        .receive => return Error.MalformedFrame,
    };
    try syntax.expectEnd(bytes, cursor);
    return give;
}

/// Decode a standalone signed handoff-give into an owned codec-neutral value.
/// `raw_signed` and typed fields are both populated, so either session codec can
/// render the result. Free it with `model.freeHandoffGive`.
pub fn decodeSignedHandoffGiveOwned(allocator: std.mem.Allocator, bytes: []const u8) errors.WalkError!model.HandoffGive {
    const give = try readSignedHandoffGiveView(bytes);
    return give.toOwned(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedView => return Error.MalformedFrame,
    };
}
