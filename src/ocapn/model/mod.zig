//! The message, described once, with no codec attached.
//!
//! Both codecs produce this same shape, and the engine works against it, so all
//! of glowcap shares one vocabulary for what a message is. The
//! mutually-recursive value-tree core lives here directly: `Message` and its
//! arms, `Reference`, `Argument`, `Resolution`, and the handshake/locator and gc
//! shapes, because those types reference one another and read best as one unit.
//! The separable leaves are sibling files this hub re-exports: `negotiated` (the
//! words two peers settle on: `CodecId`, `CaptpVersion`,
//! `FeatureSet`), `handoff` (the three-party handoff payloads), `abort`
//! (`AbortKind`, `AbortReason`), `transport` (locator transport symbols and
//! hint names), and `route_bundle` (one peer identity plus ordered dial paths).
//!
//! None of it carries a codec, an allocation policy, or any authority. It's just
//! the shape. `session` is what decides whether a given message is valid, and
//! `codec` is what turns it into bytes. Three more sibling files finish the
//! story: `owned` handles who clones and frees the tree, `view` is the borrowed
//! look at it over live wire bytes, and `equality` is how two values compare.

const std = @import("std");

const negotiated = @import("negotiated.zig");
const handoff_types = @import("handoff.zig");
const abort_types = @import("abort.zig");
const position = @import("position.zig");

/// Who owns a `Message` once the frame it arrived on is gone, and how it gets
/// released. It all lives in `owned.zig` so there's a single `clone` / `free`
/// contract for everyone who keeps a message around: the session's pipelining
/// tables, and the one copy we make on the way out.
pub const owned = @import("owned.zig");
pub const cloneMessage = owned.cloneMessage;
pub const freeMessage = owned.freeMessage;
pub const cloneArgument = owned.cloneArgument;
pub const freeArgument = owned.freeArgument;
pub const cloneArgumentSlice = owned.cloneArgumentSlice;
pub const measureArgumentSliceOwnedBytes = owned.measureArgumentSliceOwnedBytes;
pub const argumentSliceNamesAnswer = owned.argumentSliceNamesAnswer;
pub const anyReference = owned.anyReference;
pub const measureReferenceOwnedBytes = owned.measureReferenceOwnedBytes;
pub const measureMessageOwnedBytes = owned.measureMessageOwnedBytes;
pub const measureMessageEnvelopeBytes = owned.measureMessageEnvelopeBytes;
pub const measureResolutionOwnedBytes = owned.measureResolutionOwnedBytes;
pub const freeArgumentSlice = owned.freeArgumentSlice;
pub const freeResolution = owned.freeResolution;
pub const materializeResolutionForStore = owned.materializeResolutionForStore;
pub const cloneReference = owned.cloneReference;
pub const freeReference = owned.freeReference;
pub const freeHandoffGive = owned.freeHandoffGive;
pub const freeHandoff = owned.freeHandoff;
pub const freePeerLocator = owned.freePeerLocator;
pub const clonePeerLocator = owned.clonePeerLocator;
pub const cloneHints = owned.cloneHints;
pub const freeHints = owned.freeHints;
pub const freeHintEntry = owned.freeHintEntry;
pub const cloneHintValue = owned.cloneHintValue;
pub const freeHintValue = owned.freeHintValue;

/// The borrowed look at a message, read straight off the wire bytes with no
/// copy. Both codecs produce this one shape, and the engine works against it.
/// See `view`.
pub const view = @import("view.zig");

/// One element of an integer run on the wire: a little-endian 64-bit word.
pub const run_word_bytes: usize = @sizeOf(i64);

/// Whether two reference representations are structurally equal. Far and
/// promise positions are meaningful only in their session. This does not
/// canonicalize targets across sessions or arbitrary network paths.
pub const equality = @import("equality.zig");
pub const referencesStructurallyEqual = equality.referencesStructurallyEqual;
pub const argumentsEqual = equality.argumentsEqual;
pub const peerLocatorsEqual = equality.peerLocatorsEqual;
pub const handoffsEqual = equality.handoffsEqual;

/// Whether a value tree carries no reference or handoff authority. Resolver
/// settlements and cross-thread handoff queues use this one model-owned walk.
pub const argumentIsPlainData = @import("plain.zig").argumentIsPlainData;

/// OCapN locators to and from `ocapn://` URIs: the out-of-band bootstrap form
/// a peer or sturdyref address is shared in. It is pure parse/emit over the
/// locator types here, with no netlayer and no I/O. See `uri`.
pub const uri = @import("uri.zig");

/// Transport symbols carried in a `PeerLocator` (`tcp`, `keyed-tcp`, …) and the
/// shared locator hint names. Netlayers and `driver_core` both import these so
/// the strings cannot drift across the I/O ban. See `transport`.
pub const transport = @import("transport.zig");

/// One peer identity plus ordered dial paths. Handoff fallback and ADR-0036
/// id route-bundle locators use this owner rather than parsing URI lists at
/// their own seams.
pub const route_bundle = @import("route_bundle.zig");
pub const RouteBundle = route_bundle.Owned;
pub const parseExporterRouteBundleUri = route_bundle.fromExporterUri;
pub const parseRouteBundleLocator = route_bundle.fromPeerLocator;
pub const parseIdRouteBundle = route_bundle.fromIdLocator;

/// How deep a value nests on every path: session validation, send inventory,
/// owned materialization and measure, lift and lower, the C marshal, the Host
/// value walks, and Loam records. The top-level argument is depth 0 and a
/// container's items sit one level deeper than it, an empty container
/// included. `mayHoldItems` states that rule once.
pub const max_value_depth: usize = 64;

/// Whether a container at `depth` may hold items. Every walk asks this at each
/// container, so no walk restates the threshold. A leaf at `max_value_depth` is
/// admitted and an empty container there is refused. The ceiling is comptime,
/// so the answer is one compare.
pub inline fn mayHoldItems(depth: usize) bool {
    return depth < max_value_depth;
}

/// The words two peers settle on at handshake (`negotiated`): which codec frames
/// the bytes, which CapTP version is spoken, and which optional features both
/// advertised. `CodecId` lives in `model` rather than `codec`: the
/// session records its choice without depending on a codec to do it.
pub const CodecId = negotiated.CodecId;
pub const CaptpVersion = negotiated.CaptpVersion;
pub const FeatureSet = negotiated.FeatureSet;
pub const Preference = negotiated.Preference;

/// The three position spaces a session keys on, one zero-cost newtype each, so a
/// partner-named import position can never be passed where a local export position is meant
/// (`position`). Scalar id fields carry these end to end. Cross the `u64`
/// wire/ABI boundary with `ExportPosition.from` / `.int` and friends.
pub const ExportPosition = position.ExportPosition;
pub const ImportPosition = position.ImportPosition;
/// An id this node minted for a routed capability (ADR-0026). This is a
/// separate namespace from every wire import position (ADR-0038).
pub const CapabilityRouteId = position.CapabilityRouteId;
pub const AnswerPosition = position.AnswerPosition;
/// An answer the session synthesized for a V1.0 resolver-only call (ADR-0006)
/// and the explicit inbound-answer name sum (ADR-0038).
pub const VirtualAnswer = position.VirtualAnswer;
pub const AnswerName = position.AnswerName;

const hint_types = @import("hints.zig");
pub const HintValue = hint_types.HintValue;
pub const HintEntry = hint_types.HintEntry;
pub const max_locator_hint_count = hint_types.max_count;
pub const firstDuplicateHintName = hint_types.firstDuplicateName;
pub const validateHintName = hint_types.validateName;
pub const validateHints = hint_types.validate;
pub const Hints = hint_types.Hints;

const peer_locator = @import("peer_locator.zig");
pub const PeerLocator = peer_locator.PeerLocator;
pub const validatePeerLocator = peer_locator.validate;
pub const validateLocatorTransportDesignator = peer_locator.validateTransportDesignator;
pub const validateLocatorHintAddition = peer_locator.validateHintAddition;
pub const PeerLocatorValidationError = peer_locator.ValidationError;

pub const SessionPubkey = struct {
    bytes: []const u8,
};

pub const LocationSig = struct {
    bytes: []const u8,
};

/// Whether a reference points at a plain object or a promise, the one
/// object/promise axis a `NearRef` and a `FarRef` share. The wire mapping is
/// fixed: `<desc:import-object>` carries `.object` and `<desc:import-promise>`
/// carries `.promise`, and exports are objects or promises the same way. Most
/// references are plain objects. The promise ones are the special cases: a
/// vow, a resolver callback, a promise imported through a handoff.
pub const RefKind = enum { object, promise };

pub const NearRef = struct {
    export_position: ExportPosition,
    /// `.object` (the default) encodes as `<desc:import-object N>`, `.promise` as
    /// `<desc:import-promise N>`.
    kind: RefKind = .object,

    /// A plain object export at wire position `n`. The common case.
    pub fn object(n: u64) NearRef {
        return .{ .export_position = .from(n), .kind = .object };
    }

    /// A promise export at wire position `n`: a vow, a resolver callback, or a
    /// handoff vow.
    pub fn promise(n: u64) NearRef {
        return .{ .export_position = .from(n), .kind = .promise };
    }
};

pub const FarRef = struct {
    import_position: ImportPosition,
    /// Which descriptor named this import on the wire. Defaults to `.object`.
    kind: RefKind = .object,

    /// A plain object import at wire position `n`. The common case.
    pub fn object(n: u64) FarRef {
        return .{ .import_position = .from(n), .kind = .object };
    }

    /// A promise import at wire position `n`, decoded from `<desc:import-promise>`.
    pub fn promise(n: u64) FarRef {
        return .{ .import_position = .from(n), .kind = .promise };
    }
};

/// A node-local capability route. Unlike `FarRef`, its id has no wire meaning.
/// The Node must lower it to the real session-scoped reference before a codec
/// sees it. Keeping this as its own arm preserves the complete `u64` import
/// namespace for a partner and makes accidental wire emission fail closed.
pub const RoutedRef = struct {
    id: CapabilityRouteId,
    kind: RefKind = .object,
};

/// A promise allocated by an earlier operation on this session.
///
/// OCapN's `desc:answer` carries exactly this position. Derived operations are
/// ordinary `op:deliver`, `op:get`, `op:index`, or `op:untag` messages with
/// their own answer positions. A reference never embeds an unevaluated path.
pub const PromiseRef = struct {
    answer_position: AnswerPosition,
};

/// A lasting handle to an object, one that can outlive the session you found it
/// in. It's a pair: the peer locator says where the object lives, and the
/// swiss-number says which object. Two sturdyrefs are equal when both halves
/// match.
pub const SturdyRef = struct {
    peer: PeerLocator,
    swissnum: []const u8,
};

/// A broken reference's reason. The same shape as a promise's `BreakReason` and
/// an `error` argument's payload, a borrowed-or-owned message string, so it is
/// that one type under a name that reads at the `Reference.broken` use site. The
/// borrowed view already collapses all three to one `view.records.BreakReason`.
pub const BrokenRef = BreakReason;

pub const Reference = union(enum) {
    near: NearRef,
    far: FarRef,
    routed: RoutedRef,
    promise: PromiseRef,
    // Boxed, like `Argument.handoff`, and for the same reason. A `SturdyRef` is a
    // `PeerLocator` plus a swissnum, ~72 bytes, so inline it sets the width of the
    // whole union: every `near`/`far`/`promise`/`broken` `Reference`, the common
    // arms, and a value type stored in session tables under the per-session
    // footprint budget, would carry ~48 bytes it never uses, just to keep the rare
    // sturdy arm inline. An *owned* `Reference` is only ever minted from the wire
    // through `view.toOwned`, which already holds an allocator and already dupes the
    // peer and swissnum, so the box costs one `create` there and one `destroy` in
    // `freeReference`, and nothing else pays for it. The borrowed `view.Reference`
    // keeps its `sturdy` inline: it never allocates, so the boxing is owned-side only.
    sturdy: *const SturdyRef,
    broken: BrokenRef,

    /// The raw wire position this reference names: a near export's
    /// `export_position` or a far import's `import_position`, collapsed to the
    /// one `u64` integer space they share on the wire. Null for a reference that
    /// names no wire position (routed / promise / sturdy / broken). This is the escape hatch
    /// for code that needs the bare integer. Prefer `exportPosition`
    /// when you mean "the local export this names," so the type keeps an import
    /// id out of an export-keyed lookup.
    pub fn position(self: Reference) ?u64 {
        return switch (self) {
            .near => |near| near.export_position.int(),
            .far => |far| far.import_position.int(),
            else => null,
        };
    }

    /// The local export position this reference names, but only when it is a
    /// `.near` export this peer hosts, typed, so it cannot be mistaken for a
    /// partner-named import position. A resolver-export lookup must use this, never
    /// `position`: a resolver callback always targets one of our `.near`
    /// exports, and keying an export-indexed map on a `.far` import position (the same
    /// integer space) would let a coincidental collision misclassify an ordinary
    /// deliver as a resolver callback. The type makes that misuse a compile
    /// error.
    pub fn exportPosition(self: Reference) ?ExportPosition {
        return switch (self) {
            .near => |near| near.export_position,
            else => null,
        };
    }
};

pub const Argument = union(enum) {
    bytes: []const u8,
    symbol: []const u8,
    reference: Reference,
    @"error": BreakReason,
    /// This one is boxed, and here's why. A handoff payload is about 160 bytes,
    /// and a handoff almost never shows up as an argument. If we stored it inline,
    /// every `Argument` would be 160 bytes wide, so a plain integer in a deliver
    /// list would carry the weight of a handoff arm it never uses. Boxing it means
    /// we only pay an allocation when a handoff genuinely appears as an argument.
    /// `cloneArgument` and `freeArgument` own the box. The borrowed `view.Argument`
    /// keeps its handoff inline, since it borrows wire bytes and never allocates.
    /// In an owned tree the box must live on the message's allocator, because
    /// `freeArgument` destroys it there. A stack-boxed handoff is legal only
    /// behind `Peer.sendBorrowed`, which re-boxes it onto the heap when it
    /// keeps the tree.
    handoff: *const Handoff,
    string: []const u8,
    integer: i64,
    boolean: bool,
    list: []const Argument,
    void: void,
    float64: f64,
    set: []const Argument,
    tagged: Tagged,
    keyword: []const u8,
    /// An OCapN Integer whose magnitude is outside `i64` (Model.md § Integer:
    /// the Integer is arbitrary-precision). The `integer` arm above is the fast
    /// path for the `i64` range. Decode produces this arm only when the value
    /// cannot be an `integer`, so the two arms never spell the same arithmetic
    /// value and `BigInteger` equality stays bytewise.
    big_integer: BigInteger,
    /// An OCapN Struct: an unordered collection of (String key, Value) entries
    /// (Model.md § Struct). Keys are Strings, non-Equal to one another. The wire
    /// order does not matter for equality, so two structs are Equal when each key
    /// in one is present in the other with an Equal value
    /// (`equality.structsEqualDepth`). A struct may round-trip into a different
    /// key order and stay Equal. Note: OCapN Undefined is the `.void` arm above,
    /// the `<void>` record Goblins uses for the unspecified value. OCapN Null has
    /// no settled wire encoding and is refused at decode (ADR-0005).
    @"struct": []const StructEntry,
};

/// One (key, value) pair of an OCapN `Argument.@"struct"`. The key is a String.
pub const StructEntry = struct {
    key: []const u8,
    value: Argument,

    /// The caller supplies disposable key views. Only the views change
    /// order, so entries and their values stay in the author's order.
    pub fn uniqueKeys(keys: [][]const u8) bool {
        if (keys.len < 2) return true;
        for (keys[1..], 0..) |key, i| {
            switch (std.mem.order(u8, keys[i], key)) {
                .lt => continue,
                .eq => return false,
                .gt => break,
            }
        } else return true;
        std.mem.sort([]const u8, keys, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (keys[1..], 0..) |key, i| {
            if (std.mem.eql(u8, keys[i], key)) return false;
        }
        return true;
    }
};

/// An arbitrary-precision OCapN Integer outside the `i64` range, as a sign
/// plus its canonical decimal magnitude. Decimal digits are what Syrup already
/// carries on the wire and what the Cap'n Proto codec stores as its digits
/// data, so both codecs borrow this representation without converting and the
/// zero-copy view stays zero-copy. Canonical means non-empty ASCII `0-9` with
/// no leading zero, and a magnitude that does not fit `i64`, both enforced
/// where bytes are parsed, so two equal arithmetic values are always the same
/// bytes and `equality.argumentsEqual` compares without arithmetic.
pub const BigInteger = struct {
    negative: bool,
    /// Canonical decimal magnitude: ASCII digits, no leading zero, magnitude
    /// outside `i64`.
    digits: []const u8,

    /// Whether this value satisfies the type's invariant: a non-empty
    /// no-leading-zero ASCII decimal magnitude outside the `i64` range. Codecs
    /// refuse a non-canonical value symmetrically (on decode it is a malformed
    /// frame, on encode an unsupported argument), so canonical bytes are the
    /// only bytes that ever cross the wire and bytewise equality stays
    /// arithmetic equality.
    pub fn isCanonical(self: BigInteger) bool {
        if (self.digits.len == 0 or self.digits[0] == '0') return false;
        for (self.digits) |d| {
            if (d < '0' or d > '9') return false;
        }
        // More than 20 digits cannot fit u64, so it is certainly outside i64.
        const magnitude = std.fmt.parseInt(u64, self.digits, 10) catch return true;
        const max_positive: u64 = @intCast(std.math.maxInt(i64));
        // minInt(i64)'s magnitude is one past maxInt and representable only
        // when negative, so the negative arm's floor sits one higher.
        if (self.negative) return magnitude > max_positive + 1;
        return magnitude > max_positive;
    }
};

/// One arbitrary-precision OCapN Integer. Values in the `i64` range use the
/// compact arm. Larger magnitudes borrow or own canonical decimal digits.
pub const Integer = union(enum) {
    integer: i64,
    big_integer: BigInteger,

    pub fn eql(a: Integer, b: Integer) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .integer => |value| value == b.integer,
            .big_integer => |big| big.negative == b.big_integer.negative and
                std.mem.eql(u8, big.digits, b.big_integer.digits),
        };
    }
};

pub const Resolution = union(enum) {
    fulfill: Argument,
    @"break": BreakReason,

    /// The same-peer promise a fulfillment names, or null for every other
    /// resolution.
    pub fn promiseAnswer(self: Resolution) ?AnswerPosition {
        return switch (self) {
            .fulfill => |value| if (value == .reference and value.reference == .promise)
                value.reference.promise.answer_position
            else
                null,
            .@"break" => null,
        };
    }
};

comptime {
    // The handoff arm of `Argument`/`Resolution` is boxed (`*Handoff`) so the
    // common arm sets the struct size; un-boxing it would balloon every
    // element of a deliver's args. These ceilings make that a build failure,
    // not a measurement. The borrowed view twins carry their own bounds in
    // `test/model/model_test.zig`.
    std.debug.assert(@sizeOf(Argument) <= 40);
    std.debug.assert(@sizeOf(Resolution) <= 48);
    std.debug.assert(@sizeOf(Reference) <= 32);
}

pub const BreakReason = struct {
    message: []const u8,
};

pub const Tagged = struct {
    tag: []const u8,
    value: []const Argument,
};

/// Why a session tore down (`abort`): the closed set of reasons and a reason
/// paired with a human-readable message.
pub const AbortKind = abort_types.AbortKind;
pub const AbortReason = abort_types.AbortReason;

pub const Deliver = struct {
    target: Reference,
    args: []const Argument,
    answer: ?AnswerPosition = null,
    resolve_me_desc: ?Reference = null,
    /// Next deliver subscribes inline. A resolver-free, answer-free deliver
    /// is the neutral representation of next op:deliver-only.
    listen_mode: ListenMode = .shortening_or_settling,
};

/// Which promise transition an `op:listen` asks to observe. The current OCapN
/// proposal assigns these exact integers on the next-profile wire. V1.0 keeps
/// its Boolean `wants-partial?` operand and is translated at the codec edge.
pub const ListenMode = enum(u2) {
    shortening_only = 1,
    settling_only = 2,
    shortening_or_settling = 3,

    pub fn fromInt(value: u64) ?ListenMode {
        return switch (value) {
            1 => .shortening_only,
            2 => .settling_only,
            3 => .shortening_or_settling,
            else => null,
        };
    }

    pub fn wantsShortening(self: ListenMode) bool {
        return self != .settling_only;
    }

    pub fn wantsSettling(self: ListenMode) bool {
        return self != .shortening_only;
    }

    pub fn fromV1_0WantsPartial(wants_partial: bool) ListenMode {
        return if (wants_partial) .shortening_or_settling else .settling_only;
    }

    pub fn toV1_0WantsPartial(self: ListenMode) ?bool {
        return switch (self) {
            .shortening_only => null,
            .settling_only => false,
            .shortening_or_settling => true,
        };
    }
};

pub const Resolve = struct {
    answer: AnswerPosition,
    resolution: Resolution,
};

pub const GcExport = struct {
    positions: []const u64,
    deltas: []const u64,
};

pub const GcAnswer = struct {
    positions: []const u64,
};

/// The three-party handoff payloads (`handoff`): the gifter's signed give and
/// the recipient's redemption of it (ADR-0039).
pub const HandoffGive = handoff_types.HandoffGive;
pub const HandoffReceive = handoff_types.HandoffReceive;
pub const Handoff = handoff_types.Handoff;
pub const handoff_gift_id_bytes = handoff_types.gift_id_bytes;

pub const StartSession = struct {
    /// Optional for one reason: this type is also what a decoded hello
    /// materializes into, and a partner may name a version this build does
    /// not know. Outbound it is always set because the version is ours to choose,
    /// and the encoders refuse a null they could not have produced.
    /// `session.validate` is the one place that decides an unknown version is
    /// unacceptable, and it reads this shape and the borrowed view's
    /// identically because they agree.
    captp_version: ?CaptpVersion,
    session_pubkey: SessionPubkey,
    acceptable_location: PeerLocator,
    acceptable_location_sig: LocationSig,
};

pub const Listen = struct {
    target: Reference,
    listener: Reference,
    mode: ListenMode,
};

pub const Get = struct {
    receiver: Reference,
    field: []const u8,
    answer: AnswerPosition,
};

pub const Index = struct {
    receiver: Reference,
    index: Integer,
    answer: AnswerPosition,
};

pub const Untag = struct {
    receiver: Reference,
    tag: []const u8,
    answer: AnswerPosition,
};

/// If you hand this to an owning sink like `Peer.send`, every slice in it must
/// be owned by that peer's allocator. Otherwise use `Peer.sendBorrowed`.
pub const Message = union(enum) {
    deliver: Deliver,
    resolve: Resolve,
    gc_export: GcExport,
    gc_answer: GcAnswer,
    start_session: StartSession,
    abort: AbortReason,
    listen: Listen,
    get: Get,
    index: Index,
    untag: Untag,
};

pub const MessageKind = struct {
    tag_name: []const u8,
    model_name: []const u8,
};

pub const message_kinds = [_]MessageKind{
    .{ .tag_name = "deliver", .model_name = "Deliver" },
    .{ .tag_name = "resolve", .model_name = "Resolve" },
    .{ .tag_name = "gc_export", .model_name = "GcExport" },
    .{ .tag_name = "gc_answer", .model_name = "GcAnswer" },
    .{ .tag_name = "start_session", .model_name = "StartSession" },
    .{ .tag_name = "abort", .model_name = "Abort" },
    .{ .tag_name = "listen", .model_name = "Listen" },
    .{ .tag_name = "get", .model_name = "Get" },
    .{ .tag_name = "index", .model_name = "Index" },
    .{ .tag_name = "untag", .model_name = "Untag" },
};

/// Bind a satellite kind registry to `Message` at compile time: assert that
/// `Registry`'s fields mirror `Message`'s arms by name and order. Each registry
/// that restates the message-kind set (the engine's `EventKind`, the Cap'n
/// Proto wire `Kind`) calls this so a new `Message` arm cannot land without
/// its mirror. The wire ids stay explicit (they are external contracts, not
/// derivations). This only forbids the set from drifting. `Registry` may be
/// an `enum` or a `union` so the same assert covers `view.Body` too.
pub fn assertMirrorsMessageKinds(comptime Registry: type) void {
    const arms = @typeInfo(Message).@"union".field_names;
    const mirror = switch (@typeInfo(Registry)) {
        .@"enum" => |info| info.field_names,
        .@"union" => |info| info.field_names,
        else => @compileError("kind registry must be an enum or union"),
    };
    if (arms.len != mirror.len)
        @compileError("kind registry arity drifted from model.Message");
    inline for (arms, mirror) |arm_name, field_name| {
        if (!std.mem.eql(u8, arm_name, field_name))
            @compileError("kind registry must mirror model.Message arm '" ++
                arm_name ++ "' in order, found '" ++ field_name ++ "'");
    }
}

// The owned (`model.*`) and borrowed (`model.view.*`) shapes of one wire
// value stay arm-for-arm mirrored without a dedicated assertion: `fromOwned`
// switches exhaustively over the owned arms and must produce a view arm for
// each, and `toOwned` does the reverse, so an arm added to either shape alone
// is a compile error in the projection rather than a drift.

/// Bind a wire kind registry to a model union by *set*: every arm name appears
/// on both sides and the counts match, without pinning the order. This is the
/// order-independent sibling of `assertMirrorsMessageKinds`, for the one pair
/// whose orders legitimately differ: a wire enum's discriminants are an external
/// contract, and the Cap'n Proto `ArgKind` numbers `@"struct"` and `big_integer`
/// in wire order, not the order `model.Argument` declares them. So only the set
/// is asserted. A new `Model` arm without its registry field (or the reverse) is
/// a compile error, so the two cannot drift apart even though neither derives
/// from the other. Equal arity plus every model arm matched proves the bijection,
/// since names are unique within each type.
pub fn assertKindSetMatches(comptime Model: type, comptime Registry: type) void {
    const arms = @typeInfo(Model).@"union".field_names;
    const fields = switch (@typeInfo(Registry)) {
        .@"enum" => |info| info.field_names,
        else => @compileError("kind registry must be an enum"),
    };
    if (arms.len != fields.len)
        @compileError("kind registry arity drifted from " ++ @typeName(Model));
    inline for (arms) |arm_name| {
        comptime var found = false;
        inline for (fields) |field_name| {
            if (std.mem.eql(u8, arm_name, field_name)) found = true;
        }
        if (!found)
            @compileError(@typeName(Model) ++ " arm '" ++ arm_name ++
                "' has no matching " ++ @typeName(Registry) ++ " field");
    }
}
