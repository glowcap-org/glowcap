//! Syrup codec barrel.
//!
//! Syrup is the byte-record format, the self-delimiting alternative to Cap'n
//! Proto. It carries the same `model.Message` tree as length-prefixed records
//! (`<...>`), lists (`[...]`), symbols, strings, and integers. The encode half
//! lives in `encode` (`encodeMessage` and the `write*` primitives beneath it)
//! and the decode half lives in `decode` (`decodeBody` and `decodeOwned`,
//! which is `decodeBody` followed by `model.view.Body.toOwned`). `errors.zig`
//! holds the error sets both halves use, `ops.zig` the wire op symbols, and
//! `codec.capnp` is the word-aligned counterpart.
//!
//! As everywhere in the codec layer, this only describes and routes bytes. It
//! holds no session authority. Every frame the decoder reads is untrusted,
//! so the length math on each prefix is checked and the recursive readers
//! stop at a fixed nesting bound, which means a deeply nested frame fails
//! loudly instead of running off the stack.

const errors = @import("errors.zig");
pub const decode = @import("decode.zig");
pub const encode = @import("encode.zig");
pub const canonical = @import("canonical.zig");
pub const render = @import("render.zig");
const signing = @import("signing.zig");

pub const Error = errors.Error;
pub const WalkError = errors.WalkError;
pub const EncodeError = errors.EncodeError;

pub const decodeBody = decode.decodeBody;
pub const decodeBodyForProfile = decode.decodeBodyForProfile;
pub const decodeBodyInto = decode.decodeBodyInto;
pub const headGivesRoomBack = decode.headGivesRoomBack;
pub const decodeOwned = decode.decodeOwned;
pub const readLocatorOwned = decode.readLocatorOwned;
pub const readLocatorView = decode.readLocatorView;
pub const decodeSignedHandoffGiveOwned = decode.decodeSignedHandoffGiveOwned;
pub const readSignedHandoffGiveView = decode.readSignedHandoffGiveView;

pub const encodeMessage = encode.encodeMessage;
pub const encodeMessageForProfile = encode.encodeMessageForProfile;
pub const encodeBody = encode.encodeBody;
pub const encodeBodyForProfile = encode.encodeBodyForProfile;
/// Sizes an outbound tree's values during the session's admission walk, so
/// `encodeBodyForProfile` reads the tree once (`meter.zig`).
pub const meter: ?type = @import("meter.zig");
pub const canonicalLocationSignedBytes = canonical.canonicalLocationSignedBytes;
pub const canonicalLocationSignedBytesRaw = canonical.canonicalLocationSignedBytesRaw;
pub const canonicalHandoffGiveSignedBytes = canonical.canonicalHandoffGiveSignedBytes;
pub const canonicalHandoffGiveViewSignedBytes = canonical.canonicalHandoffGiveViewSignedBytes;
pub const canonicalHandoffReceiveSignedBytes = canonical.canonicalHandoffReceiveSignedBytes;
pub const canonicalHandoffReceiveViewSignedBytes = canonical.canonicalHandoffReceiveViewSignedBytes;
pub const handoffGiveRecordBytesRawLocation = canonical.handoffGiveRecordBytesRawLocation;
pub const wrapSignedHandoffGive = canonical.wrapSignedHandoffGive;
pub const signedHandoffGiveEnvelope = canonical.signedHandoffGiveEnvelope;
pub const encodePeerLocatorRecord = signing.encodePeerLocatorRecord;

/// Checked syntax shared by application and storage record grammars. These
/// primitives encode/decode values without interpreting CapTP messages.
pub const RecordSyntax = struct {
    const syntax = @import("decode/syntax.zig");
    const scalar = @import("scalar.zig");
    pub const readByte = syntax.readByte;
    pub const readSymbol = syntax.readSymbol;
    pub const readString = syntax.readString;
    pub const readInteger = syntax.readInteger;
    pub const readPositiveInt = syntax.readPositiveInt;
    pub const readBytes = syntax.readBytes;
    pub const readBool = syntax.readBool;
    pub const expectEnd = syntax.expectEnd;
    pub const beginRecord = scalar.beginRecord;
    pub const endRecord = scalar.endRecord;
    pub const beginList = scalar.beginList;
    pub const endList = scalar.endList;
    pub const writeSymbol = scalar.writeSymbol;
    pub const writePositiveInt = scalar.writePositiveInt;
    pub const writeBytes = scalar.writeBytes;
    pub const byteStringSize = scalar.byteStringSize;
    pub const writeBool = scalar.writeBool;
};
