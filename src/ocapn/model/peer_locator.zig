//! Owned peer locator: transport, designator, and dial hints.
//!
//! Leaf module so `handoff.zig` can name the exporter without importing the
//! model hub (the hub re-exports handoff). Hint spellings live in `hints.zig`.

const std = @import("std");

const hints = @import("hints.zig");
const transport = @import("transport.zig");

pub const PeerLocator = struct {
    transport: []const u8,
    designator: []const u8,
    hints: hints.Hints = .{},

    /// A locator with no hints, spelled `#f` on the wire as Goblins spells an
    /// absent hint map (`Hints.emptyFalse`). Both slices are borrowed.
    pub fn hintless(transport_name: []const u8, designator: []const u8) PeerLocator {
        return .{ .transport = transport_name, .designator = designator, .hints = .emptyFalse() };
    }

    /// This locator with its hints stripped.
    pub fn bare(self: PeerLocator) PeerLocator {
        return hintless(self.transport, self.designator);
    }
};

pub const TransportDesignatorError = transport.SymbolError || error{ EmptyDesignator, LocatorTextNotUtf8 };
pub const ValidationError = TransportDesignatorError || hints.ValidationError;

/// Validate adding one hint to an already-valid locator, so the locator with
/// the hint added passes `validate`. Storage owners perform their own
/// transactional allocation, but model invariants have one authority here.
pub fn validateHintAddition(locator: PeerLocator, name: []const u8, value: hints.HintValue) hints.ValidationError!void {
    if (locator.hints.wire_form == .boolean_false) return error.InvalidFalseHints;
    if (locator.hints.entries.len >= hints.max_count) return error.TooManyHints;
    try hints.validateEntry(.{ .name = name, .value = value });
    for (locator.hints.entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return error.DuplicateHintName;
    }
}

pub fn validateTransportDesignator(
    transport_name: []const u8,
    designator: []const u8,
) TransportDesignatorError!void {
    try transport.validateSymbol(transport_name);
    if (designator.len == 0) return error.EmptyDesignator;
    try hints.validateText(designator);
}

/// Validate the representation-independent OCapN peer-locator invariants.
/// Transport-specific designator and hint semantics stay with the provider.
pub fn validate(locator: PeerLocator) ValidationError!void {
    try validateTransportDesignator(locator.transport, locator.designator);
    try hints.validate(locator.hints);
}
