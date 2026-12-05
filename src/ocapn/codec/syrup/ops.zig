//! The wire spelling of every record label and symbol two codec halves share:
//! the op symbol of each message-level `model.Message` kind and the labels the
//! encoder, decoder, signer, and meter read from here.

const std = @import("std");

const model = @import("model");

/// The wire op symbol for each message-level `model.Message` kind, the one
/// source both codec halves read so the encoder's `writeSymbol` and the
/// decoder's dispatch table cannot disagree on a name. The switch is
/// exhaustive over the message tag, so a new `model.Message` kind fails to
/// compile here until it is named, and the decoder (which builds its dispatch
/// over the same tag set) gains the entry in the same breath. `op:gc-exports`
/// is not a mechanical transform of the kind name, which is why the
/// mapping is explicit.
pub fn messageOp(comptime kind: std.meta.Tag(model.Message)) []const u8 {
    return switch (kind) {
        .abort => "op:abort",
        .deliver => "op:deliver",
        .resolve => "op:resolve",
        .gc_export => "op:gc-exports",
        .gc_answer => "op:gc-answers",
        .get => "op:get",
        .index => "op:index",
        .untag => "op:untag",
        .listen => "op:listen",
        .start_session => "op:start-session",
    };
}

/// The record labels and symbols the encoder, decoder, signer, and meter
/// share beyond the message ops, so no half repeats a spelling. Each is a
/// comptime string literal, so a use site holds no runtime value.
pub const deliver_only = "op:deliver-only";
pub const resolve_fulfill = "resolve:fulfill";
pub const resolve_break = "resolve:break";
pub const sig_envelope = "desc:sig-envelope";
pub const handoff_give = "desc:handoff-give";
pub const handoff_receive = "desc:handoff-receive";
pub const ocapn_peer = "ocapn-peer";
pub const sturdyref = "ocapn-sturdyref";
pub const desc_export = "desc:export";
pub const desc_answer = "desc:answer";
pub const desc_import_object = "desc:import-object";
pub const desc_import_promise = "desc:import-promise";
pub const user_record = "user-record";
pub const void_record = "void";
pub const keyword_record = "kw";
pub const error_record = "error";

/// The gcrypt s-expression symbols of a peer key and an Ed25519 signature.
pub const public_key = "public-key";
pub const ecc = "ecc";
pub const curve = "curve";
pub const ed25519 = "Ed25519";
pub const flags = "flags";
pub const eddsa = "eddsa";
pub const key_q = "q";
pub const sig_val = "sig-val";
pub const sig_r = "r";
pub const sig_s = "s";
