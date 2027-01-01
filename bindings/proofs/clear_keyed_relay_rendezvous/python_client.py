"""Per-binding clear-keyed-relay rendezvous proof: the Python binding cold-dials a
non-listening peer by its key designator through the reference relay's
rendezvous bridge (ADR-0034). The core classifies the locator as the
``rendezvous`` dial shape. The relay provider opens the WebSocket leg the
locator's ``rendezvous-relay`` hint names.

Run via ``zig build python-clear-keyed-relay-rendezvous`` (the harness passes
``<locator>``).
"""

from __future__ import annotations

import asyncio
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test" / "support" / "transport" / "python"))
from client_gate import fail, insert_bindings_path

insert_bindings_path()

from glowcap import CarrierPhase, GlowcapError, Host, Runtime, parse_locator  # noqa: E402
from glowcap.relay import RelayConfig, clear_keyed, provider  # noqa: E402


async def expect_wss_refusal(partner, route: str, trust_pem: bytes | None, cause: str) -> None:
    async with Runtime.open(providers=[provider(RelayConfig(route, trust_pem=trust_pem))]) as runtime:
        refused: GlowcapError | None = None
        session = None
        try:
            session = await runtime.connect(clear_keyed.locator(partner.designator, route))
        except GlowcapError as error:
            refused = error
        if session is not None:
            await session.close()
            fail("clear-keyed-relay-rendezvous", f"WSS unexpectedly accepted {cause}")
        if refused is None:
            fail("clear-keyed-relay-rendezvous", f"WSS did not return {cause}")
        carrier = refused.carrier_failure
        if carrier is None or carrier.phase is not CarrierPhase.SECURE_HANDSHAKE or carrier.verification_flags == 0:
            fail("clear-keyed-relay-rendezvous", f"WSS omitted secure-handshake verification detail: {refused}")
        if cause not in str(refused):
            fail("clear-keyed-relay-rendezvous", f"WSS reported {refused!s}, expected {cause}")


async def main() -> None:
    if len(sys.argv) < 2:
        fail("clear-keyed-relay-rendezvous", "usage: python_client.py <locator>")
    locator = sys.argv[-1]
    partner = parse_locator(locator)
    wss_relay_url = os.environ.get("GLOWCAP_PROOF_WSS_RELAY_URL")
    wss_ca_file = os.environ.get("GLOWCAP_PROOF_WSS_RELAY_CA_FILE")

    host = Host()
    if wss_relay_url is None:
        # Nothing answers at the configured route, so only the locator's own
        # rendezvous-relay hint can carry the dial.
        relay = provider("ws://127.0.0.1:1/relay")
    else:
        if wss_ca_file is None:
            fail("clear-keyed-relay-rendezvous", "WSS proof needs GLOWCAP_PROOF_WSS_RELAY_CA_FILE")
        pem = Path(wss_ca_file).read_bytes()
        wrong_host = wss_relay_url.replace("//localhost:", "//127.0.0.1:", 1)
        await expect_wss_refusal(partner, wrong_host, pem, "CertificateNameMismatch")
        await expect_wss_refusal(partner, wss_relay_url, None, "CertificateUntrusted")
        relay = provider(RelayConfig(wss_relay_url, trust_pem=pem))
    async with Runtime.open(providers=[relay], adopt_host=host) as runtime:
        session = await runtime.connect(partner)
        try:
            greeter = await session.fetch("greeter")
            reply = await session.send(greeter, "greet", ["python"])
            expected = "hello python, cold-dialed by rendezvous"
            if reply != expected:
                fail("clear-keyed-relay-rendezvous", f"unexpected greeting: {reply!r}")
        finally:
            await session.close()
    print(
        "PASS: the Python binding cold-dialed a registered peer by rendezvous — "
        "the locator's rendezvous-relay route carried the dial "
        "and the keyed session answered"
    )


asyncio.run(main())
