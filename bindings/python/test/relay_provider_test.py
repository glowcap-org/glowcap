"""Managed relay route projection: validate before I/O and preserve route bytes."""

from __future__ import annotations

import asyncio
import json
import ssl
import unittest
from pathlib import Path
from unittest import mock

from glowcap import _constants, relay
from glowcap._errors import GlowcapError

DESIGNATOR = "ab" * 32
TLS_ROOT = (Path(__file__).parents[3] / "test/net/fixtures/tls_root.pem").read_bytes()
CORPUS = json.loads((Path(__file__).parents[3] / "test/net/fixtures/relay_routes.json").read_text())


class RelayRouteTests(unittest.TestCase):
    def test_managed_connector_refuses_alias_configuration(self) -> None:
        config = relay.RelayConfig("ws://127.0.0.1:8080/relay", relay_alias_url="wss://relay.example.test/relay")
        with self.assertRaisesRegex(GlowcapError, "relay archive.s provider"):
            relay.connector(config)

    def test_connector_trusts_only_the_configured_roots(self) -> None:
        context = relay._trust_context(TLS_ROOT)
        assert context is not None
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(context.check_hostname)
        self.assertEqual(context.cert_store_stats()["x509_ca"], 1)
        self.assertIsNone(relay._trust_context(None))

    def test_connector_refuses_trust_it_cannot_read(self) -> None:
        for unreadable in (b"", b"not a certificate", b"\xff\xfe"):
            with self.assertRaisesRegex(GlowcapError, "trust_pem"):
                relay.connector(relay.RelayConfig("wss://relay.example.test/relay", trust_pem=unreadable))

    def test_connector_dials_with_its_configured_trust(self) -> None:
        import websockets

        dialed: list[tuple[str, ssl.SSLContext | None]] = []

        async def record(url: str, *, max_size: int, open_timeout: None, ssl: ssl.SSLContext | None = None) -> None:
            dialed.append((url, ssl))
            raise ConnectionRefusedError

        pinned = relay.connector(relay.RelayConfig("wss://relay.example.test/relay", trust_pem=TLS_ROOT))
        unpinned = relay.connector("wss://relay.example.test/relay")
        for connector, scheme, roots in (
            (pinned, "wss", 1),
            (pinned, "WSS", 1),
            (pinned, "ws", None),
            (unpinned, "wss", None),
        ):
            with self.subTest(scheme=scheme, roots=roots):
                dialed.clear()
                route = f"{scheme}://relay.example.test/relay"
                locator = relay.keyed.locator(DESIGNATOR, route)
                with mock.patch.object(websockets, "connect", record), self.assertRaises(ConnectionRefusedError):
                    asyncio.run(connector.realize(None, locator, None, None, None))
                ((url, trust),) = dialed
                self.assertEqual(url, f"{route}?rendezvous={DESIGNATOR}")
                self.assertEqual(trust and trust.cert_store_stats()["x509_ca"], roots)

    def test_a_silent_relay_ends_the_dial_at_its_handshake_budget(self) -> None:
        async def dial() -> None:
            held: list[asyncio.StreamWriter] = []
            server = await asyncio.start_server(lambda _reader, writer: held.append(writer), "127.0.0.1", 0)
            port = server.sockets[0].getsockname()[1]
            locator = relay.keyed.locator(DESIGNATOR, f"ws://127.0.0.1:{port}/")
            try:
                await relay.connector("").realize(None, locator, 50, None, None)
            finally:
                server.close()
                for writer in held:
                    writer.close()

        with self.assertRaises(GlowcapError) as refused:
            asyncio.run(asyncio.wait_for(dial(), 5))
        self.assertEqual(refused.exception.code, _constants.ERR_TIMEOUT)

    def test_dial_url_preserves_admitted_query_bytes(self) -> None:
        route = "wss://Relay.Example.test/bridge?second=%2f&first=one"
        self.assertEqual(relay._dial_url(route, DESIGNATOR), f"{route}&rendezvous={DESIGNATOR}")

    def test_route_refuses_a_noncanonical_designator(self) -> None:
        with self.assertRaises(Exception):
            relay._dial_url("wss://relay.example.test/", "AB" * 32)

    def test_a_sealed_name_is_admitted_on_the_sealed_profile_alone(self) -> None:
        route = "wss://relay.example.test/"
        sealed = DESIGNATOR + "cd" * 32
        self.assertEqual(relay.noise.locator(sealed, route).designator, sealed)
        with self.assertRaisesRegex(GlowcapError, "128 lowercase hexadecimal"):
            relay.noise.locator(DESIGNATOR, route)
        with self.assertRaisesRegex(GlowcapError, "64 lowercase hexadecimal"):
            relay.keyed.locator(sealed, route)
        self.assertEqual(relay._dial_url(route, sealed), f"{route}?rendezvous={DESIGNATOR}")

    def test_route_matches_the_binding_neutral_ffi_corpus(self) -> None:
        self.assertEqual(CORPUS["designator"], DESIGNATOR)
        for case in CORPUS["accepted"]:
            route = case["route"]
            separator = "&" if "?" in route else "?"
            self.assertEqual(relay._dial_url(route, DESIGNATOR), f"{route}{separator}rendezvous={DESIGNATOR}")
        for route in CORPUS["rejected"]:
            with self.subTest(route=route), self.assertRaises(Exception):
                relay._dial_url(route, DESIGNATOR)


if __name__ == "__main__":
    unittest.main()
