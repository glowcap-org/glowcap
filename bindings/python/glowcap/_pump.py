"""Internal: the byte-fed embedder pump choreography over the host
(``libglowcap_host``).

Owns the connection byte path the embedder contract leaves to the binding:
read raw bytes off the transport, hand them to the core's stream delimiter
``glowcap_host_session_feed_bytes`` (which owns framing), drain the host's
action queue, and write what ``take_outbound`` drains: plus the keyed
handshake, the feed-refusal path (``last_abort``), and the end of the partner's
stream: what the Host queued is written, then ``transport_closed`` reports the
end to the core. Session methods wrap these through
binding-internal seams (``raw`` / ``host`` / …). CapTP verbs stay
in :mod:`glowcap._session`.

Reading and writing are separate tasks: the session's writer
(:mod:`glowcap._session.writer`) performs every write. The core bounds each
session's outbound queue and refuses input past its high-water mark, so the
reader needs no second bound of its own.
"""

from __future__ import annotations

import asyncio
import ctypes

from . import _constants as _abi
from ._errors import (
    AbortDetail,
    GlowcapError,
    PartnerAbort,
    _abort_domain_label,
    _check_host,
    _host_error,
    _retain_cleanup_failure,
)
from ._ffi_host import _host
from ._ffi_ocapn import _byte_buf, _copy_managed_frame, _LastAbort
from ._lifecycle import _lifecycle_closed

_OK = _abi.OK
_WOULD_BLOCK = _abi.WOULD_BLOCK
_ERR_CLOSED = _abi.ERR_CLOSED


async def _run_handshake(session) -> None:
    # Drive a freshly opened connection's keyed handshake to an open session.
    # The signed op:start-session was encoded by the open; its FLUSH is on the
    # action queue, so the drain puts it on the wire first. The core stops
    # consuming at the frame that opens the session, so a fast partner's
    # application frames coalesced behind start-session stay buffered until
    # the Host-owned resume step: otherwise a pipelined fetch would answer
    # before the object it names exists. Abandonment on failure stays on
    # Session._establish.
    await session.host.kick_actions()
    while not session.session_open:
        chunk = await session.transport.read()
        if chunk is None:
            raise GlowcapError(_ERR_CLOSED, "connection closed during the OCapN handshake")
        await _feed(session, chunk)


async def _serve_loop(session) -> None:
    failure: BaseException | None = None
    lost_frame = False
    write_remaining = False
    try:
        await _resume_feed(session)
        while True:
            if session.released or session.close_delivered:
                break
            chunk = await session.transport.read()
            if chunk is None:
                # The partner ended only its own direction, so what the Host
                # queued for it can still be written. Then leave the read loop,
                # report transport closure and retire the wrapper below.
                # Returning here would resolve serve() while the Host still
                # indexed a dead session.
                await _write_queued_output(session)
                break  # clean EOF
            if session.close_delivered:
                break
            await _feed(session, chunk)
    except BaseException as error:
        if not session.close_delivered and not session.is_closing:
            session.record_wire_failure(error)
            failure = error
        elif isinstance(error, asyncio.CancelledError) or session.close_cancelled:
            # A cancelled read says nothing about the channel, and a cancelling
            # close owes no output, so this error is not the close's. A frame
            # still unwritten is decided by its own write.
            write_remaining = True
        else:
            # Under a finishing close, the output it loses decides whether this
            # read cost anything.
            lost_frame = session.record_read_failure(error)

    if write_remaining:
        try:
            await _write_queued_output(session)
        except BaseException as error:
            # This wait ended first, so the close below can cut the write off.
            lost_frame = session.record_read_failure(error)

    # Preserve a feed/read failure as primary, and keep what teardown reports
    # after it as its consequence. On a clean EOF, what the core reports about
    # the lost wire is itself the serve failure; it must not look like a
    # successful end of stream.
    # A delivered CLOSE already retired the session, and its writer owns the
    # transport close, so serve() returns once that writer has released it. A
    # failed read shows a waiting write cannot finish, so nothing waits for it.
    if session.close_delivered and not lost_frame:
        await session.writer_exited()
    elif not session.released:
        was_closing = session.is_closing
        session.closing_flag = True
        # The report queues the CLOSE that carries a waiting close's result, so
        # drain it before the release drops the session's actions.
        report_transport_closed(session)
        session.host.signal_close_activity()
        try:
            await session.host.kick_actions()
        except BaseException as error:
            # An application close raises its own result, so under one this
            # error is lost: the first action that failed in the drain, or this
            # task's cancellation. The drain still ran every action it popped,
            # a failed write stays with the session that wrote, and what the
            # core discarded was recorded by the report above.
            if not was_closing:
                session.record_wire_consequence(error)
        session.close_transport()

    if failure is not None:
        raise failure
    session.raise_wire_failure()


def report_transport_closed(session) -> None:
    """Tell the core once that this session's transport is gone. The release
    calls this before it frees the handle, however the transport ended. The
    core retires the session whatever this returns, so teardown continues. The
    input or output it reports discarding is the consequence of an earlier
    failure, or the session's failure when it had none."""
    if session.transport_reported:
        return
    session.transport_reported = True
    msg = b"connection closed"
    buf, ptr = _byte_buf(msg)
    try:
        _check_host(_host.glowcap_host_session_transport_closed(session.raw, ptr, len(msg)))
    except GlowcapError as error:
        session.record_wire_consequence(error)


async def _write_queued_output(session) -> None:
    # Write everything the Host has queued. A taken frame can open the room
    # that queued work or held input waited for, so this ends only when a drain
    # leaves the writer nothing to do. The drain returns from its last look at
    # the action queue without suspending, so nothing can be queued between
    # that look and the caller's report of the closed transport. The close
    # deadline bounds the waits and stays armed for the transport close that
    # follows. A failed write or a passed deadline has recorded its cause and
    # released the session.
    session.arm_close_deadline()
    while True:
        await session.host.kick_actions()
        if session.released or session.close_delivered or not session.writing:
            return
        await session.written(session.request_flush())


async def _feed(session, chunk: bytes) -> None:
    # Feed inbound bytes to the core's stream delimiter: the session's
    # codec splits each complete frame off the front, both codecs, both
    # frame shapes, the frame cap enforced during the scan, and dispatches
    # it, then the actions the dispatch queued drain. The library owns the
    # unconsumed tail, a partial frame straddling two reads stays buffered
    # in the session, so one borrowed call moves the whole chunk (c_char_p
    # points at `chunk`'s own bytes, which the synchronous feed only reads).
    # The serve loop resumes any retained tail through _resume_feed. A
    # mid-feed close parks its C release; it drains the moment the feed returns.
    n = len(chunk)
    ptr = ctypes.cast(ctypes.c_char_p(chunk), ctypes.c_void_p) if n else None
    while True:
        if session.released:
            return
        input_was_closed = _input_already_closed(session)
        rc = _host.glowcap_host_session_feed_bytes(session.raw, ptr, n)
        session.host.drain_parked_releases()
        # The feed dispatched frames and may have advanced close-relevant
        # state even when it queued no action; wake any parked close driver.
        session.host.signal_close_activity()
        # Cancellation may seal ingress before its CLOSE action is delivered.
        # A pre-existing close barrier is not a new wire failure.
        if rc == _OK or (rc == _ERR_CLOSED and input_was_closed):
            break
        if rc == _WOULD_BLOCK:
            await _await_outbound_room(session)
            continue
        await _raise_feed_refusal(session, rc)
    await session.host.kick_actions()


async def _resume_feed(session) -> None:
    # Resume input the Host retained: frames held behind the handshake open,
    # or input held while the session sat at its outbound high-water mark
    # (a would-block waits for outbound room and retries). Packet-framed
    # sessions have no hidden tail.
    while True:
        if session.released:
            return
        input_was_closed = _input_already_closed(session)
        rc = _host.glowcap_host_session_resume_feed(session.raw)
        session.host.drain_parked_releases()
        session.host.signal_close_activity()
        # Cancellation may seal ingress before its CLOSE action is delivered.
        # A pre-existing close barrier is not a new wire failure.
        if rc == _OK or (rc == _ERR_CLOSED and input_was_closed):
            break
        if rc == _WOULD_BLOCK:
            await _await_outbound_room(session)
            continue
        await _raise_feed_refusal(session, rc)
    await session.host.kick_actions()


async def _await_outbound_room(session) -> None:
    # The core refused input until its outbound queue drains below the
    # high-water mark. Drain queued work into frames, then wait for the writer
    # to take them before the caller feeds again.
    await session.host.kick_actions()
    await session.written(session.request_flush())


def _input_already_closed(session) -> bool:
    # FINISH still admits input that can fail. Ask the core before dispatch,
    # only during local close, with call-scoped storage (memory ledger).
    if not session.is_closing:
        return False
    state = ctypes.c_uint32()
    rc = _host.glowcap_host_session_lifecycle_state(session.raw, ctypes.byref(state))
    if rc not in (_OK, _abi.ERR_TIMEOUT):
        _check_host(rc)
    return _lifecycle_closed(state.value) or state.value == _abi.LIFECYCLE_TERMINATING


async def _raise_feed_refusal(session, rc: int) -> None:
    # Capture last_error / last_abort before another verb can clobber them,
    # then run the shared action drain so the projected op:abort (and any
    # CLOSE/FAIL queued with it) leave through the same spine as a steady
    # FLUSH: not a private take_outbound path. The serve loop reports the
    # transport closed next, so the abort must be written first.
    refusal = _host_error(rc, placeholder=False)
    # The feed already failed. Publish its cause before diagnostic lookup or
    # abort delivery can fail and retire the Session on another task.
    session.record_wire_failure(refusal)
    try:
        refusal.abort = last_abort(session)
    except BaseException as error:
        _retain_cleanup_failure(refusal, error)
        session.record_wire_failure(error)
    try:
        await session.host.kick_actions()
        await session.written(session.request_flush())
    except BaseException as error:
        _retain_cleanup_failure(refusal, error)
        session.record_wire_failure(error)
        raise refusal from error
    raise refusal


def read_partner_abort(ptr) -> PartnerAbort | None:
    """Read the partner's retained ``op:abort`` from a live session handle, or
    ``None`` when none arrived. The first call reads the message length, and
    the second copies exactly that many bytes."""
    kind = ctypes.c_void_p()
    kind_len = ctypes.c_size_t()
    message_len = ctypes.c_size_t()
    rc = _host.glowcap_host_session_partner_abort(
        ptr, ctypes.byref(kind), ctypes.byref(kind_len), None, 0, ctypes.byref(message_len)
    )
    if rc == _WOULD_BLOCK:
        return None
    _check_host(rc)
    message = ctypes.create_string_buffer(message_len.value)
    _check_host(_host.glowcap_host_session_partner_abort(ptr, None, None, message, message_len.value, None))
    return PartnerAbort(
        kind=ctypes.string_at(kind.value, kind_len.value).decode(errors="replace") if kind.value else "",
        message=message.raw[: message_len.value].decode(errors="replace"),
    )


def last_abort(session) -> AbortDetail | None:
    """The typed cause of this CapTP session's most recent local dispatch
    failure, or ``None`` when none has been recorded. The flat per-feed
    error code names the failure family. This names the member. Errors
    raised by a refused feed carry it already as ``err.abort``."""
    if session.released:
        return None
    info = _LastAbort()
    rc = _host.glowcap_host_session_last_abort(session.raw, ctypes.byref(info))
    if rc == _WOULD_BLOCK:
        return None
    _check_host(rc)

    def text(ptr, length) -> str:
        return ctypes.string_at(ptr, length).decode(errors="replace") if ptr and length else ""

    return AbortDetail(
        domain=_abort_domain_label(info.domain),
        kind=text(info.kind_name, info.kind_name_len) if info.has_kind else None,
        message=text(info.message, info.message_len),
        error_name=text(info.error_name, info.error_name_len),
        abort_delivery_error_name=(
            text(info.abort_delivery_error_name, info.abort_delivery_error_name_len)
            if info.abort_delivery_error_name_len
            else None
        ),
        secondary_error_name=(
            text(info.secondary_error_name, info.secondary_error_name_len) if info.secondary_error_name_len else None
        ),
        secondary_error_count=info.secondary_error_count,
    )


async def flush_outbound(session) -> None:
    """Drain transport-ready prefix/payload vectors and write them in order.
    Only the session's writer calls this, so one drain runs at a time.

    The host owns whether a prefix is present: clear sessions return canonical
    outer framing, while sealed sessions return wire-ready payloads with an
    empty prefix. Binding-internal.
    """
    scratch = session.outbound_scratch
    try:
        while True:
            if session.released:
                return
            rc = _host.glowcap_host_session_take_outbound(
                session.raw,
                ctypes.byref(scratch.frame),
                scratch.prefix,
                len(scratch.prefix),
                ctypes.byref(scratch.prefix_len),
            )
            if rc == _WOULD_BLOCK:
                return
            _check_host(rc)
            frame = _copy_managed_frame(scratch.frame)
            # The taken frame can make room for work the Host held. This
            # starts the drain that runs it, so it never waits on the write.
            session.host.schedule_kick()
            if scratch.prefix_len.value:
                await session.transport.write(bytes(scratch.prefix[: scratch.prefix_len.value]))
            await session.transport.write(frame)
    except BaseException as error:
        # `take_outbound` transferred the frame and a failed/cancelled
        # write may have put only a prefix on the stream. The session is
        # no longer retryable; release it so every far vow settles closed.
        session.record_outbound_failure(error)
        session.close_transport()
        raise
