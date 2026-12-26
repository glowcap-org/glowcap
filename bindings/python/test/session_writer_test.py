"""A session's writer keeps write failures with that session, and a CLOSE
closes the transport only after the frames queued ahead of it. The Host
action drain only wakes the writer, so a slow write never holds the drain."""

from __future__ import annotations

import asyncio
import unittest
from unittest.mock import patch

from glowcap import Host, Locator, PendingWork, _pump, tcp
from glowcap import _constants as _abi
from glowcap._action import _Handlers
from glowcap._errors import GlowcapError
from glowcap._host_action_gen import Close, Flush
from glowcap._session import Session
from glowcap._session.writer import Outbound
from held_channel import accept, dial, held_pair, retire, turns


class _Owner:
    """The writer's Session seams, recording the order they were called in."""

    def __init__(self, failure: BaseException | None = None) -> None:
        self.failure = failure
        self.gate: asyncio.Event | None = None
        self.events: list[str] = []
        self.tasks: list[asyncio.Task[None]] = []

    async def flush_outbound(self) -> None:
        self.events.append("flush")
        if self.gate is not None:
            await self.gate.wait()
        if self.failure is not None:
            self.events.append("retired")
            raise self.failure

    def close_transport(self) -> None:
        self.events.append("close_transport")

    def _finish_close(self, result: int) -> None:
        self.events.append(f"finish_close {result}")

    def _own_writer(self, task: asyncio.Task[None]) -> None:
        self.tasks.append(task)


class _Session:
    def __init__(self) -> None:
        self.calls: list[str] = []

    def request_flush(self) -> int:
        self.calls.append("request_flush")
        return 1

    def close_after_flush(self, result: int) -> None:
        self.calls.append(f"close_after_flush {result}")


class _Host:
    def __init__(self, session: _Session) -> None:
        self._session = session

    def get_session(self, _ptr: int) -> _Session:
        return self._session


class _SilentTransport:
    designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS

    async def read(self):
        await asyncio.Future()

    async def write(self, data):
        pass

    def close(self):
        pass


# One reply of this passes an outbound mark of its length. Every other frame
# these tests send stays under that mark.
_FILLED = "x" * 4096


class EndOfStreamTest(unittest.TestCase):
    """The partner ends only its own direction, so what the Host queued for it
    is written before the Session reports its transport closed."""

    def test_a_reply_and_its_tells_are_written_after_the_partner_ends_its_stream(self) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = []
            try:

                def report(_verb, args):
                    for index in range(5):
                        server.tell(args[0], "progress", [index])
                    return "done"

                heard: list[object] = []
                server.publish("reporter", report)
                served = accepted.serve()
                reporter = await asyncio.wait_for(dialed.fetch("reporter"), 3)
                listener = dialed.spawn(lambda _verb, args: heard.append(args[0]))

                client_end.held = bytearray()
                answer = dialed.send(reporter, "run", [listener])
                pending.append(answer)
                await client.kick_actions()
                await dialed.written(dialed.request_flush())
                client_end.deliver_and_end()

                await asyncio.wait_for(served, 3)
                self.assertEqual(await asyncio.wait_for(answer, 3), "done")
                await asyncio.wait_for(dialed.serve(), 3)
                self.assertEqual(heard, [0, 1, 2, 3, 4])
                self.assertEqual(accepted.terminal_failures, ())
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())

    def test_calls_held_behind_the_handshake_are_answered_after_the_stream_ends(self) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            names = [f"name-{index}" for index in range(6)]
            for name in names:
                server.publish(name, lambda _verb, _args: None)
            # Any queued reply is at the high-water mark, so each write opens
            # room for the next held call.
            server.set_session_limits(outbound_high_water_bytes=1)
            server_end, client_end = held_pair()
            client_end.held = bytearray()
            accepting = asyncio.ensure_future(accept(server, server_end))
            pending: list[asyncio.Future] = [accepting]
            try:
                dialed = await asyncio.wait_for(dial(client, client_end), 3)
                fetches = [asyncio.ensure_future(dialed.fetch(name)) for name in names]
                pending += fetches
                await asyncio.sleep(0)
                await dialed.written(dialed.request_flush())
                client_end.deliver_and_end()

                accepted = await asyncio.wait_for(accepting, 3)
                await asyncio.wait_for(accepted.serve(), 3)
                await asyncio.wait_for(asyncio.gather(*fetches), 3)
                self.assertEqual(accepted.terminal_failures, ())
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())

    def test_the_failure_that_ends_a_session_carries_the_work_it_discarded(self) -> None:
        async def run(high_water: int | None, cause: str, ended: str) -> None:
            server, client = Host(), Host()
            if high_water is not None:
                server.set_session_limits(outbound_high_water_bytes=high_water)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = []
            try:
                client_end.held = bytearray()
                pending += [asyncio.ensure_future(dialed.fetch(f"name-{index}")) for index in range(6)]
                await asyncio.sleep(0)
                await dialed.written(dialed.request_flush())
                asked = accepted.fetch("unanswered")
                pending.append(asyncio.ensure_future(asked))
                lost = OSError(ended) if ended != "deadline passed" else None
                server_end.broken = lost if ended == "write failed" else None
                server_end.stuck = True
                server_end.inbound.put_nowait(bytes(client_end.held))
                server_end.inbound.put_nowait(lost if ended == "read failed" else None)

                with (
                    patch.object(_abi, "DRIVER_TRANSPORT_CLOSE_MS", 20),
                    self.assertRaises((OSError, GlowcapError)) as caught,
                ):
                    await asyncio.wait_for(accepted.serve(), 3)
                failure = caught.exception
                if lost is None:
                    self.assertEqual(getattr(failure, "code", None), _abi.ERR_TIMEOUT)
                else:
                    self.assertIs(failure, lost)
                self.assertEqual(accepted.terminal_failures, (failure,))
                (verdict,) = getattr(failure, "secondary", ())
                self.assertEqual(verdict.code, _abi.ERR_SESSION)
                self.assertIn(cause, str(verdict))
                self.assertTrue(accepted.released)
                self.assertTrue(server_end.closed.is_set())
                # The retirement also settles what this side was waiting for.
                with self.assertRaises(GlowcapError):
                    await asyncio.wait_for(pending[-1], 3)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        # At a mark of one byte the first reply holds the fetches behind it as
        # input. Without a mark every fetch is answered and its reply queued.
        for high_water, cause in ((1, "ReceivedInputDiscarded"), (None, "QueuedOutputDiscarded")):
            for ended in ("deadline passed", "read failed", "write failed"):
                with self.subTest(cause, ended=ended):
                    asyncio.run(run(high_water, cause, ended))

    def test_a_write_that_fails_under_a_finishing_close_settles_it(self) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            server.set_session_limits(outbound_high_water_bytes=1)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = [accepted.serve()]
            try:
                # The close waits for the fetches held behind the parked reply.
                server_end.stuck = True
                pending += [asyncio.ensure_future(dialed.fetch("late")) for _ in range(3)]
                await turns()
                closing = asyncio.ensure_future(accepted.close(pending=PendingWork.FINISH, grace_ms=None))
                pending.append(closing)
                await turns()
                self.assertFalse(accepted.close_delivered, "the close did not wait for its held input")
                server_end.closed.set()
                with self.assertRaisesRegex(OSError, "channel closed"):
                    await asyncio.wait_for(closing, 3)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())

    def test_a_read_that_fails_under_a_finishing_close_ends_it(self) -> None:
        async def run(frames: int, waiting: bool) -> None:
            server, client = Host(), Host()
            client.publish("notes", lambda _verb, _args: None)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            served = accepted.serve()
            pending: list[asyncio.Future] = [served, dialed.serve()]
            lost = OSError("read failed")
            try:
                notes = await asyncio.wait_for(accepted.fetch("notes"), 3)
                client_end.held = bytearray()
                if waiting:
                    # The close waits for this call, which the lost channel ends.
                    pending.append(asyncio.ensure_future(accepted.fetch("unanswered")))
                await turns()
                # Each tell is one frame. The first is taken and never written.
                server_end.stuck = True
                for _ in range(frames):
                    await accepted.tell(notes, "note", [])
                await turns()
                closing = asyncio.ensure_future(accepted.close(pending=PendingWork.FINISH, grace_ms=None))
                pending.append(closing)
                await turns()
                self.assertEqual(accepted.close_delivered, not waiting)
                server_end.inbound.put_nowait(lost)
                if not frames:
                    await asyncio.wait_for(asyncio.gather(closing, served), 3)
                    self.assertEqual(accepted.terminal_failures, ())
                    return
                for ended in (closing, served):
                    with self.assertRaises((OSError, GlowcapError)) as caught:
                        await asyncio.wait_for(ended, 3)
                    self.assertIs(caught.exception, lost)
                # The core counts the taken frame as sent, so it reports only
                # the frames behind that one.
                verdicts = [str(verdict) for verdict in getattr(lost, "secondary", ())]
                self.assertEqual(len(verdicts), int(frames > 1), verdicts)
                self.assertTrue(all("QueuedOutputDiscarded" in verdict for verdict in verdicts), verdicts)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        for frames, waiting in ((0, True), (1, True), (3, True), (1, False), (3, False)):
            with self.subTest(frames=frames, waiting=waiting):
                asyncio.run(run(frames, waiting))

    def test_a_last_write_that_fails_after_the_stream_ends_settles_the_close(self) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            server_end, client_end = held_pair()
            accepted, _dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            served = accepted.serve()
            pending: list[asyncio.Future] = [served]
            lost = OSError("write failed")
            try:
                await turns()
                server_end.unread = asyncio.Event()
                closing = asyncio.ensure_future(accepted.close(pending=PendingWork.FINISH, grace_ms=None))
                pending.append(closing)
                await turns()
                self.assertTrue(accepted.close_delivered)
                server_end.inbound.put_nowait(None)
                await turns()
                self.assertFalse(closing.done(), "the close did not wait for its last write")
                server_end.broken = lost
                server_end.unread.set()
                for ended in (closing, served):
                    with self.assertRaises(OSError) as caught:
                        await asyncio.wait_for(ended, 3)
                    self.assertIs(caught.exception, lost)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())

    def test_a_write_the_partner_reads_late_still_carries_every_reply(self) -> None:
        async def run(reply: str, calls: int) -> None:
            server, client = Host(), Host()
            server.set_session_limits(outbound_high_water_bytes=len(_FILLED))
            server.publish("filler", lambda _verb, _args: reply)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = []
            try:
                served = accepted.serve()
                filler = await asyncio.wait_for(dialed.fetch("filler"), 3)
                client_end.held = bytearray()
                pending += [dialed.send(filler, "run", []) for _ in range(calls)]
                await client.kick_actions()
                await dialed.written(dialed.request_flush())
                server_end.unread = asyncio.Event()
                # The write parks first, and the stream ends while it waits.
                for chunk in (bytes(client_end.held), None):
                    server_end.inbound.put_nowait(chunk)
                    await turns()
                self.assertFalse(served.done(), "serve ended while its write was parked")
                server_end.unread.set()
                await asyncio.wait_for(served, 3)
                self.assertEqual(await asyncio.wait_for(asyncio.gather(*pending), 3), [reply] * calls)
                self.assertEqual(accepted.terminal_failures, ())
            finally:
                await retire((server, client), (server_end, client_end), pending)

        # The parked write holds the only reply, then calls are held behind it.
        for reply, calls in (("done", 1), (_FILLED, 6)):
            with self.subTest(calls=calls):
                asyncio.run(run(reply, calls))

    def test_a_tell_the_ending_session_accepts_is_written(self) -> None:
        async def run(turn: int) -> bool:
            server, client = Host(), Host()
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            try:
                heard: list[object] = []
                client.publish("listener", lambda _verb, args: heard.append(args[0]))
                served, reading = accepted.serve(), dialed.serve()
                listener = await asyncio.wait_for(accepted.fetch("listener"), 3)
                server_end.inbound.put_nowait(None)
                for _ in range(turn):
                    await asyncio.sleep(0)
                sent = not accepted.is_closing
                if sent:
                    server.tell(listener, "progress", [turn])
                await asyncio.wait_for(served, 3)
                await asyncio.wait_for(reading, 3)
                self.assertEqual(heard, [turn] if sent else [])
                return sent
            finally:
                await retire((server, client), (server_end, client_end), [])

        # Send at each event loop turn between the end of the stream and the
        # close, so the last one falls just before the transport is reported.
        turn = 0
        while asyncio.run(run(turn)):
            turn += 1
        self.assertGreater(turn, 0)


class HeldInputTest(unittest.TestCase):
    """Taking a frame makes room for the input a Session held at its outbound
    mark. That input runs while the partner has yet to read the taken frame."""

    def test_a_held_call_runs_before_the_taken_frame_is_read(self) -> None:
        async def run(deferred: bool) -> None:
            server, client = Host(), Host()
            server.set_session_limits(outbound_high_water_bytes=len(_FILLED))
            ran = asyncio.Event()

            def work(_verb, _args):
                ran.set()
                return "worked"

            async def work_later(verb, args):
                await asyncio.sleep(0)
                return work(verb, args)

            server.publish("filler", lambda _verb, _args: _FILLED)
            server.publish("worker", work_later if deferred else work)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = []
            try:
                accepted.serve()
                filler = await asyncio.wait_for(dialed.fetch("filler"), 3)
                worker = await asyncio.wait_for(dialed.fetch("worker"), 3)
                client_end.held = bytearray()
                pending += [dialed.send(filler, "run", []), dialed.send(worker, "run", [])]
                await client.kick_actions()
                await dialed.written(dialed.request_flush())
                server_end.unread = asyncio.Event()
                server_end.inbound.put_nowait(bytes(client_end.held))

                await asyncio.wait_for(ran.wait(), 1)
                self.assertFalse(pending[0].done(), "the partner read the frame early")
                server_end.unread.set()
                self.assertEqual(await asyncio.wait_for(asyncio.gather(*pending), 3), [_FILLED, "worked"])
            finally:
                await retire((server, client), (server_end, client_end), pending)

        for deferred in (False, True):
            with self.subTest(deferred=deferred):
                asyncio.run(run(deferred))

    def test_a_held_answer_settles_before_the_taken_frame_is_read(self) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            server.set_session_limits(outbound_high_water_bytes=len(_FILLED))
            server.publish("filler", lambda _verb, _args: _FILLED)
            client.publish("oracle", lambda _verb, _args: "answered")
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = []
            try:
                accepted.serve()
                filler = await asyncio.wait_for(dialed.fetch("filler"), 3)
                oracle = await asyncio.wait_for(accepted.fetch("oracle"), 3)
                # The partner's call precedes its answer on the wire, and the
                # call's reply puts this side at its mark.
                client_end.held = bytearray()
                pending.append(dialed.send(filler, "run", []))
                await client.kick_actions()
                await dialed.written(dialed.request_flush())
                called = len(client_end.held)
                answer = accepted.send(oracle, "ask", [])
                pending.append(answer)
                async with asyncio.timeout(3):
                    while len(client_end.held) == called:
                        await asyncio.sleep(0)
                server_end.unread = asyncio.Event()
                server_end.inbound.put_nowait(bytes(client_end.held))

                self.assertEqual(await asyncio.wait_for(answer, 1), "answered")
                self.assertFalse(pending[0].done(), "the partner read the frame early")
                server_end.unread.set()
                self.assertEqual(await asyncio.wait_for(pending[0], 3), _FILLED)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())


class SessionWriterTest(unittest.TestCase):
    def test_finish_preserves_a_new_sealed_channel_failure(self) -> None:
        async def run() -> None:
            host, remote = Host(), Host()
            host.set_advertised_locator(
                Locator(_abi.TRANSPORT_NOISE_TCP, host.sealed_designator(), {}, "boolean-false")
            )
            session = Session._open_dialed_locator(
                host,
                Locator(_abi.TRANSPORT_NOISE_TCP, remote.sealed_designator(), {}, "boolean-false"),
                _SilentTransport(),
            )
            await host.kick_actions()
            await session.written(session.request_flush())
            closing = asyncio.create_task(session.close(pending=PendingWork.FINISH, grace_ms=None))
            try:
                await asyncio.sleep(0)
                self.assertTrue(session.is_closing)
                # An all-zero responder handshake has an invalid identity element.
                with self.assertRaises(GlowcapError) as caught:
                    await _pump._feed(session, bytes(8947))
                refusal = caught.exception
                self.assertEqual(refusal.code, _abi.ERR_CLOSED)
                self.assertIn("IdentityElement", str(refusal))
                for observe in (closing, session.closed()):
                    with self.assertRaises(GlowcapError) as observed:
                        await asyncio.wait_for(observe, 3)
                    self.assertIs(observed.exception, refusal)
            finally:
                session.close_transport()
                await asyncio.gather(closing, host.close(), remote.close(), return_exceptions=True)

        asyncio.run(run())

    def test_local_cancellation_does_not_become_a_wire_failure(self) -> None:
        async def run(resume: bool) -> None:
            host = Host()
            session = Session._open_dialed_locator(
                host,
                Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false"),
                _SilentTransport(),
            )
            closing = asyncio.create_task(session.close())
            try:
                # Start cancellation before the reader, while its close driver
                # and writer remain queued on the next event-loop turn.
                await asyncio.sleep(0)
                self.assertTrue(session.is_closing)
                if resume:
                    await _pump._resume_feed(session)
                else:
                    await _pump._feed(session, b"late bytes")
                await asyncio.wait_for(closing, 3)
                await asyncio.wait_for(session.closed(), 3)
                self.assertEqual(session.terminal_failures, ())
            finally:
                session.close_transport()
                await asyncio.gather(closing, host.close(), return_exceptions=True)

        for resume in (False, True):
            with self.subTest(resume=resume):
                asyncio.run(run(resume))

    def test_feed_refusal_precedes_abort_delivery_failure(self) -> None:
        async def run(chunk: bytes, code: int, fail_write: bool, fail_diagnostic: bool) -> None:
            write_failure = OSError("abort delivery failed")
            diagnostic_failure = RuntimeError("abort diagnostic failed")

            class Transport:
                designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS
                reading = False

                async def read(self):
                    self.reading = True
                    return chunk

                async def write(self, data):
                    if self.reading and fail_write:
                        raise write_failure

                def close(self):
                    pass

            host = Host()
            session = Session._open_dialed_locator(
                host,
                Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false"),
                Transport(),
            )
            try:
                # The hello succeeds. Only the refusal's final drain may fail.
                await host.kick_actions()
                await session.written(session.request_flush())
                with patch.object(_pump, "last_abort", wraps=_pump.last_abort) as last_abort:
                    if fail_diagnostic:
                        last_abort.side_effect = diagnostic_failure
                    with self.assertRaises(GlowcapError) as caught:
                        await asyncio.wait_for(session.serve(), 3)
                refusal = caught.exception
                self.assertEqual(refusal.code, code)
                if fail_diagnostic:
                    self.assertEqual(refusal.secondary, (diagnostic_failure,))
                elif code == _abi.ERR_CODEC:
                    self.assertIsNotNone(refusal.abort)
                    self.assertEqual(refusal.abort.error_name, "MalformedFrame")
                for observe in (session.closed, session.close, session.closed):
                    with self.assertRaises(GlowcapError) as observed:
                        await asyncio.wait_for(observe(), 3)
                    self.assertIs(observed.exception, refusal)
                expected = (refusal,)
                if fail_diagnostic:
                    expected += (diagnostic_failure,)
                if fail_write:
                    expected += (write_failure,)
                self.assertEqual(session.terminal_failures, expected)
            finally:
                session.close_transport()
                # Cleanup may observe the failure under test too. It must not
                # replace a failing assertion with a second teardown exception.
                await asyncio.gather(host.close(), return_exceptions=True)

        for chunk, code in ((b"this is not a frame", _abi.ERR_CODEC), (b"2000000:", _abi.ERR_FRAME_TOO_LARGE)):
            for fail_write in (False, True):
                for fail_diagnostic in (False, True):
                    with self.subTest(code=code, fail_write=fail_write, fail_diagnostic=fail_diagnostic):
                        asyncio.run(run(chunk, code, fail_write, fail_diagnostic))

    def test_the_drain_only_wakes_the_writer(self) -> None:
        session = _Session()
        handlers = _Handlers(_Host(session))
        asyncio.run(handlers.flush(Flush(session_ptr=7)))
        asyncio.run(handlers.close(Close(session_ptr=7, result=3)))
        self.assertEqual(session.calls, ["request_flush", "close_after_flush 3"])

    def test_a_write_failure_stays_with_the_session(self) -> None:
        async def run() -> None:
            owner = _Owner(OSError("write refused"))
            outbound = Outbound(owner)
            await outbound.written(outbound.request())
            await outbound.exited()
            # The failed pass retired the session, so later frames never leave.
            with self.assertRaises(GlowcapError) as caught:
                await outbound.written(outbound.request())
            self.assertEqual(caught.exception.code, _abi.ERR_CLOSED)
            self.assertEqual(owner.events, ["flush", "retired"])

        asyncio.run(run())

    def test_close_waits_for_the_frames_queued_ahead_of_it(self) -> None:
        async def run() -> None:
            owner = _Owner()
            owner.gate = asyncio.Event()
            outbound = Outbound(owner)
            outbound.request()
            await asyncio.sleep(0)
            # CLOSE lands while the first pass is writing.
            outbound.close_after_flush(0)
            self.assertTrue(outbound.close_delivered)
            owner.gate.set()
            await outbound.exited()
            self.assertEqual(owner.events, ["flush", "flush", "close_transport", "finish_close 0"])

        asyncio.run(run())

    def test_close_after_a_retired_writer_still_settles(self) -> None:
        async def run() -> None:
            owner = _Owner(OSError("write refused"))
            outbound = Outbound(owner)
            outbound.request()
            await outbound.exited()
            outbound.close_after_flush(5)
            self.assertEqual(owner.events, ["flush", "retired", "close_transport", "finish_close 5"])

        asyncio.run(run())

    def test_a_cancelled_writer_settles_its_waiters(self) -> None:
        async def run() -> None:
            owner = _Owner()
            owner.gate = asyncio.Event()
            outbound = Outbound(owner)
            outbound.request()
            outbound.close_after_flush(0)
            await asyncio.sleep(0)
            owner.tasks[0].cancel()
            await outbound.exited()
            with self.assertRaises(GlowcapError):
                await outbound.written(outbound.request())
            self.assertEqual(owner.events, ["flush", "finish_close 0"])

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
