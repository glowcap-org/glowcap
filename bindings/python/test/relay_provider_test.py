"""Relay provider dials: refusals, route selection and the handshake budget."""

from __future__ import annotations

import asyncio
import unittest

from glowcap import Locator, Runtime, _constants, relay
from glowcap._errors import GlowcapError

DESIGNATOR = "ab" * 32


class RelayDialTests(unittest.TestCase):
    def test_a_provider_refuses_trust_it_cannot_read(self) -> None:
        for unreadable in (b"", b"not a certificate", b"\xff\xfe"):
            with self.subTest(trust_pem=unreadable), self.assertRaises(GlowcapError) as refused:
                relay.RelayRuntime(relay.RelayConfig("wss://relay.example.test/relay", trust_pem=unreadable)).release()
            self.assertEqual(refused.exception.code, _constants.ERR_INVALID_ARGUMENT)

    def test_a_dial_refuses_a_locator_the_library_does_not_admit(self) -> None:
        route = "ws://127.0.0.1:1/relay"
        refused_locators = {
            "route with a fragment": relay.clear_keyed.locator(DESIGNATOR, "ws://127.0.0.1:1/#"),
            "empty route": relay.clear_keyed.locator(DESIGNATOR, ""),
            "designator in capitals": relay.clear_keyed.locator(DESIGNATOR.upper(), route),
            "sealed name on the clear profile": relay.clear_keyed.locator(DESIGNATOR + "cd" * 32, route),
            "clear name on the sealed profile": relay.noise.locator(DESIGNATOR, route),
        }

        async def dial(locator: Locator) -> None:
            provider = relay.provider(relay.RelayConfig.dial_only(route))
            async with Runtime.open(providers=[provider], handshake_timeout_ms=2_000) as runtime:
                await runtime.connect(locator)

        for name, locator in refused_locators.items():
            with self.subTest(name), self.assertRaises(GlowcapError) as refused:
                asyncio.run(asyncio.wait_for(dial(locator), 5))
            self.assertEqual(refused.exception.code, _constants.ERR_INVALID_ARGUMENT)
            if "route" in name:
                self.assertIn("InvalidRelayHint", str(refused.exception))

    def test_a_silent_relay_ends_the_dial_at_its_handshake_budget(self) -> None:
        """A locator with no hint dials the configured relay, and one with a
        hint dials the route it names. Neither waits past the budget for a
        relay that never answers the upgrade."""

        async def dial(hinted: bool) -> bytes:
            requests: asyncio.Queue[bytes] = asyncio.Queue()
            held: list[asyncio.StreamWriter] = []

            async def hold(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                held.append(writer)
                requests.put_nowait(await reader.readline())

            server = await asyncio.start_server(hold, "127.0.0.1", 0)
            route = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/relay"
            if hinted:
                configured = "ws://127.0.0.1:1/relay"
                locator = relay.clear_keyed.locator(DESIGNATOR, route)
            else:
                configured = route
                locator = Locator(_constants.TRANSPORT_CLEAR_KEYED_RELAY, DESIGNATOR, {}, "map")
            try:
                async with Runtime.open(
                    providers=[relay.provider(relay.RelayConfig.dial_only(configured))], handshake_timeout_ms=200
                ) as runtime:
                    with self.assertRaises(GlowcapError) as refused:
                        await runtime.connect(locator)
                self.assertEqual(refused.exception.code, _constants.ERR_TIMEOUT)
                return requests.get_nowait()
            finally:
                server.close()
                for writer in held:
                    writer.close()

        for hinted in (False, True):
            with self.subTest(hinted=hinted):
                request = asyncio.run(asyncio.wait_for(dial(hinted), 5))
                self.assertEqual(request, f"GET /relay?rendezvous={DESIGNATOR} HTTP/1.1\r\n".encode())


if __name__ == "__main__":
    unittest.main()
