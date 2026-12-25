"""A session that never reaches its caller is released, and so is its transport."""

from __future__ import annotations

import asyncio
import unittest

from glowcap import Host
from glowcap import _constants as _abi
from glowcap._errors import GlowcapError
from glowcap._loop.dialing import _DialingMixin
from glowcap._session import Session


class _Transport:
    designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS

    def __init__(self) -> None:
        self.closed = 0

    def close(self) -> None:
        self.closed += 1


class _Loop(_DialingMixin):
    """The dialing owner over a driver that opens whatever session a test hands it."""

    def __init__(self) -> None:
        self.dials: list[asyncio.Future[int]] = []
        self.released: list[int] = []

    def _started_loop(self) -> asyncio.AbstractEventLoop:
        return asyncio.get_running_loop()

    def _begin_dial(self, locator, future: asyncio.Future[int]) -> None:
        self.dials.append(future)

    def schedule_step(self) -> None:
        pass

    def _rearm_progress_timer(self) -> None:
        pass

    def _discard_session(self, handle: int) -> None:
        self.released.append(handle)


class SessionRollbackTests(unittest.TestCase):
    def test_refused_accept_closes_its_transport(self) -> None:
        async def scenario() -> None:
            host = Host()
            transport = _Transport()
            try:
                with self.assertRaises(GlowcapError):
                    await Session.establish_accepted(host, "", "", transport, verified_channel_key=None)
                self.assertEqual(transport.closed, 1)
            finally:
                await host.close()

        asyncio.run(scenario())

    def test_accept_without_a_designator_scheme_closes_its_transport(self) -> None:
        async def scenario() -> None:
            host = Host()
            transport = _Transport()
            transport.designator_scheme = None
            try:
                with self.assertRaises(GlowcapError) as refused:
                    await Session.establish_accepted(host, "tcp", "", transport, verified_channel_key=None)
                self.assertEqual(refused.exception.code, _abi.ERR_INVALID_ARGUMENT)
                self.assertEqual(transport.closed, 1)
            finally:
                await host.close()

        asyncio.run(scenario())

    def test_dial_cancelled_after_open_releases_the_session(self) -> None:
        async def scenario() -> None:
            loop = _Loop()
            dialing = asyncio.ensure_future(loop.dial("ocapn://example.tcp"))
            await asyncio.sleep(0)
            (opened,) = loop.dials
            # The driver's OPENED event and the caller's cancellation land in one loop turn.
            opened.set_result(0x5E55)
            dialing.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await dialing
            self.assertEqual(loop.released, [0x5E55])

        asyncio.run(scenario())

    def test_dial_cancelled_while_pending_holds_no_session(self) -> None:
        async def scenario() -> None:
            loop = _Loop()
            dialing = asyncio.ensure_future(loop.dial("ocapn://example.tcp"))
            await asyncio.sleep(0)
            dialing.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await dialing
            self.assertEqual(loop.released, [])
            self.assertTrue(loop.dials[0].cancelled())

        asyncio.run(scenario())


if __name__ == "__main__":
    unittest.main()
