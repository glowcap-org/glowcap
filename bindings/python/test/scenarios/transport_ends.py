"""Which failure ``serve`` raises for each way a session ends, and what a
refused release costs."""

from __future__ import annotations

import asyncio
import ctypes
from unittest.mock import patch

from glowcap import Context, GlowcapError, Host, PendingWork, _action, _gc, _pump
from glowcap import _constants as _abi
from glowcap._value import _ref_from_id
from held_channel import accept, dial, held_pair, retire, turns


async def _with_pair(body, *, context: Context | None = None, high_water: int = 0) -> None:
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


async def _raised(work) -> BaseException | None:
    try:
        await asyncio.wait_for(work, 3)
    except (Exception, asyncio.CancelledError) as error:
        return error
    return None


async def _a_clean_end_raises_nothing() -> None:
    async def body(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(None)
        assert await _raised(accepted.serve()) is None
        assert accepted.terminal_failures == (), accepted.terminal_failures

    await _with_pair(body)


async def _a_failed_read_or_write_is_raised_as_it_was() -> None:
    lost = OSError("the transport failed")

    async def failed_read(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(lost)
        assert await _raised(accepted.serve()) is lost
        assert getattr(lost, "secondary", ()) == (), lost.secondary

    async def failed_write(accepted, _dialed, end) -> None:
        notes = await accepted.fetch("notes")
        end.broken = lost
        await accepted.tell(notes, "last", [])
        assert await _raised(accepted.serve()) is lost
        (discard,) = lost.secondary
        assert discard.abort.error_name == "QueuedOutputDiscarded", discard

    await _with_pair(failed_read)
    await _with_pair(failed_write)


_CUT = b"9:ab"
"""The start of a nine-byte frame."""


async def _letting_go_is_no_failure() -> None:
    """A cancelled ``serve`` and a release abandon what the session held."""

    async def cancel(accepted) -> None:
        served = accepted.serve()
        served.cancel()
        assert isinstance(await _raised(served), asyncio.CancelledError)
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
            assert await _raised(accepted.closed()) is None
            assert await _raised(accepted.close()) is None
            assert accepted.terminal_failures == (), (way, owing, cut, accepted.terminal_failures)

        await _with_pair(body)

    for way in (cancel, release):
        for owing in (False, True):
            for cut in (False, True):
                await run(way, owing=owing, cut=cut)


async def _a_finish_still_answers_for_its_output() -> None:
    """Each way the reading ends while a finish waits for the partner to read,
    after part of a frame has arrived."""

    async def run(stop, *, written: bool) -> None:
        async def body(accepted, _dialed, end) -> None:
            notes = await accepted.fetch("notes")
            end.unread = asyncio.Event()
            end.inbound.put_nowait(_CUT)
            unanswered = asyncio.ensure_future(accepted.fetch("unanswered"))
            await accepted.tell(notes, "last-note", [])
            await turns()
            closing = asyncio.ensure_future(accepted.close(pending=PendingWork.FINISH, grace_ms=5_000))
            await turns()
            sent = end.partner.inbound
            assert not accepted.close_delivered and sent.empty()
            await stop(accepted, end)
            if written:
                end.unread.set()
            failure = await _raised(closing)
            assert isinstance(await _raised(unanswered), GlowcapError)
            assert accepted.released
            if written:
                assert failure is None and accepted.terminal_failures == (), accepted.terminal_failures
            else:
                assert isinstance(failure, GlowcapError) and failure.abort is not None, failure
                assert failure.abort.error_name == "QueuedOutputDiscarded", failure
                assert accepted.terminal_failures == (failure,), accepted.terminal_failures

        await _with_pair(body)

    async def end_stream(_accepted, end) -> None:
        end.inbound.put_nowait(None)
        await turns()

    async def cancel(accepted, _end) -> None:
        accepted.serve().cancel()
        await turns()

    async def cancel_twice(accepted, end) -> None:
        await cancel(accepted, end)
        await cancel(accepted, end)

    async def release(accepted, _end) -> None:
        accepted.close_transport()

    await run(end_stream, written=True)
    await run(cancel, written=True)
    await run(cancel_twice, written=False)
    await run(release, written=False)


async def _a_finish_that_breaks_names_the_output_it_owed() -> None:
    async def body(accepted, _dialed, end) -> None:
        notes = await accepted.fetch("notes")
        end.unread = asyncio.Event()
        unanswered = asyncio.ensure_future(accepted.fetch("unanswered"))
        await accepted.tell(notes, "last", [])
        await turns()
        with patch.object(_pump._host, "glowcap_host_session_close_progress", lambda *_args: _abi.ERR_INTERNAL):
            failure = await _raised(accepted.close(pending=PendingWork.FINISH, grace_ms=5_000))
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_INTERNAL, failure
        (discard,) = failure.secondary
        assert discard.abort.error_name == "QueuedOutputDiscarded", discard
        assert isinstance(await _raised(unanswered), GlowcapError)

    await _with_pair(body)


async def _a_stream_cut_inside_a_frame_is_a_failure() -> None:
    async def body(accepted, _dialed, end) -> None:
        end.inbound.put_nowait(_CUT)
        end.inbound.put_nowait(None)
        failure = await _raised(accepted.serve())
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_SESSION, failure
        assert failure.abort is not None and failure.abort.error_name == "TruncatedFrame", failure
        assert accepted.terminal_failures == (failure,), accepted.terminal_failures

    await _with_pair(body)


async def _an_opener_raises_the_cut_hello() -> None:
    async def opened(hello: bytes) -> BaseException | None:
        host = Host()
        end, _partner = held_pair()
        if hello:
            end.inbound.put_nowait(hello)
        end.inbound.put_nowait(None)
        try:
            return await _raised(dial(host, end))
        finally:
            await asyncio.wait_for(host.close(), 3)

    cut = await opened(_CUT)
    assert isinstance(cut, GlowcapError) and cut.code == _abi.ERR_SESSION, cut
    assert cut.abort is not None and cut.abort.error_name == "TruncatedFrame", cut
    closed = await opened(b"")
    assert isinstance(closed, GlowcapError) and closed.code == _abi.ERR_CLOSED, closed
    assert closed.abort is None, closed.abort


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
            failure = await _raised(accepted.close(pending=PendingWork.FINISH, grace_ms=5_000))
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

        await _with_pair(body)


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
            failure = await _raised(accepted.serve())
        assert memory.refused, "no allocation was refused"
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_SESSION, failure
        assert failure.abort is not None and "OutOfMemory" in failure.abort.error_name, failure
        assert await _raised(accepted.close()) is failure
        await asyncio.gather(*calls, return_exceptions=True)

    with Context.with_allocator(memory.alloc, memory.free) as context:
        await _with_pair(body, context=context, high_water=1024)


async def _a_release_refused_for_good_is_recorded_once_and_dropped() -> None:
    async def body(_accepted, dialed, _end) -> None:
        host = dialed.host
        kept = host.spawn(lambda _verb, _args: None)
        host.gc.disarm(kept)
        host.gc._on_capability_dropped(1 << 60)
        host.gc._on_capability_dropped(kept.id)
        await turns()
        # The refusal is no failure of the verbs that follow it.
        for _ in range(2):
            await asyncio.wait_for(dialed.fetch("echo"), 3)
        assert host.gc.pending == [], host.gc.pending
        operations = [failure.operation for failure in host.take_failures()]
        assert operations == ["host.release"], operations
        try:
            host.retain(_ref_from_id(kept.id))
        except GlowcapError as error:
            assert error.code == _abi.ERR_NOT_FOUND, error
        else:
            raise AssertionError("a refused release held back the one behind it")

    await _with_pair(body)


async def _a_release_refused_for_now_is_made_again() -> None:
    release = _gc._host.glowcap_host_ref_release

    async def run(code: int, operations: list[str]) -> None:
        async def body(_accepted, dialed, _end) -> None:
            host = dialed.host
            refs = [host.spawn(lambda _verb, _args: None) for _ in range(2)]
            for ref in refs:
                host.gc.disarm(ref)
            tried: list[int] = []

            def refuse(raw, ref, delta) -> int:
                token = ref._obj.id
                tried.append(token)
                refused = token == refs[0].id and tried.count(token) < 3
                return code if refused else release(raw, ref, delta)

            with (
                patch.object(_gc._host, "glowcap_host_ref_release", refuse),
                patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5),
            ):
                for ref in refs:
                    host.gc._on_capability_dropped(ref.id)
                await turns()
                assert host.gc.pending == [refs[0].id] or not host.gc.pending, host.gc.pending
                assert tried[:2] == [ref.id for ref in refs], "a refused release held back the one behind it"
                async with asyncio.timeout(3):
                    while host.gc.pending:
                        if code == _abi.WOULD_BLOCK:
                            await dialed.fetch("echo")
                        await asyncio.sleep(0.001)
            assert tried.count(refs[0].id) == 3, tried
            observed = [failure.operation for failure in host.take_failures()]
            assert observed == operations, observed

        await _with_pair(body)

    await run(_abi.ERR_INTERNAL, ["host.drain"])
    await run(_abi.WOULD_BLOCK, [])


async def _a_refused_session_release_is_recorded_and_never_repeated() -> None:
    release = _pump._host.glowcap_host_session_release
    progress = _pump._host.glowcap_host_session_close_progress

    async def run(code: int) -> None:
        async def body(accepted, _dialed, _end) -> None:
            raw = accepted.raw
            calls: list[int] = []
            stale: list[int] = []

            def refuse(session) -> int:
                if session is not raw:
                    return release(session)
                calls.append(code)
                if _abi.release_result_consumed(code) and len(calls) == 1:
                    release(session)
                return code

            def close_progress(session, *rest) -> int:
                # The driver of an explicit close polls the handle until the
                # session is released.
                if session is raw and calls:
                    stale.append(code)
                    return _abi.ERR_CLOSED
                return progress(session, *rest)

            with (
                patch.object(_pump._host, "glowcap_host_session_release", refuse),
                patch.object(_pump._host, "glowcap_host_session_close_progress", close_progress),
            ):
                failure = await _raised(accepted.close())
                assert await _raised(accepted.close()) is failure
            assert not stale, "the close driver read a released handle"
            assert isinstance(failure, GlowcapError) and failure.code == -abs(code), failure
            assert accepted.released
            # A late drain retry or transport report has no handle to give the Host.
            accepted.host._retry_drain()
            await turns()
            refused = None
            try:
                _pump.report_transport_closed(accepted, _abi.TRANSPORT_WRITE_FAILED)
            except GlowcapError as error:
                refused = error.code
            assert refused == _abi.ERR_CLOSED, refused
            assert calls == [code], calls

        await _with_pair(body)

    await run(-_abi.ERR_INTERNAL)
    await run(_abi.ERR_INVALID_ARGUMENT)


async def run() -> None:
    await _a_clean_end_raises_nothing()
    await _a_failed_read_or_write_is_raised_as_it_was()
    await _letting_go_is_no_failure()
    await _a_finish_still_answers_for_its_output()
    await _a_finish_that_breaks_names_the_output_it_owed()
    await _a_stream_cut_inside_a_frame_is_a_failure()
    await _an_opener_raises_the_cut_hello()
    await _this_sides_own_close_cuts_no_frame()
    await _a_session_its_host_ends_raises_the_hosts_failure()
    print("python test OK: a session ends with the failure its Host names")
    await _a_release_refused_for_good_is_recorded_once_and_dropped()
    await _a_release_refused_for_now_is_made_again()
    await _a_refused_session_release_is_recorded_and_never_repeated()
    print("python test OK: a refused release is kept or dropped by its cause")
