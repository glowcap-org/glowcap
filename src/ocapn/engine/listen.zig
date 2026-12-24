//! Listening on a far reference we hold: our side of CapTP `op:listen`, the
//! half that does no I/O.
//!
//! A partner can hand us a promise, usually a `desc:import-promise` in a
//! fulfill that an introducing session is proxying for a third party
//! (ADR-0039). The only way to learn how that promise settles is to ask, and
//! this is the verb that asks. It nominates an export of ours as the listener,
//! and the partner delivers the notification there as an `op:deliver` carrying
//! `['fulfill|'break, payload]`. The inbound classifier reads that deliver
//! through the session's resolver-export link and surfaces it as a semantic
//! `Resolve` on the answer this verb returns (ADR-0003). A caller therefore
//! observes a listen exactly as it observes the reply to a call.

const model = @import("model");
const session = @import("session");

const engine = @import("mod.zig");
const Peer = engine.Peer;

/// Ask the partner to tell us how `target` settles, and return
/// the outbound answer its settlement arrives on. Register a listener on that
/// answer (the vat's far vow, a host vow) to observe it.
///
/// `target` must be a `far` this session already holds. Any other reference
/// shape is refused `InvalidReference`: a `near` names an export of ours, whose
/// settlement is ours to decide, and a `promise`, `sturdy`, or `broken` names
/// nothing a partner could notify us about. A far promise that shortened onto
/// a promise of ours is ours to decide in the same way. A far *object* target
/// is legal.
/// CapTP answers a listen on a settled capability immediately, as glowcap's
/// own inbound handler does
/// (`pipeline.fireLiveObjectExportListener`).
///
/// Named cost: three POD rows in tables the session already owns, the listener
/// export, the outbound answer, and the resolver link binding them. On next,
/// a listen that finds no other consumer of the promise's listener also
/// takes one heap hold on the promise's import row
/// (`ImportRelease.prepareForListener`), so the partner cannot reuse the
/// position while the listen waits. The application's release of the promise
/// leaves on the wire when the listen settles or is given up. Outbound
/// answers carry no cap because the session mints them itself. The bound is the
/// application's own outstanding listens, the same bound an unanswered call
/// has. A claim owns one hold per promise row, and one given back with a
/// release owed waits for the drain, bounded as `Batch.listener` states. The
/// answer is a listen record (`AnswerCell.listen_record`) that never crosses
/// the wire, so no `op:gc-answers` names it. The rows leave when the listen settles or at
/// session teardown. A failed send rolls all of it back. The send itself adds
/// no per-message heap: the listen's two references are position-only and
/// move through `send`. A next promise whose earlier consumers all left still
/// has its listener armed while its row lives, and the answer adopts it with
/// its own hold, so no listen is sent.
pub fn listenOnFar(peer: *Peer, target: model.Reference) !session.OutboundAnswerTarget {
    const far = switch (target) {
        .far => |far| far,
        .near, .routed, .promise, .sturdy, .broken => return error.InvalidReference,
    };
    if (!peer.session_state.holdsImport(far.import_position)) return error.InvalidReference;
    const is_next_promise = peer.session_state.captp_version == .next;
    if (is_next_promise and far.kind != .promise) return error.InvalidReference;

    // The adopting path sends nothing, so nothing downstream refuses a session
    // that is not open. This check refuses it as `send` does.
    try peer.session_state.admitOpen();

    const settling_target = peer.session_state.promiseWirePosition(far.import_position);
    // The promise is this side's own now, whose settlement is ours to decide.
    if (peer.session_state.promiseShortenedToOwnPromise(settling_target)) return error.InvalidReference;
    if (is_next_promise and peer.session_state.promiseSettlingListenerUnconsumed(settling_target)) {
        // The partner still holds the listener an earlier consumer left
        // armed, so the answer adopts it and nothing reaches the wire.
        const answer = try peer.session_state.nominateListenRecord();
        errdefer peer.session_state.abandonOutboundAnswer(answer);
        _ = try peer.session_state.adoptPromiseSettlingListener(settling_target, answer);
        return peer.session_state.outboundAnswerTarget(answer) orelse unreachable;
    }
    const nomination = try peer.session_state.nominateResolverExport();
    errdefer peer.session_state.abandonResolverNomination(nomination);
    if (is_next_promise and !try peer.session_state.claimPromiseSettlingListener(
        settling_target,
        nomination.resolver_export,
        nomination.answer,
    ))
        return error.UnexpectedMessage;
    errdefer if (is_next_promise)
        peer.session_state.abandonPromiseSettlingListener(settling_target);

    try peer.send(.{
        .listen = .{
            .target = .{ .far = if (is_next_promise)
                model.FarRef.promise(settling_target.int())
            else
                far },
            // Project the mention from the authoritative slot rather than
            // hand-typing the kind (ADR-0006): the nomination reserved an object
            // row, and the render path reads that row.
            .listener = peer.session_state.exportReference(nomination.resolver_export).?,
            // Next already installed the one protocol-required shortening
            // listener when this remote promise arrived. This application
            // question adds only the one settling listener PR 282 permits.
            .mode = .settling_only,
        },
    });
    return peer.session_state.outboundAnswerTarget(nomination.answer) orelse unreachable;
}

/// Install the protocol-required shortening-only listener for one imported
/// remote promise. Its resolver is private session maintenance: callbacks are
/// consumed by inbound dispatch and never mint an application answer.
/// Production installs the listener through `inbound_shortening`'s prepare and
/// commit pair inside the dispatch transaction. This direct form is reached
/// only by tests that stage the listener before driving a scenario.
pub fn ensureShorteningListener(peer: *Peer, source: model.ImportPosition) !void {
    if (peer.session_state.captp_version != .next) return;
    const nomination = (try peer.session_state.nominateShorteningResolver(source)) orelse return;
    errdefer peer.session_state.abandonShorteningResolver(nomination);

    try peer.send(.{ .listen = .{
        .target = .{ .far = model.FarRef.promise(source.int()) },
        .listener = peer.session_state.exportReference(nomination.resolver_export).?,
        .mode = .shortening_only,
    } });
}
