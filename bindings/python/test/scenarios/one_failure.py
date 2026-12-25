"""Where one failure is kept, and who hears of it: the session, its Host, or the
vow it belongs to."""

from __future__ import annotations

import asyncio
import contextlib
import errno
from unittest.mock import patch

from glowcap import Connector, GlowcapError, Host, Locator, PendingWork, _action, _pump, tcp
from glowcap import _constants as _abi
from glowcap._host_action_gen import HOST_ACTION_SETTLE
from glowcap._session import Session
from held_channel import dial, held_pair, turns

from .refused_releases import with_driven_dialer
from .transport_ends import raised, with_pair


async def _an_action_that_cannot_be_read_fails_alone() -> None:
    """The Host offers a refused action again ahead of all the others."""
    decode = _action.decode

    async def body(_accepted, dialed, _end) -> None:
        unread: list[int] = []

        def refuse_one(action):
            if action.kind == HOST_ACTION_SETTLE and (not unread or action.ticket == unread[0]):
                unread.append(action.ticket)
                raise ValueError("unreadable value")
            return decode(action)

        echo = await dialed.fetch("echo")
        with patch.object(_action, "decode", refuse_one), patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5):
            broken, answered = await asyncio.wait_for(
                asyncio.gather(*(dialed.send(echo, "echo", [n]) for n in (1, 2)), return_exceptions=True), 3
            )
        assert isinstance(broken, GlowcapError) and broken.code == _abi.ERR_INTERNAL, broken
        assert "unreadable value" in str(broken), broken
        assert answered == 2, answered
        assert len(unread) == 1, unread
        assert [failure.operation for failure in dialed.host.take_failures()] == ["host.action"]
        assert not dialed.host.drain_failing

    await with_pair(body)


async def _a_missed_grace_is_the_sessions_one_failure() -> None:
    async def body(accepted, dialed, _end) -> None:
        # The partner holds its answer past the grace.
        held = asyncio.get_running_loop().create_future()
        accepted.host.publish("held", lambda _verb, _args: held)
        asking = asyncio.ensure_future(dialed.send(await dialed.fetch("held"), "ask", []))
        await turns()
        served = dialed.serve()
        failure = await raised(dialed.close(pending=PendingWork.FINISH, grace_ms=20))
        assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_TIMEOUT, failure
        assert await raised(served) is failure
        assert await raised(dialed.closed()) is failure
        assert dialed.terminal_failures == (failure,), dialed.terminal_failures
        held.cancel()
        await asyncio.gather(asking, return_exceptions=True)

    await with_pair(body)
    await with_driven_dialer(body)


async def _bytes_after_the_end_are_dropped() -> None:
    """A failing drain holds the CLOSE of a session its partner aborted, and the
    partner's stream still carries bytes."""
    drain = _action._host.glowcap_host_pump_drain
    feed = _pump._host.glowcap_host_session_feed_bytes

    async def body(accepted, dialed, end) -> None:
        raw, host = accepted.raw, accepted.host.raw
        refusing = True
        fed: list[int] = []

        def refuse_drain(target, *rest) -> int:
            return _abi.ERR_INTERNAL if refusing and target is host else drain(target, *rest)

        def watched(session, *rest) -> int:
            code = feed(session, *rest)
            if session is raw:
                fed.append(code)
            return code

        with (
            patch.object(_action._host, "glowcap_host_pump_drain", refuse_drain),
            patch.object(_pump._host, "glowcap_host_session_feed_bytes", watched),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", 20),
        ):
            # The partner's abort arrives without the end of its stream.
            partner = end.partner
            partner.held, partner.partner = bytearray(), None
            await asyncio.wait_for(dialed.close(), 3)
            end.inbound.put_nowait(bytes(partner.held))
            await turns()
            assert _pump.core_ended(accepted) and not accepted.close_delivered
            assert not accepted.is_closing, "this side closed the session first"
            for _ in range(2):
                end.inbound.put_nowait(b"more")
            await turns()
            assert fed == [_abi.OK, _abi.ERR_CLOSED], fed
            assert end.inbound.qsize() == 1, "a session that ended kept reading"
            refusing = False
            assert await raised(accepted.serve()) is None
        assert accepted.terminal_failures == (), accepted.terminal_failures
        assert accepted.partner_abort() is not None

    await with_pair(body)


async def _a_handshake_read_error_is_second_to_the_hosts_failure() -> None:
    report = _pump._host.glowcap_host_session_transport_closed
    lost = OSError("the transport failed")

    def the_sessions_own(session, message, size, how, *rest) -> int:
        # The Host found the stream cut inside a frame.
        return report(session, message, size, _abi.TRANSPORT_ENDED, *rest)

    host = Host()
    end, _partner = held_pair()
    end.inbound.put_nowait(b"9:ab")
    end.inbound.put_nowait(lost)
    with patch.object(_pump._host, "glowcap_host_session_transport_closed", the_sessions_own):
        failure = await raised(dial(host, end))
    assert isinstance(failure, GlowcapError) and failure.abort is not None, failure
    assert failure.abort.error_name == "TruncatedFrame", failure
    assert failure.secondary == (lost,), failure.secondary
    await asyncio.wait_for(host.close(), 3)


async def _a_transport_that_times_out_keeps_its_error() -> None:
    """Only the opener's own deadline says that the handshake took too long."""
    lost = TimeoutError(errno.ETIMEDOUT, "the network gave up")
    for queued in (lost, None):
        host = Host()
        end, _partner = held_pair()
        if queued is not None:
            end.inbound.put_nowait(queued)
        locator = Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 9015), {}, "boolean-false")
        failure = await raised(
            Session.establish_dialed_locator(
                host, locator, end, 3000 if queued is not None else 20, verified_channel_key=None
            )
        )
        if queued is not None:
            assert failure is lost, repr(failure)
        else:
            assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_TIMEOUT, repr(failure)
            assert "within 20ms" in str(failure), failure
        assert end.closed.is_set()
        await asyncio.wait_for(host.close(), 3)


async def _an_unread_partner_abort_fails_no_session() -> None:
    lost = OSError("the transport failed")

    def refuse(_ptr):
        raise OSError("unreadable abort")

    async def body(accepted, _dialed, end) -> None:
        with patch.object(_pump, "read_partner_abort", refuse):
            end.inbound.put_nowait(ended)
            assert await raised(accepted.serve()) is ended
            assert await raised(accepted.close()) is ended
        assert not getattr(ended, "secondary", ()), ended
        recorded = [(failure.operation, failure.primary_message) for failure in accepted.host.take_failures()]
        assert recorded == [("host.release", "unreadable abort")], recorded

    for ended in (None, lost):
        await with_pair(body)


async def _a_feed_asks_nothing_first() -> None:
    def refuse(*_args) -> int:
        raise AssertionError("a feed asked for the session's state")

    async def body(accepted, dialed, _end) -> None:
        with patch.object(_pump._host, "glowcap_host_session_lifecycle_state", refuse):
            echo = await dialed.fetch("echo")
            closing = asyncio.ensure_future(dialed.close(pending=PendingWork.FINISH, grace_ms=1000))
            del echo
            await asyncio.wait_for(closing, 3)
            assert await raised(accepted.serve()) is None

    await with_pair(body)


async def _a_handshake_refused_after_its_end_reads_no_more() -> None:
    host = Host()
    end, _partner = held_pair()
    end.inbound.put_nowait(b"late")
    with patch.object(_pump._host, "glowcap_host_session_feed_bytes", lambda *_args: _abi.ERR_CLOSED):
        failure = await raised(asyncio.wait_for(dial(host, end), 1))
    assert isinstance(failure, GlowcapError) and failure.code == _abi.ERR_CLOSED, failure
    await asyncio.wait_for(host.close(), 3)


async def _a_failure_while_the_transport_closes_is_kept() -> None:
    defect = RuntimeError("the pump failed")

    async def body(accepted, _dialed, end) -> None:
        async def fail(session, _chunk) -> None:
            session.close_transport()
            raise defect

        with patch.object(_pump, "_feed", fail):
            end.inbound.put_nowait(b"x")
            assert await raised(accepted.serve()) is defect

    await with_pair(body)


async def _a_session_the_host_dialed_fails_its_dial(closing: bool) -> None:
    """No caller holds a session a Host dials for itself. Its failure is the DIAL
    action's, whether it comes before the Host's close or from it."""
    lost = OSError("the transport failed")
    server = await tcp.listen("127.0.0.1", 0)
    server.host.publish("cap", lambda _verb, _args: None)

    async def serve_all() -> None:
        async for session in server:
            session.serve()

    async def connect(*args):
        session = await tcp.connector().realize(*args)
        read = session.transport.read

        async def failing_read():
            reading = asyncio.ensure_future(read())
            breaking = asyncio.ensure_future(broken.wait())
            await asyncio.wait((reading, breaking), return_when=asyncio.FIRST_COMPLETED)
            breaking.cancel()
            if broken.is_set():
                reading.cancel()
                raise lost
            return await reading

        write = session.transport.write

        async def failing_write(data):
            if broken.is_set():
                raise lost
            return await write(data)

        if closing:
            session.transport.write = failing_write
        else:
            session.transport.read = failing_read
        return session

    broken = asyncio.Event()
    accepting = asyncio.ensure_future(serve_all())
    host = Host()
    host.install_connectors((Connector((_abi.TRANSPORT_TCP,), connect),))
    try:
        assert await asyncio.wait_for(host.fetch_at(server.locator, "cap"), 3) is not None
        broken.set()
        if not closing:
            async with asyncio.timeout(3):
                while host._sessions:
                    await asyncio.sleep(0.001)
            await turns()
        assert await raised(host.close()) is None
        assert host.terminal_failures == (), host.terminal_failures
        recorded = [(failure.operation, failure.primary_message) for failure in host.take_failures()]
        assert recorded == [("host.action", str(lost))], recorded
    finally:
        accepting.cancel()
        with contextlib.suppress(OSError):  # The assertion above reports it.
            await host.close()
        await server.close()


async def run() -> None:
    await _an_action_that_cannot_be_read_fails_alone()
    await _a_missed_grace_is_the_sessions_one_failure()
    await _bytes_after_the_end_are_dropped()
    await _a_handshake_read_error_is_second_to_the_hosts_failure()
    await _a_transport_that_times_out_keeps_its_error()
    await _an_unread_partner_abort_fails_no_session()
    await _a_feed_asks_nothing_first()
    await _a_handshake_refused_after_its_end_reads_no_more()
    await _a_failure_while_the_transport_closes_is_kept()
    for closing in (False, True):
        await _a_session_the_host_dialed_fails_its_dial(closing)
    print("python test OK: each failure has one owner")
