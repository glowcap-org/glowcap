"""Managed relay route projection: validate before I/O and preserve route bytes."""

from __future__ import annotations

import asyncio
import json
import unittest
from pathlib import Path

from glowcap import Locator, Runtime, _constants, relay
from glowcap._errors import GlowcapError

DESIGNATOR = "ab" * 32
CORPUS = json.loads((Path(__file__).parents[3] / "test/net/fixtures/relay_routes.json").read_text())


class RelayDialTests(unittest.TestCase):
    def test_a_provider_refuses_trust_it_cannot_read(self) -> None:
        for unreadable in (b"", b"not a certificate", b"\xff\xfe"):
            with self.subTest(trust_pem=unreadable), self.assertRaises(GlowcapError) as refused:
                relay.RelayRuntime(relay.RelayConfig("wss://relay.example.test/relay", trust_pem=unreadable)).release()
            self.assertEqual(refused.exception.code, _constants.ERR_INVALID_ARGUMENT)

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
                locator = relay.keyed.locator(DESIGNATOR, route)
            else:
                configured = route
                locator = Locator(_constants.TRANSPORT_KEYED_RELAY, DESIGNATOR, {}, "map")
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


class RelayRouteTests(unittest.TestCase):
    def test_route_refuses_a_noncanonical_designator(self) -> None:
        with self.assertRaisesRegex(GlowcapError, "64 lowercase hexadecimal"):
            relay.keyed.locator("AB" * 32, "wss://relay.example.test/")

    def test_a_sealed_name_is_admitted_on_the_sealed_profile_alone(self) -> None:
        route = "wss://relay.example.test/"
        sealed = DESIGNATOR + "cd" * 32
        self.assertEqual(relay.noise.locator(sealed, route).designator, sealed)
        with self.assertRaisesRegex(GlowcapError, "128 lowercase hexadecimal"):
            relay.noise.locator(DESIGNATOR, route)
        with self.assertRaisesRegex(GlowcapError, "64 lowercase hexadecimal"):
            relay.keyed.locator(sealed, route)

    def test_route_matches_the_binding_neutral_ffi_corpus(self) -> None:
        self.assertEqual(CORPUS["designator"], DESIGNATOR)
        for case in CORPUS["accepted"]:
            route = case["route"]
            self.assertEqual(relay.keyed.locator(DESIGNATOR, route).hints, {"rendezvous-relay": route})
        for route in CORPUS["rejected"]:
            with self.subTest(route=route), self.assertRaises(GlowcapError):
                relay.keyed.locator(DESIGNATOR, route)


if __name__ == "__main__":
    unittest.main()
