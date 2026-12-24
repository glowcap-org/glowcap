"""A closing session waits a bounded time for a partner that stops reading."""

from __future__ import annotations

import asyncio
import unittest
from unittest.mock import patch

from glowcap import Host, Locator, tcp
from glowcap import _constants as _abi
from glowcap._errors import GlowcapError
from glowcap._session import Session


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
            with patch.object(_abi, "DRIVER_TRANSPORT_CLOSE_MS", 20):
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
                with patch.object(_abi, "DRIVER_TRANSPORT_CLOSE_MS", 20):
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
            with patch.object(_abi, "DRIVER_TRANSPORT_CLOSE_MS", 20):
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


if __name__ == "__main__":
    unittest.main()
