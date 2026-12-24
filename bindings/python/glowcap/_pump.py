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
from ._trampoline import _enter_deliver, _exit_deliver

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
                session.mark_transport_lost()
                break  # clean EOF
            if session.close_delivered:
                break
            await _feed(session, chunk)
    except (asyncio.CancelledError, OSError) as error:
        # A read cancelled by our own close, or one that fails after the core
        # ended the session, is a clean shutdown; any other failure is a real
        # fault the awaiting caller should see.
        if session.close_delivered:
            session.mark_transport_lost()
        elif not session.is_closing:
            session.mark_transport_lost()
            session.record_wire_failure(error)
            failure = error
    except BaseException as error:
        if not session.is_closing and not session.close_delivered:
            session.mark_transport_lost()
            session.record_wire_failure(error)
            failure = error

    # Preserve a feed/read failure as primary. On a clean EOF, failure to tell
    # the core that the wire disappeared is itself the serve failure; it must
    # not look like a successful end of stream. An application-driven close
    # already has its own result path, so its redundant report remains cleanup.
    # A delivered CLOSE already retired the session, and its writer owns the
    # transport close, so serve() returns once that writer has released it.
    if session.close_delivered:
        await session.writer_exited()
    elif not session.released:
        was_closing = session.is_closing
        session.closing_flag = True
        msg = b"connection closed"
        buf, ptr = _byte_buf(msg)

        async def report_loss() -> None:
            _check_host(_host.glowcap_host_session_transport_closed(session.raw, ptr, len(msg)))

        async def settle() -> None:
            # The physical loss retires close-relevant session state; wake
            # any parked close driver.
            session.host.signal_close_activity()
            await session.host.kick_actions()

        async def close_transport() -> None:
            session.close_transport()

        # The core retires the session whatever the report returns, so each
        # step runs even when an earlier one failed. The first failure is the
        # one serve() raises.
        for step in (report_loss, settle, close_transport):
            try:
                await step()
            except BaseException as error:
                if failure is None and not was_closing:
                    session.record_wire_failure(error)
                    failure = error

    if failure is not None:
        raise failure
    session.raise_wire_failure()


async def _write_queued_output(session) -> None:
    # Write everything the Host has queued. A taken frame can open the room
    # that queued work or held input waited for, so this ends at the first
    # round in which no frame left. The close deadline bounds it and stays armed for the
    # transport close that follows. A failed write or a passed deadline has
    # recorded its cause and released the session.
    session.arm_close_deadline()
    while True:
        passes = session.write_passes
        await session.host.kick_actions()
        if session.released or session.close_delivered:
            return
        await session.written(session.request_flush())
        if session.released or session.write_passes == passes:
            return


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
        prior = _enter_deliver(session)
        try:
            rc = _host.glowcap_host_session_feed_bytes(session.raw, ptr, n)
        finally:
            _exit_deliver(prior)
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
        prior = _enter_deliver(session)
        try:
            rc = _host.glowcap_host_session_resume_feed(session.raw)
        finally:
            _exit_deliver(prior)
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


async def flush_outbound(session) -> bool:
    """Drain transport-ready prefix/payload vectors and write them in order,
    returning whether any frame left the core. Only the session's writer calls
    this, so one drain runs at a time.

    The host owns whether a prefix is present: clear sessions return canonical
    outer framing, while sealed sessions return wire-ready payloads with an
    empty prefix. Binding-internal.
    """
    scratch = session.outbound_scratch
    wrote = False
    try:
        while True:
            if session.released:
                return wrote
            rc = _host.glowcap_host_session_take_outbound(
                session.raw,
                ctypes.byref(scratch.frame),
                scratch.prefix,
                len(scratch.prefix),
                ctypes.byref(scratch.prefix_len),
            )
            if rc == _WOULD_BLOCK:
                return wrote
            _check_host(rc)
            frame = _copy_managed_frame(scratch.frame)
            wrote = True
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
