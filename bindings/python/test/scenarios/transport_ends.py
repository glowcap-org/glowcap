"""Which failure ``serve`` raises for each way a session ends."""

from __future__ import annotations

import asyncio
import ctypes
from unittest.mock import patch

from glowcap import Context, GlowcapError, Host, Locator, PendingWork, _action, _pump
from glowcap import _constants as _abi
from glowcap._session import Session
from held_channel import accept, dial, held_pair, retire, turns


async def with_pair(body, *, context: Context | None = None, high_water: int = 0) -> None:
    server, client = Host(context=context), Host()
    server.set_session_limits(outbound_high_water_bytes=high_water)
    server.publish("echo", lambda _verb, args: args[0])
    client.publish("notes", lambda _verb, _args: None)
    ends = held_pair()
    accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
    pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
    try:
        await turns()
        await body(accepted, dialed, ends[0])
    finally:
        await retire((server, client), ends, pending)


async def raised(work) -> BaseException | None:
    try:
        await asyncio.wait_for(work, 3)
    except (Exception, asyncio.CancelledError) as error:
        return error
    return None


async def _a_clean_end_raises_nothing() -> None:
    async def body(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(None)
        assert await raised(accepted.serve()) is None
        assert accepted.terminal_failures == (), accepted.terminal_failures

    await with_pair(body)


async def _a_failed_read_or_write_is_raised_as_it_was() -> None:
    lost = OSError("the transport failed")

    async def failed_read(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(lost)
        assert await raised(accepted.serve()) is lost
        assert getattr(lost, "secondary", ()) == (), lost.secondary

    async def failed_write(accepted, _dialed, end) -> None:
        notes = await accepted.fetch("notes")
        end.broken = lost
        await accepted.tell(notes, "last", [])
        assert await raised(accepted.serve()) is lost
        (discard,) = lost.secondary
        assert discard.abort.error_name == "QueuedOutputDiscarded", discard

    await with_pair(failed_read)
    await with_pair(failed_write)


_CUT = b"9:ab"
"""The start of a nine-byte frame."""


async def _letting_go_is_no_failure() -> None:
    """A cancelled ``serve`` and a release abandon what the session held."""

    async def cancel(accepted) -> None:
        served = accepted.serve()
        served.cancel()
        assert isinstance(await raised(served), asyncio.CancelledError)
        assert served.cancelled()

    async def release(accepted) -> None:
        accepted.close_transport()

    async def run(way, *, owing: bool, cut: bool) -> None:
        async def body(accepted, _dialed, end) -> None:
            if owing:
                notes = await accepted.fetch("notes")
                end.unread = asyncio.Event()
                await accepted.tell(notes, "last", [])
            if cut:
                end.inbound.put_nowait(_CUT)
            await turns()
            await way(accepted)
            assert accepted.released, way
            assert await raised(accepted.closed()) is None
            assert await raised(accepted.close()) is None
            assert accepted.terminal_failures == (), (way, owing, cut, accepted.terminal_failures)

        await with_pair(body)

    for way in (cancel, release):
        for owing in (False, True):
            for cut in (False, True):
                await run(way, owing=owing, cut=cut)


async def _a_finish_still_answers_for_its_output() -> None:
    """Each way the reading ends while a finish waits for the partner to read,
    after part of a frame has arrived."""

    async def run(stop, *, written: bool, close_host: bool = False) -> None:
        async def body(accepted, _dialed, end) -> None:
            notes = await accepted.fetch("notes")
            end.unread = asyncio.Event()
            end.inbound.put_nowait(_CUT)
            unanswered = asyncio.ensure_future(accepted.fetch("unanswered"))
            await accepted.tell(notes, "last-note", [])
            await turns()
            closed = accepted.host if close_host else accepted
            closing = asyncio.ensure_future(closed.close(pending=PendingWork.FINISH, grace_ms=5_000))
            await turns()
            sent = end.partner.inbound
            assert not accepted.close_delivered and sent.empty()
            await stop(accepted, end)
            if written:
                end.unread.set()
            failure = await raised(closing)
            assert isinstance(await raised(unanswered), GlowcapError)
            assert accepted.released
            if written:
                assert failure is None and accepted.terminal_failures == (), accepted.terminal_failures
            else:
                assert isinstance(failure, GlowcapError) and failure.abort is not None, failure
                assert failure.abort.error_name == "QueuedOutputDiscarded", failure
                assert accepted.terminal_failures == (failure,), accepted.terminal_failures

        await with_pair(body)

    async def end_stream(_accepted, end) -> None:
        end.inbound.put_nowait(None)
        await turns()

    async def cancel(accepted, _end) -> None:
        served = accepted.serve()
        served.cancel()
        await turns()
        assert served.cancelled(), served

    async def release(accepted, _end) -> None:
        accepted.close_transport()

    for close_host in (False, True):
        await run(end_stream, written=True, close_host=close_host)
        await run(cancel, written=False, close_host=close_host)
        await run(release, written=False, close_host=close_host)


async def _a_finish_that_breaks_names_the_output_it_owed() -> None:
    async def body(accepted, _dialed, end) -> None:
        notes = await accepted.fetch("notes")
        end.unread = asyncio.Event()
        unanswered = asyncio.ensure_future(accepted.fetch("unanswered"))
        await accepted.tell(notes, "last", [])
        await turns()
        with patch.object(_pump._host, "glowcap_host_session_close_progress", lambda *_args: _abi.ERR_INTERNAL):
            failure = await raised(accepted.close(pending=PendingWork.FINISH, grace_ms=5_000))
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_INTERNAL, failure
        (discard,) = failure.secondary
        assert discard.abort.error_name == "QueuedOutputDiscarded", discard
        assert isinstance(await raised(unanswered), GlowcapError)

    await with_pair(body)


async def _a_stream_cut_inside_a_frame_is_a_failure() -> None:
    async def body(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(_CUT)
        end.inbound.put_nowait(None)
        failure = await raised(accepted.serve())
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_SESSION, failure
        assert failure.abort is not None and failure.abort.error_name == "TruncatedFrame", failure
        assert accepted.terminal_failures == (failure,), accepted.terminal_failures

    await with_pair(body)


async def _refused_bytes_are_fed_before_the_end_is_reported() -> None:
    """The cut frame is in bytes the Host first refused for want of room."""
    feed = _pump._host.glowcap_host_session_feed_bytes

    async def body(accepted, dialed, end) -> None:
        raw = accepted.raw
        codes: list[int] = []

        def watched(session, *rest) -> int:
            code = feed(session, *rest)
            if session is raw:
                codes.append(code)
            return code

        end.partner.held = bytearray()
        end.unread = asyncio.Event()
        with patch.object(_pump._host, "glowcap_host_session_feed_bytes", watched):
            fetches = []
            for tail in (b"", _CUT):
                fetches.append(asyncio.ensure_future(dialed.fetch("echo")))
                await turns()
                end.inbound.put_nowait(bytes(end.partner.held) + tail)
                end.partner.held.clear()
            end.inbound.put_nowait(None)
            await turns()
            assert codes == [_abi.OK, _abi.WOULD_BLOCK], codes
            end.unread.set()
            failure = await raised(accepted.serve())
            assert isinstance(failure, GlowcapError) and failure.abort is not None, failure
            assert failure.abort.error_name == "TruncatedFrame", failure
            await asyncio.wait_for(asyncio.gather(*fetches), 3)

    await with_pair(body, high_water=1)


async def _a_feed_without_memory_is_made_again() -> None:
    """A feed that failed with no last abort took nothing, so its chunk waits for
    the Host's one timer, in the handshake and after it, and a close ends the
    wait."""
    feed = _pump._host.glowcap_host_session_feed_bytes
    refusals = 0
    chunks: list[bytes] = []

    def refuse(session, data, size) -> int:
        nonlocal refusals
        if refusals == 0:
            return feed(session, data, size)
        refusals -= 1
        chunks.append(ctypes.string_at(data, size))
        return _abi.ERR_INTERNAL

    async def again(accepted, _dialed, _end) -> None:
        nonlocal refusals
        assert refusals == 0 and len(chunks) == 2, chunks
        chunks.clear()
        refusals = 2
        assert await asyncio.wait_for(accepted.fetch("notes"), 3) is not None
        assert len(chunks) == 2, chunks
        assert accepted.host.take_failures() == () and accepted.terminal_failures == ()

    async def closes(owner, accepted, end) -> None:
        nonlocal refusals
        with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000):
            refusals = 1
            for chunk in (_CUT, b"unread"):
                end.inbound.put_nowait(chunk)
                await turns()
            assert refusals == 0 and end.inbound.qsize() == 1, "the reader read past a chunk it still holds"
            assert accepted.host._retry_timer is not None, "the feed waits on a clock of its own"
            assert not accepted.released and accepted.terminal_failures == ()
            assert await raised(owner.close()) is None
            assert accepted.released

    with (
        patch.object(_pump._host, "glowcap_host_session_feed_bytes", refuse),
        patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5),
    ):
        refusals = 2
        await with_pair(again)
        await with_pair(lambda accepted, _dialed, end: closes(accepted, accepted, end))
        await with_pair(lambda accepted, _dialed, end: closes(accepted.host, accepted, end))


async def _a_closed_resume_is_named_by_the_last_abort() -> None:
    """The Host resumes what arrived behind the hello, and its code says only that
    the session is over."""
    resume = _pump._host.glowcap_host_session_resume_feed

    async def run(tail: bytes) -> BaseException | None:
        server, client = Host(), Host()
        ends = held_pair()
        resumed: list[int] = []

        def closed(session) -> int:
            resumed.append(resume(session))
            return _abi.ERR_CLOSED

        ends[1].held = bytearray()
        accepting = asyncio.ensure_future(accept(server, ends[0]))
        dialed = await asyncio.wait_for(dial(client, ends[1]), 3)
        ends[0].inbound.put_nowait(bytes(ends[1].held) + tail)
        accepted = await asyncio.wait_for(accepting, 3)
        try:
            with patch.object(_pump._host, "glowcap_host_session_resume_feed", closed):
                served = accepted.serve()
                await turns()
            assert len(resumed) == 1 and (resumed[0] != _abi.OK) == bool(tail), resumed
            if not tail:
                await asyncio.wait_for(accepted.close(), 3)
            failure = await raised(served)
            assert accepted.terminal_failures == (() if failure is None else (failure,)), accepted.terminal_failures
            return failure
        finally:
            await retire((server, client), ends, [dialed.serve()])

    assert await run(b"") is None
    failure = await run(b"x")
    assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_SESSION, failure
    assert failure.abort is not None and failure.abort.error_name in str(failure), failure


async def _an_opener_raises_the_cut_hello() -> None:
    async def opened(hello: bytes) -> BaseException | None:
        host = Host()
        end, _partner = held_pair()
        if hello:
            end.inbound.put_nowait(hello)
        end.inbound.put_nowait(None)
        try:
            return await raised(dial(host, end))
        finally:
            await asyncio.wait_for(host.close(), 3)

    cut = await opened(_CUT)
    assert isinstance(cut, GlowcapError) and cut.code == _abi.ERR_SESSION, cut
    assert cut.abort is not None and cut.abort.error_name == "TruncatedFrame", cut
    closed = await opened(b"")
    assert isinstance(closed, GlowcapError) and closed.code == _abi.ERR_CLOSED, closed
    assert closed.abort is None, closed.abort


async def _a_handshake_read_that_fails_is_reported() -> None:
    report = _pump._host.glowcap_host_session_transport_closed
    ends: list[int] = []

    def reported(session, message, size, how, *rest) -> int:
        ends.append(how)
        return report(session, message, size, how, *rest)

    host = Host()
    end, _partner = held_pair()
    lost = OSError("the transport failed")
    end.inbound.put_nowait(lost)
    with patch.object(_pump._host, "glowcap_host_session_transport_closed", reported):
        assert await raised(dial(host, end)) is lost
    assert getattr(lost, "secondary", ()) == (), lost.secondary
    assert ends == [_abi.TRANSPORT_READ_FAILED], ends
    await asyncio.wait_for(host.close(), 3)


async def _a_write_that_fails_after_the_report_ends_the_close() -> None:
    """The Host has answered for the failed read, so it is not asked again."""
    report = _pump._host.glowcap_host_session_transport_closed
    lost = OSError("the write failed")

    async def body(accepted, _dialed, end) -> None:
        ends: list[int] = []

        def reported(session, message, size, how, *rest) -> int:
            if session is raw:
                ends.append(how)
            return report(session, message, size, how, *rest)

        raw = accepted.raw
        end.unread = asyncio.Event()
        with patch.object(_pump._host, "glowcap_host_session_transport_closed", reported):
            closing = asyncio.ensure_future(accepted.close())
            await turns()
            assert accepted.close_delivered
            end.inbound.put_nowait(OSError("the read failed"))
            await turns()
            assert not closing.done()
            end.broken = lost
            end.unread.set()
            assert await raised(closing) is lost
        assert accepted.terminal_failures == (lost,), accepted.terminal_failures
        assert ends == [_abi.TRANSPORT_READ_FAILED], ends

    await with_pair(body)


async def _an_answer_no_one_can_read_is_a_failure() -> None:
    async def run(answer: int) -> None:
        async def body(accepted, _dialed, end) -> None:
            raw = accepted.raw
            report = _pump._host.glowcap_host_session_transport_closed

            def misreport(session, *rest) -> int:
                rc = report(session, *rest)
                if session is raw:
                    rest[-1]._obj.value = answer
                return rc

            with patch.object(_pump._host, "glowcap_host_session_transport_closed", misreport):
                end.inbound.put_nowait(None)
                failure = await raised(accepted.serve())
            assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_INTERNAL, (answer, failure)

        await with_pair(body)

    for answer in (_abi.SESSION_END_TRANSPORT, _abi.SESSION_END_TRANSPORT_DISCARDED, _abi.SESSION_END_SESSION, 99):
        await run(answer)


async def _this_sides_own_close_cuts_no_frame() -> None:
    """Part of a frame has arrived when this side closes, on each way it does."""

    async def close(accepted, _end) -> None:
        await accepted.close()

    async def finish(accepted, _end) -> None:
        await accepted.close(pending=PendingWork.FINISH, grace_ms=5_000)

    async def release_in_a_callback(accepted, _end) -> None:
        host = accepted.host
        host.tell(host.spawn(lambda _verb, _args: accepted.close_transport()), "close", [])
        await accepted.closed()

    async def deadline(accepted, end) -> None:
        notes = await accepted.fetch("notes")
        end.inbound.put_nowait(_CUT)
        end.stuck = True
        await accepted.tell(notes, "last", [])
        with patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", 20):
            failure = await raised(accepted.close(pending=PendingWork.FINISH, grace_ms=5_000))
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_TIMEOUT, failure

    for way in (close, finish, release_in_a_callback, deadline):

        async def body(accepted, _dialed, end, way=way) -> None:
            if way is not deadline:
                end.inbound.put_nowait(_CUT)
            await turns()
            await asyncio.wait_for(way(accepted, end), 3)
            await turns()
            assert accepted.released, way
            expected = [_abi.ERR_TIMEOUT] if way is deadline else []
            assert [failure.code for failure in accepted.terminal_failures] == expected, (
                way,
                accepted.terminal_failures,
            )

        await with_pair(body)


class _Memory:
    """An allocator that hands out nothing while ``refusing`` is set."""

    def __init__(self) -> None:
        self.refusing = False
        self.refused = 0
        self._live: dict[int, ctypes.Array] = {}

    def alloc(self, size: int, alignment: int) -> int:
        if self.refusing:
            self.refused += 1
            return 0
        backing = (ctypes.c_uint8 * (size + alignment))()
        address = -(-ctypes.addressof(backing) // max(alignment, 1)) * max(alignment, 1)
        self._live[address] = backing
        return address

    def free(self, address: int, _size: int, _alignment: int) -> None:
        del self._live[address]


async def _a_session_its_host_ends_raises_the_hosts_failure() -> None:
    """Held input that a drain has no memory to resume ends the session, and
    no feed is there to refuse it."""
    memory = _Memory()
    drain = _action._host.glowcap_host_pump_drain

    async def body(accepted, dialed, end) -> None:
        raw = accepted.host.raw

        def drain_without_memory(host, *rest) -> int:
            memory.refusing = host is raw
            try:
                return drain(host, *rest)
            finally:
                memory.refusing = False

        echo = await dialed.fetch("echo")
        # The calls arrive in one chunk, and their answers pass the high-water mark.
        end.unread = asyncio.Event()
        end.partner.held = bytearray()
        calls = [dialed.send(echo, "echo", ["an answer that fills the queue"]) for _ in range(64)]
        await turns()
        end.inbound.put_nowait(bytes(end.partner.held))
        await turns()
        waiting = _pump._host.glowcap_host_session_resume_feed(accepted.raw)
        assert waiting == _abi.WOULD_BLOCK, f"no input was held: {waiting}"
        with patch.object(_action._host, "glowcap_host_pump_drain", drain_without_memory):
            end.unread.set()
            failure = await raised(accepted.serve())
        assert memory.refused, "no allocation was refused"
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_SESSION, failure
        assert failure.abort is not None and "OutOfMemory" in failure.abort.error_name, failure
        assert await raised(accepted.close()) is failure
        await asyncio.gather(*calls, return_exceptions=True)

    with Context.with_allocator(memory.alloc, memory.free) as context:
        await with_pair(body, context=context, high_water=1024)


async def _a_take_without_memory_is_made_again() -> None:
    """A handshake message waits for memory, and so does a later frame the
    Host had no memory to seal. The Host keeps each one and the session, and
    the take is made again."""
    memory = _Memory()
    take = _pump._host.glowcap_host_session_take_outbound
    report = _pump._host.glowcap_host_session_transport_closed
    refusals = 0
    ends: list[int] = []

    async def run(context: Context, pending_work: PendingWork | None) -> None:
        nonlocal refusals
        server, client = Host(), Host(context=context)
        server.publish("notes", lambda _verb, _args: None)
        for host in (server, client):
            host.set_advertised_locator(
                Locator(_abi.TRANSPORT_NOISE_TCP, host.sealed_designator(), {}, "boolean-false")
            )
        ends.clear()
        dialed = None

        def take_without_memory(session, *rest) -> int:
            nonlocal refusals
            mine = dialed is None or session is dialed._ptr
            memory.refusing = mine and refusals > 0
            try:
                rc = take(session, *rest)
            finally:
                memory.refusing = False
            if rc == _abi.ERR_INTERNAL:
                refusals -= 1
            return rc

        def reported(session, message, size, how, *rest) -> int:
            if dialed is not None and session is dialed._ptr:
                ends.append(how)
            return report(session, message, size, how, *rest)

        server_end, client_end = held_pair()
        server_end.designator_scheme = _abi.DESIGNATOR_SCHEME_KEY
        locator = Locator(_abi.TRANSPORT_NOISE_TCP, server.sealed_designator(), {}, "boolean-false")
        pending: list[asyncio.Future] = []
        with (
            patch.object(_pump._host, "glowcap_host_session_take_outbound", take_without_memory),
            patch.object(_pump._host, "glowcap_host_session_transport_closed", reported),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5),
        ):
            try:
                refusals = 2
                accepting = Session.establish_accepted(
                    server, _abi.TRANSPORT_NOISE_TCP, server.sealed_designator(), server_end, verified_channel_key=None
                )
                dialing = Session.establish_dialed_locator(client, locator, client_end, verified_channel_key=None)
                accepted, dialed = await asyncio.wait_for(asyncio.gather(accepting, dialing), 3)
                assert refusals == 0, refusals
                pending += [accepted.serve(), dialed.serve()]
                notes = await asyncio.wait_for(dialed.fetch("notes"), 3)
                await turns()
                refusals = 1
                with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000):
                    await dialed.tell(notes, "last", [])
                    await turns()
                    assert refusals == 0 and dialed.writing
                    tick = client._retry_timer
                    assert tick is not None
                    with patch.object(client, "signal_close_activity") as broadcast:
                        covering = dialed.request_flush()
                        broadcast.assert_not_called()
                    await asyncio.wait_for(dialed.written(covering), 2)
                    assert client._retry_timer is tick
                    assert not client._waiting_writers
                # The session lives, and a call behind the kept frame is served.
                await asyncio.wait_for(dialed.fetch("notes"), 3)
                assert refusals == 0, refusals
                assert ends == [], ends
                if pending_work is not None:
                    await asyncio.wait_for(dialed.close(pending=pending_work, grace_ms=5_000), 3)
                assert dialed.terminal_failures == (), dialed.terminal_failures
            finally:
                await retire((server, client), (server_end, client_end), pending)

    with Context.with_allocator(memory.alloc, memory.free) as context:
        await run(context, None)
        await run(context, PendingWork.FINISH)


async def _a_close_ends_the_wait_for_take_memory() -> None:
    """The wait is for the Host's one timer, here a minute away."""
    take = _pump._host.glowcap_host_session_take_outbound

    async def run(close_host: bool) -> None:
        host = Host()
        end, _partner = held_pair()
        refused = asyncio.Event()

        def refuse_once(*args) -> int:
            if refused.is_set():
                return take(*args)
            refused.set()
            return _abi.ERR_INTERNAL

        with (
            patch.object(_pump._host, "glowcap_host_session_take_outbound", refuse_once),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000),
        ):
            dialing = asyncio.ensure_future(dial(host, end))
            async with asyncio.timeout(3):
                await refused.wait()
                await turns()
                assert host._retry_timer is not None, "the take waits on a clock of its own"
                if not close_host:
                    dialing.cancel()
                    await asyncio.gather(dialing, return_exceptions=True)
                await host.close()
                await asyncio.gather(dialing, return_exceptions=True)

    await run(close_host=False)
    await run(close_host=True)


async def run() -> None:
    await _a_clean_end_raises_nothing()
    await _a_failed_read_or_write_is_raised_as_it_was()
    await _letting_go_is_no_failure()
    await _a_finish_still_answers_for_its_output()
    await _a_finish_that_breaks_names_the_output_it_owed()
    await _a_stream_cut_inside_a_frame_is_a_failure()
    await _refused_bytes_are_fed_before_the_end_is_reported()
    await _a_feed_without_memory_is_made_again()
    await _a_closed_resume_is_named_by_the_last_abort()
    await _an_opener_raises_the_cut_hello()
    await _a_handshake_read_that_fails_is_reported()
    await _a_write_that_fails_after_the_report_ends_the_close()
    await _an_answer_no_one_can_read_is_a_failure()
    await _this_sides_own_close_cuts_no_frame()
    await _a_session_its_host_ends_raises_the_hosts_failure()
    await _a_take_without_memory_is_made_again()
    await _a_close_ends_the_wait_for_take_memory()
    print("python test OK: a session ends with the failure its Host names")
