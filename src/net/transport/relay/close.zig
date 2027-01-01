//! The WebSocket close handshake: what this endpoint still reads and writes once either side has said Close.

const protocol = @import("../../websocket.zig").client_protocol;
const connection = @import("../../connection.zig");
const multiplexed_resident = @import("../../multiplexed_resident.zig");

/// `closed` is the partner's Close frame. `ended` is the end of the stream at a
/// frame boundary without one.
pub const ReadProgress = enum { closed, ended, wait_read, wait_write, failed };

/// Discard application data that was already in flight when this endpoint
/// sent Close, while still validating frames and answering control traffic.
/// One call performs at most one socket fill. Resident buffers bound work and
/// memory even when a peer keeps transmitting during shutdown. Once this
/// endpoint has sent Close, a reply that cannot be written is dropped with its
/// noted failure, and the partner's Close or the end of its stream decides.
/// The partner's Close reports `closed` and a stream that ends at a frame
/// boundary reports `ended`.
pub fn drainAfterLocalClose(rs: anytype) ReadProgress {
    const r = rs.source.reader;
    var filled = false;
    while (true) {
        switch (rs.receive) {
            .open => {},
            .ended => return .ended,
            .partner_closed => return .closed,
        }
        if (rs.remaining > 0) {
            const available = r.buffered();
            if (available.len == 0) {
                if (filled) return .wait_read;
                filled = true;
                switch (rs.source.tryFill() catch {
                    rs.noteSourceFailure(error.ReadFailed);
                    return .failed;
                }) {
                    .progress => continue,
                    .would_block => return .wait_read,
                    .closed => {
                        rs.noteFailure(error.Truncated);
                        return .failed;
                    },
                }
            }
            const n: usize = @intCast(@min(@as(u64, available.len), rs.remaining));
            r.toss(n);
            rs.remaining -= n;
            continue;
        }

        const buffered = r.buffered();
        const parsed = (protocol.parseHeaderBytes(buffered) catch |err| {
            rs.noteFrameFailure(err);
            return .failed;
        }) orelse {
            if (filled) return .wait_read;
            filled = true;
            switch (rs.source.tryFill() catch {
                rs.noteSourceFailure(error.ReadFailed);
                return .failed;
            }) {
                .progress => continue,
                .would_block => return .wait_read,
                .closed => {
                    if (r.bufferedLen() != 0) {
                        rs.noteFailure(error.Truncated);
                        return .failed;
                    }
                    rs.receive = .ended;
                    return .ended;
                },
            }
        };
        const body_len = protocol.controlPayloadLen(parsed.frame);
        if (buffered.len < parsed.header_len + body_len) {
            if (filled) return .wait_read;
            filled = true;
            switch (rs.source.tryFill() catch {
                rs.noteSourceFailure(error.ReadFailed);
                return .failed;
            }) {
                .progress => continue,
                .would_block => return .wait_read,
                .closed => {
                    rs.noteFailure(error.Truncated);
                    return .failed;
                },
            }
        }
        r.toss(parsed.header_len);
        const body = r.buffered()[0..body_len];
        const step = rs.applyFrame(parsed.frame, body, .staged) catch |err| {
            rs.noteFrameFailure(err);
            return .failed;
        };
        r.toss(body_len);
        if (rs.source.hasPendingWrite()) {
            // The drain runs once our Close is done, so a hard flush failure drops its bytes and reports 0.
            if (tryFlush(rs) == multiplexed_resident.would_block) return .wait_write;
        }
        if (step == .closed) return .closed;
    }
}

/// Admit a data frame only while both halves are open. RFC 6455 section
/// 5.5.1 forbids one once either half has started the close handshake, and
/// after an end of stream no partner reads it. A refusal notes `Closed`.
pub fn admitData(rs: anytype) error{WriteFailed}!void {
    if (rs.receive == .open and rs.local_close == .none) return;
    rs.noteFailure(error.Closed);
    return error.WriteFailed;
}

/// Stage the echo of the partner's Close as our Close. A write the source
/// refuses drops every pending byte, not only the echo, with the failure it
/// noted. That is right because after the partner's Close every pending
/// byte is a courtesy. An encoding failure is the stream's own.
pub fn stageEcho(rs: anytype, body: []const u8) error{WriteFailed}!void {
    rs.stageFrame(.close, body) catch |err| switch (err) {
        error.WriteFailed => {
            dropCourtesy(rs);
            rs.local_close = .done;
        },
        else => {
            rs.noteFailure(err);
            return error.WriteFailed;
        },
    };
}

/// Flush without parking. Returns the source's result, or 0 once
/// `ownsFailedFlush` has dropped bytes whose hard failure is not the stream's.
pub fn tryFlush(rs: anytype) isize {
    const result = rs.source.tryFlush();
    if (result >= 0 or result == multiplexed_resident.would_block) return result;
    return if (ownsFailedFlush(rs)) result else 0;
}

/// What a hard flush failure means, for every door that flushes. Returns
/// whether the failure is the stream's, noted on it. After the partner's
/// Close nothing written is read, and once our Close is done every later
/// byte is a reply, so every pending byte is a courtesy and is dropped. A
/// pending Close of ours is dropped with the bytes ahead of it. Its write
/// follows a failure the stream already holds, and is otherwise held as
/// `lost_close` while the stream reads on. On a session that is not closing
/// the failure is the stream's.
pub fn ownsFailedFlush(rs: anytype) bool {
    if (rs.receive == .partner_closed or rs.local_close == .done) {
        dropCourtesy(rs);
        return false;
    }
    if (rs.local_close == .pending) {
        rs.source.dropPendingWrite();
        rs.local_close = .done;
        if (rs.failure == null) {
            rs.lost_close = rs.source.takeFailure() orelse .init(error.WriteFailed);
            return false;
        }
    }
    rs.noteSourceFailure(error.WriteFailed);
    return true;
}

/// A Close that is `pending` while the source has nothing pending has left,
/// so it is done. `stageFrame` asks before it stages anything and `tryClose`
/// asks once its flush has emptied the source, so no flush door needs a hook.
pub fn observeCloseLeft(rs: anytype) void {
    if (rs.local_close == .pending and !rs.source.hasPendingWrite()) rs.local_close = .done;
}

/// Drop every pending byte with the failure the source noted. A Close of
/// ours still among them is dropped too, so it is done.
fn dropCourtesy(rs: anytype) void {
    rs.source.dropPendingWrite();
    if (rs.local_close == .pending) rs.local_close = .done;
    // tolerant: every dropped byte is a reply or goodbye whose loss changes no outcome, or bytes a partner that sent Close will not read.
    _ = rs.source.takeFailure();
}

/// Advance the explicit close transaction without parking the provider
/// reactor. Application writes reserve enough buffer for this one control
/// frame, so staging the close cannot flush or allocate. Every flush door,
/// this one included, gives a hard failure to `ownsFailedFlush`. The close
/// fails with a lost Close first if the stream ends without the partner's
/// Close or a read fails. Once the partner's Close is read, the transport's
/// goodbye is a courtesy too.
pub fn tryClose(rs: anytype) connection.CloseProgress {
    if (rs.local_close == .none) {
        // tolerant: writeFrame records its cause on the stream before returning.
        rs.writeFrame(.close, &.{}) catch return .failed;
    }
    const flushed = tryFlush(rs);
    if (flushed == multiplexed_resident.would_block) return .wait_write;
    if (flushed < 0) return .failed;
    if (rs.hasPendingWrite()) return .wait_write;
    observeCloseLeft(rs);

    if (rs.receive != .partner_closed) switch (drainAfterLocalClose(rs)) {
        .closed => {},
        .ended => if (rs.lost_close != null) {
            failLostCloseFirst(rs);
            return .failed;
        },
        .wait_read => return .wait_read,
        .wait_write => return .wait_write,
        .failed => {
            failLostCloseFirst(rs);
            return .failed;
        },
    };
    return switch (rs.source.tryShutdown() catch {
        // tolerant: a goodbye that cannot be written or the transport's own goodbye that cannot be read changes nothing, since the partner's Close or the end of its stream decided the close clean.
        dropCourtesy(rs);
        return .complete;
    }) {
        .complete => .complete,
        .wait_read => .wait_read,
        .wait_write => .wait_write,
    };
}

/// The failed write of this endpoint's Close is the first failure of a
/// close that the drain then failed or found no partner Close for, or that
/// was destroyed undecided. It is held only while the stream holds no
/// failure, so any failure here is later.
pub fn failLostCloseFirst(rs: anytype) void {
    if (rs.lost_close) |lost| {
        var primary = lost;
        if (rs.failure) |later| primary.noteChain(later);
        rs.failure = primary;
        rs.lost_close = null;
    }
}
