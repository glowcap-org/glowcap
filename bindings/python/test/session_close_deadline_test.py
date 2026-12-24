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


class SessionCloseDeadlineTest(unittest.TestCase):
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
                with patch.object(_abi, "BINDING_SESSION_CLOSE_TIMEOUT_MS", 20):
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
            with patch.object(_abi, "BINDING_SESSION_CLOSE_TIMEOUT_MS", 20):
                session.close_transport()
                await asyncio.wait_for(session._await_terminal(), 3)
                await asyncio.sleep(0.05)
            self.assertEqual(session.terminal_failures, ())
            await host.close()

        asyncio.run(run())

    def test_tcp_abort_ends_a_write_the_partner_never_reads(self) -> None:
        async def run() -> None:
            accepted: list[asyncio.StreamWriter] = []

            async def hold(_reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                accepted.append(writer)

            server = await asyncio.start_server(hold, "127.0.0.1", 0)
            port = server.sockets[0].getsockname()[1]
            channel = await tcp._open_byte_channel("127.0.0.1", port)
            try:
                writing = asyncio.ensure_future(channel.write(bytes(64 << 20)))
                await asyncio.sleep(0.05)
                self.assertFalse(writing.done(), "the write did not park on the unread stream")
                channel.close()
                closing = asyncio.ensure_future(channel.wait_closed())
                await asyncio.sleep(0.05)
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
