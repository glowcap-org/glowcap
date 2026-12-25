"""What a closing session waits for, and which failure it reports: its last
writes, for a bounded time, and not a read it no longer needs."""

from __future__ import annotations

import asyncio
import unittest
from unittest.mock import patch

from glowcap import Host, Locator, PendingWork, _action, _pump, tcp
from glowcap import _constants as _abi
from glowcap._errors import GlowcapError
from glowcap._host import progress as _progress
from glowcap._session import Session
from held_channel import accept, dial, held_pair, retire, turns


class _UnreadChannel:
    """A channel whose partner reads nothing: a write parks, and a close waits
    on the bytes it still holds, until the channel is aborted."""

    designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS

    def __init__(self) -> None:
        self.aborted = asyncio.Event()
        self.write_started = asyncio.Event()

    async def read(self) -> bytes | None:
        await self.aborted.wait()
        return None

    async def write(self, data: bytes) -> None:
        self.write_started.set()
        await self.aborted.wait()
        raise ConnectionResetError("aborted")

    def close(self) -> None:
        pass

    def abort(self) -> None:
        self.aborted.set()

    async def wait_closed(self) -> None:
        await self.aborted.wait()


class _NoAbortChannel(_UnreadChannel):
    """An unread channel that offers no way to drop its bytes. Its ``close``
    ends the read alone, so only the Session can end the other two waits."""

    abort = None

    def __init__(self) -> None:
        super().__init__()
        self.closed = asyncio.Event()

    async def read(self) -> bytes | None:
        await self.closed.wait()
        return None

    def close(self) -> None:
        self.closed.set()


async def _settle() -> None:
    """Run every callback that is ready, so a wait still pending has parked."""
    for _ in range(10):
        await asyncio.sleep(0)


class SessionCloseDeadlineTest(unittest.TestCase):
    def test_a_channel_without_an_abort_cannot_hold_a_close(self) -> None:
        async def run(close_session: bool) -> None:
            host = Host()
            channel = _NoAbortChannel()
            session = Session._open_dialed_locator(
                host, Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false"), channel
            )
            await host.kick_actions()
            session.request_flush()
            await asyncio.wait_for(channel.write_started.wait(), 3)
            with patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", 20):
                with self.assertRaises(GlowcapError) as closed:
                    await asyncio.wait_for((session if close_session else host).close(), 3)
            self.assertEqual(closed.exception.code, _abi.ERR_TIMEOUT)
            self.assertEqual([failure.code for failure in session.terminal_failures], [_abi.ERR_TIMEOUT])
            await asyncio.wait_for(session.writer_exited(), 3)
            if close_session:
                await asyncio.wait_for(host.close(), 3)

        for close_session in (True, False):
            with self.subTest(close_session=close_session):
                asyncio.run(run(close_session))

    def test_host_close_ends_a_session_whose_partner_never_reads(self) -> None:
        async def run() -> None:
            host = Host()
            channel = _UnreadChannel()
            session = Session._open_dialed_locator(
                host, Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false"), channel
            )
            try:
                # The hello is the write the partner never reads.
                await host.kick_actions()
                session.request_flush()
                await asyncio.wait_for(channel.write_started.wait(), 3)
                with patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", 20):
                    with self.assertRaises(GlowcapError) as closed:
                        await asyncio.wait_for(host.close(), 3)
                self.assertEqual(closed.exception.code, _abi.ERR_TIMEOUT)
                self.assertTrue(channel.aborted.is_set())
                self.assertEqual([failure.code for failure in session.terminal_failures], [_abi.ERR_TIMEOUT])
            finally:
                channel.abort()

        asyncio.run(run())

    def test_a_close_the_partner_reads_arms_no_failure(self) -> None:
        async def run() -> None:
            host = Host()
            channel = _UnreadChannel()
            # This partner reads: nothing parks, and the close completes at once.
            channel.aborted.set()
            session = Session._open_dialed_locator(
                host, Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false"), channel
            )
            with patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", 20):
                session.close_transport()
                await asyncio.wait_for(session._await_terminal(), 3)
            deadline = session._close_deadline
            assert deadline is not None
            self.assertTrue(deadline.cancelled())
            self.assertEqual(session.terminal_failures, ())
            await host.close()

        asyncio.run(run())

    def test_tcp_abort_ends_a_write_the_partner_never_reads(self) -> None:
        async def run() -> None:
            accepted: list[asyncio.StreamWriter] = []

            async def hold(_reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                writer.transport.pause_reading()
                accepted.append(writer)

            server = await asyncio.start_server(hold, "127.0.0.1", 0)
            port = server.sockets[0].getsockname()[1]
            channel = await tcp._open_byte_channel("127.0.0.1", port)
            try:
                # The socket buffers hold far less than this, so bytes remain
                # in the stream for as long as the partner reads nothing.
                writing = asyncio.ensure_future(channel.write(bytes(64 << 20)))
                await _settle()
                self.assertGreater(channel._writer.transport.get_write_buffer_size(), 0)
                self.assertFalse(writing.done(), "the write did not park on the unread stream")
                channel.close()
                closing = asyncio.ensure_future(channel.wait_closed())
                await _settle()
                self.assertGreater(channel._writer.transport.get_write_buffer_size(), 0)
                self.assertFalse(closing.done(), "a close finished with bytes the partner never read")
                channel.abort()
                # The parked write ends. asyncio wakes it without an error, and
                # the next write on the lost stream is the one that raises.
                await asyncio.wait_for(writing, 3)
                await asyncio.wait_for(closing, 3)
                with self.assertRaises(ConnectionError):
                    await channel.write(b"after the abort")
            finally:
                channel.abort()
                for writer in accepted:
                    writer.transport.abort()
                server.close()
                await server.wait_closed()

        asyncio.run(run())


class LastWriteTest(unittest.TestCase):
    """The read ends while one taken frame is unwritten, and that frame's own
    write then decides the close."""

    def _run(self, *, finish: bool, end_read, close_host: bool = False) -> None:
        async def run(outcome: str) -> None:
            server, client = Host(), Host()
            heard: list[str] = []
            never = asyncio.Event()

            async def notes(verb, _args) -> None:
                heard.append(verb)
                if verb == "wait":
                    await never.wait()

            client.publish("notes", notes)
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            served = accepted.serve()
            pending: list[asyncio.Future] = [served, dialed.serve()]
            lost = OSError("write failed")
            try:
                target = await asyncio.wait_for(accepted.fetch("notes"), 3)
                if finish:
                    # The close waits for this call, so no CLOSE is delivered.
                    pending.append(asyncio.ensure_future(accepted.send(target, "wait", [])))
                await turns()
                server_end.unread = asyncio.Event()
                await accepted.tell(target, "last", [])
                await turns()
                self.assertTrue(accepted.frame_unwritten)
                if finish:
                    close = accepted.close(pending=PendingWork.FINISH, grace_ms=None)
                else:
                    close = server.close() if close_host else accepted.close()
                closing = asyncio.ensure_future(close)
                pending.append(closing)
                await turns()
                self.assertEqual(accepted.close_delivered, not finish)
                end_read(served, server_end)
                await turns()
                self.assertFalse(closing.done(), "the close did not wait for its last write")
                if outcome == "unread":
                    with self.assertRaises(GlowcapError) as caught:
                        await asyncio.wait_for(closing, 3)
                    self.assertEqual(caught.exception.code, _abi.ERR_TIMEOUT)
                    self.assertNotIn("read failed", [str(error) for error in accepted.terminal_failures])
                    return
                if outcome == "failed":
                    server_end.broken = lost
                server_end.unread.set()
                if outcome == "failed":
                    with self.assertRaises(OSError) as raised:
                        await asyncio.wait_for(closing, 3)
                    self.assertIs(raised.exception, lost)
                    self.assertEqual(accepted.terminal_failures, (lost,))
                else:
                    await asyncio.wait_for(closing, 3)
                    self.assertEqual(accepted.terminal_failures, ())
                    await turns()
                    self.assertEqual(heard[-1:], ["last"])
            finally:
                never.set()
                await retire((server, client), (server_end, client_end), pending)

        for outcome in ("written", "failed", "unread"):
            with (
                self.subTest(outcome=outcome),
                patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", 100 if outcome == "unread" else 5000),
            ):
                asyncio.run(run(outcome))

    def test_a_read_that_fails_under_a_cancelling_close_leaves_its_last_write_to_decide(self) -> None:
        def fail_read(_served, channel) -> None:
            channel.inbound.put_nowait(OSError("read failed"))

        for close_host in (False, True):
            with self.subTest(close_host=close_host):
                self._run(finish=False, end_read=fail_read, close_host=close_host)

    def test_a_cancelled_serve_under_a_finishing_close_leaves_its_last_write_to_decide(self) -> None:
        self._run(finish=True, end_read=lambda served, _channel: served.cancel())

    def test_a_failed_read_that_costs_no_owed_output_is_a_clean_close(self) -> None:
        async def run(ending: str, written: bool) -> None:
            server, client = Host(), Host()
            never = asyncio.Event()
            client.publish("notes", lambda _verb, _args: never.wait())
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            served = accepted.serve()
            pending: list[asyncio.Future] = [served, dialed.serve()]
            lost = OSError("write failed")
            read_failure = OSError("read failed")
            finish = PendingWork.FINISH
            try:
                target = await asyncio.wait_for(accepted.fetch("notes"), 3)
                if ending != "final abort":
                    pending.append(asyncio.ensure_future(accepted.send(target, "wait", [])))
                await turns()
                server_end.unread = asyncio.Event()
                if ending != "final abort":
                    await accepted.tell(target, "last", [])
                    await turns()
                    self.assertTrue(accepted.frame_unwritten)
                if ending == "final abort":
                    closing = asyncio.ensure_future(accepted.close(pending=finish, grace_ms=None))
                elif ending == "session grace":
                    closing = asyncio.ensure_future(accepted.close(pending=finish, grace_ms=1))
                elif ending == "host grace":
                    closing = asyncio.ensure_future(server.close(pending=finish, grace_ms=1))
                else:
                    # The read fails before the Host's close reaches the session.
                    server_end.inbound.put_nowait(read_failure)
                    started = server._start_release()
                    assert started is not None
                    self.assertFalse(accepted.close_delivered)
                    closing = asyncio.ensure_future(started)
                pending.append(closing)
                if ending != "host cancel":
                    async with asyncio.timeout(3):
                        while not accepted.close_delivered:
                            await asyncio.sleep(0.001)
                    self.assertTrue(accepted.frame_unwritten)
                    server_end.inbound.put_nowait(read_failure)
                await turns()
                self.assertFalse(closing.done(), "the close did not wait for its last write")
                if not written:
                    server_end.broken = lost
                server_end.unread.set()
                await asyncio.wait((closing,), timeout=3)
                error = closing.exception()
                if not written:
                    self.assertEqual(accepted.terminal_failures[:1], (lost,))
                    self.assertNotIn(read_failure, accepted.terminal_failures)
                elif ending.endswith("grace"):
                    self.assertIsInstance(error, GlowcapError)
                    self.assertEqual(getattr(error, "code", None), _abi.ERR_TIMEOUT)
                    self.assertNotIn(read_failure, accepted.terminal_failures)
                else:
                    self.assertIsNone(error)
                    self.assertEqual(accepted.terminal_failures, ())
            finally:
                never.set()
                await retire((server, client), (server_end, client_end), pending)

        for ending in ("final abort", "session grace", "host grace", "host cancel"):
            for written in (True, False):
                with self.subTest(ending=ending, written=written):
                    asyncio.run(run(ending, written))

    def test_a_read_that_fails_after_the_session_closed_is_no_failure(self) -> None:
        async def run(asked: bool) -> None:
            server, client = Host(), Host()
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            served = accepted.serve()
            read_failure = OSError("read failed")
            deliver_close = accepted.close_after_flush

            def deliver_close_as_the_read_fails(result: int) -> None:
                server_end.inbound.put_nowait(read_failure)
                deliver_close(result)

            try:
                await turns()
                with patch.object(accepted, "close_after_flush", deliver_close_as_the_read_fails):
                    if asked:
                        await asyncio.wait_for(accepted.close(), 3)
                    else:
                        # The partner's abort reaches the Host outside the serve
                        # loop, so the Host's CLOSE finds the loop in its read.
                        client_end.held = bytearray()
                        client_end.close = lambda: None
                        await asyncio.wait_for(dialed.close(), 3)
                        abort = bytes(client_end.held)
                        rc = _pump._host.glowcap_host_session_feed_bytes(accepted.raw, abort, len(abort))
                        self.assertEqual(rc, _abi.OK)
                        server.schedule_kick()
                    await asyncio.wait((served,), timeout=3)
                self.assertTrue(accepted.close_delivered)
                self.assertIsNone(served.exception())
                self.assertEqual(accepted.terminal_failures, ())
            finally:
                await retire((server, client), (server_end, client_end), [served])

        for asked in (True, False):
            with self.subTest(asked=asked):
                asyncio.run(run(asked))


class TransportReportTest(unittest.TestCase):
    """What the Host is told when a session's transport ends."""

    def _end(self, body) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            client.publish("notes", lambda _verb, _args: None)
            ends = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
            pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
            try:
                target = await asyncio.wait_for(accepted.fetch("notes"), 3)
                await turns()
                await body(accepted, target)
            finally:
                await retire((server, client), ends, pending)

        asyncio.run(run())

    def test_a_taken_frame_that_cannot_be_copied_counts_as_unwritten(self) -> None:
        async def body(accepted, target) -> None:
            lost = MemoryError("no room for the frame")
            with patch.object(_pump, "_copy_managed_frame", side_effect=lost):
                await accepted.tell(target, "last", [])
                with self.assertRaises(MemoryError) as raised:
                    await asyncio.wait_for(accepted.serve(), 3)
            self.assertIs(raised.exception, lost)
            (verdict,) = getattr(lost, "secondary", ())
            self.assertIn("QueuedOutputDiscarded", str(verdict))

        self._end(body)

    def test_a_refused_report_is_made_again_at_release(self) -> None:
        async def body(accepted, _target) -> None:
            report = _pump._host.glowcap_host_session_transport_closed
            raw = accepted.raw
            answers: list[int] = []

            def refuse_once(*args) -> int:
                if args[0] is not raw:
                    return report(*args)
                answers.append(report(*args) if answers else _abi.ERR_INVALID_ARGUMENT)
                return answers[-1]

            with patch.object(_pump._host, "glowcap_host_session_transport_closed", refuse_once):
                accepted.transport.inbound.put_nowait(None)
                with self.assertRaises(GlowcapError) as raised:
                    await asyncio.wait_for(accepted.serve(), 3)
            self.assertEqual(raised.exception.code, _abi.ERR_INVALID_ARGUMENT)
            self.assertEqual(answers, [_abi.ERR_INVALID_ARGUMENT, _abi.OK])

        self._end(body)


class _FailingDrains:
    """Fails one Host's action drains: the first ``refusals`` of them, or all
    of them until ``recover`` when it is ``None``. It patches the retry
    interval and the close deadline down, so no test sleeps for the real ones."""

    RETRY_MS = 5
    CLOSE_MS = 60

    def __init__(self, host: Host, refusals: int | None = None, close_ms: int = CLOSE_MS) -> None:
        drain = _action._host.glowcap_host_pump_drain
        self.refused: list[float] = []

        def refuse(raw, *rest) -> int:
            if raw is host.raw and (refusals is None or len(self.refused) < refusals):
                self.refused.append(asyncio.get_running_loop().time())
                return _abi.ERR_INTERNAL
            return drain(raw, *rest)

        self._patches = (
            patch.object(_action._host, "glowcap_host_pump_drain", refuse),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", self.RETRY_MS),
            patch.object(_abi, "HOST_TRANSPORT_CLOSE_MS", close_ms),
        )

    def __enter__(self) -> _FailingDrains:
        for each in self._patches:
            each.start()
        return self

    def __exit__(self, *_exc) -> None:
        for each in self._patches:
            each.stop()


class FailedDrainTest(unittest.TestCase):
    """A Host drain that fails is the Host's failure and no session's. The Host
    tries again at one interval, and only an ending session stops waiting."""

    def _with_pair(self, body) -> None:
        async def run() -> None:
            server, client = Host(), Host()
            listeners: list = []
            heard: list[str] = []
            server.publish("worker", lambda _verb, args: listeners.append(server.retain(args[0])))
            server.publish("echo", lambda _verb, args: args[0])
            server_end, client_end = held_pair()
            accepted, dialed = await asyncio.gather(accept(server, server_end), dial(client, client_end))
            pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
            try:
                worker = await asyncio.wait_for(dialed.fetch("worker"), 3)
                await dialed.send(worker, "run", [dialed.spawn(lambda verb, _args: heard.append(verb))])
                await turns()
                self.assertEqual(server.take_failures(), ())
                await body(server, accepted, dialed, server_end, listeners[0], heard)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        asyncio.run(run())

    def _assert_one_record(self, host: Host) -> None:
        self.assertEqual([failure.operation for failure in host.take_failures()], ["host.drain"])
        self.assertEqual(host.terminal_failures, ())

    def test_an_open_session_keeps_its_output_and_hears_nothing(self) -> None:
        async def body(server, accepted, dialed, _end, listener, heard) -> None:
            echo = await asyncio.wait_for(dialed.fetch("echo"), 3)
            await turns()
            # The outage outlasts the close deadline, which bounds no open session.
            with _FailingDrains(server, 6, close_ms=10) as drains:
                server.tell(listener, "last", [])
                # Other verbs and input during the outage make no extra try.
                for _ in range(20):
                    server.schedule_kick()
                    await server.kick_actions()
                echoed = dialed.send(echo, "echo", ["back"])
                self.assertEqual(await asyncio.wait_for(echoed, 3), "back")
            self.assertEqual(len(drains.refused), 6)
            gaps = [later - earlier for earlier, later in zip(drains.refused, drains.refused[1:], strict=False)]
            self.assertGreaterEqual(min(gaps), drains.RETRY_MS / 1000 * 0.8)
            self.assertEqual(heard, ["last"])
            self.assertFalse(accepted.released)
            self.assertEqual(accepted.terminal_failures, ())
            self._assert_one_record(server)

        self._with_pair(body)

    def test_an_ended_stream_waits_for_a_drain_that_recovers(self) -> None:
        async def body(server, accepted, _dialed, end, listener, heard) -> None:
            with _FailingDrains(server, 3, close_ms=3000):
                server.tell(listener, "last", [])
                end.inbound.put_nowait(None)
                await asyncio.wait_for(accepted.serve(), 3)
                await turns()
            self.assertEqual(heard, ["last"])
            self.assertEqual(accepted.terminal_failures, ())
            self._assert_one_record(server)

        self._with_pair(body)

    def test_a_drain_that_never_recovers_times_out_each_ending_session(self) -> None:
        for ending in ("end of stream", "session close", "host close"):

            async def body(server, accepted, _dialed, end, listener, _heard, ending=ending) -> None:
                with _FailingDrains(server):
                    server.tell(listener, "last", [])
                    if ending == "end of stream":
                        end.inbound.put_nowait(None)
                    joined = {
                        "end of stream": accepted.serve,
                        "session close": accepted.close,
                        "host close": server.close,
                    }[ending]()
                    with self.assertRaises(GlowcapError) as caught:
                        await asyncio.wait_for(joined, 3)
                    self.assertEqual(caught.exception.code, _abi.ERR_TIMEOUT)
                    self.assertIn("no memory", str(caught.exception))
                    self.assertTrue(end.closed.is_set())
                    self.assertTrue(accepted.released)
                verdicts = [str(verdict) for verdict in caught.exception.secondary]
                # Only the end of the stream still owed the partner its output.
                self.assertEqual(len(verdicts), int(ending == "end of stream"), verdicts)
                self.assertTrue(all("QueuedOutputDiscarded" in verdict for verdict in verdicts), verdicts)

            with self.subTest(ending=ending):
                self._with_pair(body)

    def test_a_failed_action_is_listed_once_and_stays_off_the_close(self) -> None:
        failure = RuntimeError("the action failed")

        async def fail(*_args) -> None:
            raise failure

        async def run(arm: str) -> None:
            host = Host()
            if arm == "cancel dial":
                with patch.object(host, "cancel_dial_task", fail):
                    host.start_dial_cancellation(1, 0)
                    await turns()
            else:
                parked: list = [([None], False, None), ([], False, None)]
                with (
                    patch.object(_progress, "_park_actions", lambda _host: parked.pop(0)),
                    patch.object(_progress, "_run_action", fail),
                ):
                    await host.kick_actions()
            events = [(event.operation, event.primary_message) for event in host.take_failures()]
            self.assertEqual(events, [("host.action", str(failure))])
            await asyncio.wait_for(host.close(), 3)
            self.assertEqual(host.take_failures(), ())

        for arm in ("drained", "cancel dial"):
            with self.subTest(arm=arm):
                asyncio.run(run(arm))

    def test_a_handshake_keeps_its_own_deadline(self) -> None:
        async def run(refusals: int | None) -> None:
            server, client = Host(), Host()
            server_end, client_end = held_pair()
            pending: list[asyncio.Future] = []
            locator = Locator(_abi.TRANSPORT_TCP, tcp.address_designator("127.0.0.1", 1), {}, "boolean-false")
            try:
                with _FailingDrains(server, refusals, close_ms=10):
                    opening = Session.establish_dialed_locator(
                        server,
                        locator,
                        server_end,
                        verified_channel_key=None,
                        handshake_timeout_ms=3000 if refusals else 40,
                    )
                    if refusals:
                        pending.append(asyncio.ensure_future(accept(client, client_end)))
                        session = await opening
                        self.assertEqual(session.terminal_failures, ())
                    else:
                        with self.assertRaises(GlowcapError) as caught:
                            await opening
                        self.assertEqual(caught.exception.code, _abi.ERR_TIMEOUT)
                        self.assertIn("handshake", str(caught.exception))
                self._assert_one_record(server)
            finally:
                await retire((server, client), (server_end, client_end), pending)

        for refusals in (4, None):
            with self.subTest(refusals=refusals):
                asyncio.run(run(refusals))

    def test_a_failed_drain_is_charged_to_no_later_call(self) -> None:
        async def body(server, accepted, _dialed, end, listener, _heard) -> None:
            with _FailingDrains(server):
                server.tell(listener, "last", [])
                end.inbound.put_nowait(None)
                with self.assertRaises(GlowcapError):
                    await asyncio.wait_for(accepted.serve(), 3)
            # The Host is still in its retry when a new partner arrives.
            partner = Host()
            partner.publish("echo", lambda _verb, args: args[0])
            ends = held_pair()
            pending: list[asyncio.Future] = []
            try:
                later, other = await asyncio.wait_for(
                    asyncio.gather(accept(server, ends[0]), dial(partner, ends[1])), 3
                )
                pending = [later.serve(), other.serve()]
                echo = await asyncio.wait_for(later.fetch("echo"), 3)
                self.assertEqual(await asyncio.wait_for(later.send(echo, "echo", ["back"]), 3), "back")
                await asyncio.wait_for(later.close(), 3)
                self.assertEqual(later.terminal_failures, ())
                self._assert_one_record(server)
            finally:
                await retire((partner,), ends, pending)

        self._with_pair(body)


if __name__ == "__main__":
    unittest.main()
