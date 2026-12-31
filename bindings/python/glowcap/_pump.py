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
from collections.abc import Callable

from . import _constants as _abi
from ._errors import AbortDetail, GlowcapError, PartnerAbort, _abort_domain_label, _check_host, _host_error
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
        try:
            chunk = await session.transport.read()
        except Exception as error:
            if not session.transport_close_started:
                report_transport_closed(session, _abi.TRANSPORT_READ_FAILED, error)
            session.raise_wire_failure()
            raise
        if chunk is None:
            if not session.transport_close_started:
                report_transport_closed(session, _abi.TRANSPORT_ENDED)
            session.raise_wire_failure()
            raise GlowcapError(_ERR_CLOSED, "connection closed during the OCapN handshake")
        await _feed(session, chunk)


async def _serve_loop(session) -> None:
    # This side lets the transport go, unless a read below finds that it ended.
    end = _abi.TRANSPORT_ABANDONED
    lost: BaseException | None = None
    cancelled: BaseException | None = None
    try:
        await _resume_feed(session)
        while not _input_over(session):
            try:
                chunk = await session.transport.read()
            except Exception as error:
                # This side's own close of the transport also ends a pending
                # read, and what that raises is no failure.
                if not session.transport_close_started:
                    end, lost = _abi.TRANSPORT_READ_FAILED, error
                break
            if chunk is None:
                if not session.transport_close_started:
                    end = _abi.TRANSPORT_ENDED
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
    except asyncio.CancelledError as error:
        end, cancelled = _abi.TRANSPORT_ABANDONED, error
    except BaseException as error:
        # This side's own close of the transport ends a wait on the session with
        # CLOSED, and that is no failure.
        if not session.transport_close_started or getattr(error, "code", None) != _ERR_CLOSED:
            session.record_wire_failure(error)

    # A delivered CLOSE retired the session, and the writer closes the
    # transport after its last frames, so only a failed read is news here.
    if not session.released and (end == _abi.TRANSPORT_READ_FAILED or not session.close_delivered):
        session.closing_flag = True
        session.arm_close_deadline()
        clean = report_transport_closed(session, end, lost)
        session.host.signal_close_activity()
        # The report queues the CLOSE that carries a waiting close's result, so
        # drain it before the release drops the session's actions.
        try:
            await session.host.drain_for(session)
        except asyncio.CancelledError as error:
            cancelled = error
        except BaseException as error:
            session.record_wire_consequence(error)
        if end == _abi.TRANSPORT_ABANDONED or not (clean and session.close_delivered):
            session.close_transport()
    # Any other end that lost nothing leaves a frame in flight to its own write.
    if not session.released:
        await session.writer_exited()
    if cancelled is not None:
        raise cancelled
    session.raise_wire_failure()


def report_transport_closed(session, end: int, lost: BaseException | None = None) -> bool:
    """Tell the Host how this session's transport ended, record the failure it
    names, and return whether it named none. ``lost`` is what the transport
    raised. The Host answers once. A write that fails after that is a failure of
    its own, or the consequence of an earlier one.

    A refused report is a defect of its caller. It is recorded, and the release
    reports again."""
    if session.transport_reported:
        if lost is not None:
            session.record_wire_consequence(lost)
        return False
    message = b"connection closed"
    _buf, ptr = _byte_buf(message)
    outcome = ctypes.c_uint32()
    rc = _host.glowcap_host_session_transport_closed(
        session.raw, ptr, len(message), end, int(session.frame_unwritten), ctypes.byref(outcome)
    )
    own: BaseException | None = None
    if rc != _OK:
        own = _host_error(rc)
    else:
        session.transport_reported = True
        if outcome.value == _abi.SESSION_END_CLEAN:
            return True
        if outcome.value in (_abi.SESSION_END_TRANSPORT_DISCARDED, _abi.SESSION_END_SESSION):
            own = session.host_failure()
        elif outcome.value != _abi.SESSION_END_TRANSPORT or lost is None:
            own = GlowcapError(_abi.ERR_INTERNAL, f"glowcap ABI returned unexpected session end {outcome.value}")
    for failure in (own, lost) if outcome.value == _abi.SESSION_END_SESSION else (lost, own):
        if failure is not None:
            session.record_wire_consequence(failure)
    return False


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
        await session.host.drain_for(session)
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
    await _give_input(session, lambda: _host.glowcap_host_session_feed_bytes(session.raw, ptr, n))


async def _resume_feed(session) -> None:
    # Resume input the Host retained: frames held behind the handshake open,
    # or input held while the session sat at its outbound high-water mark.
    # Packet-framed sessions have no hidden tail.
    await _give_input(session, lambda: _host.glowcap_host_session_resume_feed(session.raw))


async def _give_input(session, call: Callable[[], int]) -> None:
    # Make one call that gives the core input, again while the core asks for it
    # again, then drain what it queued. A session that ended refuses it, whoever
    # ended it, so nothing is asked first.
    while not _input_over(session):
        rc = call()
        session.host.drain_parked_releases()
        # The call dispatched frames and may have advanced close-relevant
        # state even when it queued no action; wake any parked close driver.
        session.host.signal_close_activity()
        if rc == _OK:
            break
        if rc == _WOULD_BLOCK:
            await _await_outbound_room(session)
        else:
            await _answer_feed_refusal(session, rc)
    await session.host.kick_actions()


def _input_over(session) -> bool:
    # A refused feed leaves one of these behind, so nothing reads after it.
    return session.released or session.close_delivered or session.transport_reported


async def _await_outbound_room(session) -> None:
    # The core refused input until its outbound queue drains below the
    # high-water mark. Drain queued work into frames, then wait for the writer
    # to take them before the caller feeds again.
    await session.host.drain_for(session)
    if not session.released:
        await session.written(session.request_flush())


def core_ended(session) -> bool:
    """Whether the core ended this session, though its CLOSE can still be
    queued. A finishing session has not ended. Only a failed drain asks."""
    state = ctypes.c_uint32()
    rc = _host.glowcap_host_session_lifecycle_state(session.raw, ctypes.byref(state))
    if rc not in (_OK, _abi.ERR_TIMEOUT):
        _check_host(rc)
    return _lifecycle_closed(state.value) or state.value == _abi.LIFECYCLE_TERMINATING


async def _await_memory(session) -> None:
    # The Host's one timer paces every retry. A release or a delivered CLOSE
    # ends the wait early.
    closed = session.close_delivered
    session.host._measure_memory_wait()
    await session.host.wait_for_retry(lambda: session.released or session.close_delivered != closed)


async def _refused(session, rc: int) -> tuple[GlowcapError, BaseException | None] | None:
    # What a refused feed or take means. None says that the Host had no memory for
    # the call and changed nothing, and that its next try has come. Any other
    # refusal ends the session, and the report of its transport names the failure,
    # never the refusal's code. Only a misused call is recorded here, because the
    # Host has no failure to name for it. Returns the refusal, and the error that
    # kept its cause from being read.
    refusal = _host_error(rc)
    try:
        abort = last_abort(session)
    except BaseException as error:
        return refusal, error
    if abort is None:
        if rc == _abi.ERR_INTERNAL:
            await _await_memory(session)
            return None
        if rc in (_abi.ERR_INVALID_ARGUMENT, _abi.ERR_NULL_POINTER):
            session.record_wire_failure(refusal)
    return refusal, None


async def _answer_feed_refusal(session, rc: int) -> None:
    # Returns for the caller to feed the same bytes again. For a session that is
    # over, write what the Host queued, such as its op:abort, before the report
    # that ends the session's output, then raise the failure the Host names. A
    # clean end means that the bytes arrived after it, and they are dropped.
    refused = await _refused(session, rc)
    if refused is None:
        return
    unread, lost = refused[1], None
    try:
        await _write_queued_output(session)
    except asyncio.CancelledError:
        raise
    except BaseException as error:
        # A writer that exited first recorded why, and CLOSED only repeats it.
        if getattr(error, "code", None) != _ERR_CLOSED:
            lost = error
    # A delivered CLOSE leaves the last frames and the report to the writer. The
    # failure the report names comes first, so what follows waits for it.
    if session.close_delivered and not session.released:
        await session.writer_exited()
    if not (session.released or session.close_delivered or session.transport_reported):
        report_transport_closed(session, _abi.TRANSPORT_ABANDONED)
    for own in (unread, lost):
        if own is not None:
            session.record_wire_consequence(own)
    session.raise_wire_failure()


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
    failure, or ``None`` when none has been recorded. The error a failed
    session raises carries it as ``err.abort``."""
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
        if rc != _OK:
            refused = await _refused(session, rc)
            if refused is None:
                continue  # The Host had no memory for the take and kept the frame.
            refusal, unread = refused
            # The Host could not seal the frame and ended the session, so no
            # write failed. The release records the failure the Host names.
            session.close_transport()
            if unread is not None:
                session.record_wire_consequence(unread)
            raise refusal
        session.frame_unwritten = True
        frame = _copy_managed_frame(scratch.frame)
        # The taken frame can make room for work the Host held, and that work
        # never waits on the write.
        session.host.schedule_kick()
        if scratch.prefix_len.value:
            await session.transport.write(bytes(scratch.prefix[: scratch.prefix_len.value]))
        await session.transport.write(frame)
        session.frame_unwritten = False
