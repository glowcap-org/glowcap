//! Locator hint entries and empty-hint wire spellings (`#f` vs `{}`).
//!
//! Shared by `PeerLocator` and handoff exporter locations so `handoff.zig` can
//! name `Hints` without importing the model hub (which imports handoff).

const std = @import("std");

const transport = @import("transport.zig");

/// Bounds peer-supplied dictionary validation on every locator-bearing
/// message. Current transport and session profiles use fewer than ten entries.
pub const max_count: usize = 32;

pub const HintValue = union(enum) {
    string: []const u8,
    bytes: []const u8,
    boolean: bool,
    integer: i64,

    pub fn eql(self: HintValue, other: HintValue) bool {
        return switch (self) {
            .string => |value| other == .string and std.mem.eql(u8, value, other.string),
            .bytes => |value| other == .bytes and std.mem.eql(u8, value, other.bytes),
            .boolean => |value| other == .boolean and value == other.boolean,
            .integer => |value| other == .integer and value == other.integer,
        };
    }
};

pub const HintEntry = struct {
    name: []const u8,
    value: HintValue,
};

pub const ValidationError = error{
    EmptyHintName,
    DuplicateHintName,
    InvalidFalseHints,
    TooManyHints,
    LocatorTextNotUtf8,
};

pub fn validateName(name: []const u8) error{ EmptyHintName, LocatorTextNotUtf8 }!void {
    if (name.len == 0) return error.EmptyHintName;
    try validateText(name);
}

/// A locator's designator, hint names, and string hint values are text on
/// the wire and at every binding. A URI's percent escapes and a C caller's
/// view can spell any bytes, so the model refuses what no codec would write.
pub fn validateText(text: []const u8) error{LocatorTextNotUtf8}!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.LocatorTextNotUtf8;
}

/// One authority for the duplicate-name rule: hint names within one hint set
/// are unique. Answers the first repeated name, or null when all are distinct.
/// The caller maps a hit onto its own refusal error.
pub fn firstDuplicateName(entries: []const HintEntry) ?[]const u8 {
    for (entries, 0..) |entry, i| {
        for (entries[0..i]) |seen| {
            if (std.mem.eql(u8, seen.name, entry.name)) return entry.name;
        }
    }
    return null;
}

pub const Hints = struct {
    entries: []const HintEntry = &.{},
    /// Which wire spelling an empty hint set uses. Goblins writes an absent
    /// hint map as the boolean `#f` while an empty map is `{}`. The two are
    /// semantically the same empty hints, but a signature computed over one
    /// spelling does not verify over the other, so the decoded form is
    /// remembered and reproduced on encode.
    wire_form: WireForm = .map,

    pub const WireForm = enum { map, boolean_false };

    pub fn emptyMap() Hints {
        return .{};
    }

    pub fn emptyFalse() Hints {
        return .{ .wire_form = .boolean_false };
    }

    /// A single `hint_direct_addresses` entry, or the `#f` empty spelling
    /// (`emptyFalse`) when there are none. Both the dial-locator builders
    /// (`driver.HostRuntime`'s redeem dial, the C URI helpers) and the keyed
    /// hello builders start here. A hello then passes through
    /// `engine.Peer.advertisedLocator`, which adds this peer's preference. The
    /// empty case stays `#f`, not `{}`: a partner
    /// verifies the location signature over the exact spelling, and the two do
    /// not verify against each other.
    /// The caller owns `entry_buf`. The returned `Hints` borrows it, so the
    /// connection-open path allocates nothing.
    pub fn forDirectAddresses(direct_addresses: []const u8, entry_buf: *[1]HintEntry) Hints {
        if (direct_addresses.len == 0) return emptyFalse();
        entry_buf[0] = .{ .name = transport.hint_direct_addresses, .value = .{ .string = direct_addresses } };
        return .{ .entries = entry_buf[0..1] };
    }

    /// Empty-hint spelling for URI / redeem projection when a locator carried
    /// neither entries nor an explicit wire form. Bare `.{}` defaults to map
    /// form. Dialable handoff URIs want Goblins' `#f` empty spelling so a
    /// partner verifies the same bytes the gifter signed.
    pub fn forUriExport(self: Hints) Hints {
        if (self.entries.len != 0 or self.wire_form == .boolean_false) return self;
        return emptyFalse();
    }
};

/// What one entry must hold whatever its neighbors are.
pub fn validateEntry(entry: HintEntry) ValidationError!void {
    try validateName(entry.name);
    switch (entry.value) {
        .string => |text| try validateText(text),
        .bytes, .boolean, .integer => {},
    }
}

pub fn validate(value: Hints) ValidationError!void {
    if (value.entries.len > max_count) return error.TooManyHints;
    if (value.wire_form == .boolean_false and value.entries.len != 0)
        return error.InvalidFalseHints;
    for (value.entries) |entry| try validateEntry(entry);
    if (firstDuplicateName(value.entries) != null)
        return error.DuplicateHintName;
}
