"""Hermetic proof that a recipient's **configured redeem posture** governs how a
*hint-less* iroh handoff give is dialed (ADR-0039), all in the Python binding,
the sibling of the Rust/Racket ``iroh_redeem_posture`` clients.

A give whose exporter location names the exporter by **node id alone** (no
``direct-addresses``) cannot be dialed ``DIRECT``: the recipient must resolve the
id. Which discovery posture it resolves under is the recipient node's
``redeem_reachability`` knob: ``DISCOVERY`` (n0 relays + DNS/pkarr) by default,
lowerable for a deployment policy. This gate sets that knob to ``LOCAL_DISCOVERY``,
an in-process address book, no network, and proves the hint-less redeem dials
by id through it and withdraws the gift.

It is a *discriminating* proof: with the default ``DISCOVERY``, the hint-less
redeem would reach for n0's public relays + DNS and fail with no internet. The
redeem succeeds here only because ``_dial_exporter`` honors the configured
posture. Deterministic and flake-free, three ``LOCAL_DISCOVERY`` endpoints in one
process sharing one address book.

Topology:
  Exporter  binds a ``LOCAL_DISCOVERY`` endpoint, publishes a Host-published
            ``greeter``.
  Gifter    binds its own endpoint, dials the exporter by id (one node identity),
            fetches the greeter, and records the exporter's **id-only** location as
            the give's exporter location, a hint-less give.
  Recipient binds its own endpoint, sets its redeem posture to ``LOCAL_DISCOVERY``,
            dials the gifter, asks for the greeter, redeems the hint-less give by
            resolving the exporter's id through the book, and calls it.

Needs ``python3`` plus the iroh ABI companion library (``zig build iroh-abi``).
Run via ``zig build python-iroh-redeem-posture``.
"""

from __future__ import annotations

import asyncio
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test" / "support" / "transport" / "python"))
from client_gate import fail, ignore_port_args, insert_bindings_path

insert_bindings_path()

from glowcap import Argument, Locator, Ref, Runtime  # noqa: E402
from glowcap.iroh import IrohConfig, Reachability, listen, locator, provider  # noqa: E402

NAME = "python-redeem-posture-carol"

ignore_port_args("python-iroh-redeem-posture")


def greeter(verb: str | None, args: list[Argument]):
    """The published actor: answer ``greet`` by echoing the caller's name."""
    if verb == "greet":
        name = args[0] if args else ""
        if not isinstance(name, str):
            raise ValueError("greet expects a text name")
        return f"hello {name} over a configured-posture redeem"
    return None


async def accept_loop(server, served: list) -> None:
    """Serve every session the server accepts for the life of the run."""
    async for session in server:
        session.serve()
        served.append(session)


async def run() -> None:
    config = IrohConfig(Reachability.LOCAL_DISCOVERY)

    # ── Exporter: a Host-published greeter on its own local-discovery endpoint ─────
    exporter_runtime = await Runtime.open(providers=[provider(config)])
    exporter = await listen(config, host=exporter_runtime.host)
    exporter.host.publish("greeter", greeter)
    exporter_id = exporter.node_id
    exporter_served: list = []
    exporter_task = asyncio.create_task(accept_loop(exporter, exporter_served))
    print(f"python-iroh-redeem-posture: exporter published greeter on {exporter_id}")

    # ── Gifter: dials the exporter by id, re-gifts the greeter under a hint-less give
    gifter_runtime = await Runtime.open(providers=[provider(config)])
    gifter = await listen(config, host=gifter_runtime.host)
    gifter_id = gifter.node_id
    to_exporter = await gifter_runtime.connect(locator(exporter_id))
    greeter_ref = await to_exporter.fetch("greeter")
    # Record the exporter's location by **node id alone**: no direct-addresses.
    # This is what forces the recipient down the configured-posture redeem path
    # instead of a Direct dial.
    to_exporter.set_exporter_locator(Locator("iroh", exporter_id, {}))

    def introducer(verb: str | None, args: list[Argument]):
        if verb == "get-greeter":
            return greeter_ref
        return None

    gifter.host.publish("introducer", introducer)
    gifter_served: list = []
    gifter_task = asyncio.create_task(accept_loop(gifter, gifter_served))
    print(f"python-iroh-redeem-posture: gifter published introducer on {gifter_id}")

    # ── Recipient: configures its redeem posture, then redeems the hint-less give ─
    recipient_runtime = await Runtime.open(providers=[provider(config)])
    recipient = await recipient_runtime.connect(locator(gifter_id))
    # The provider posture under test also governs the runtime's internal handoff
    # dial. Discovery would reach for n0 relays and DNS; LocalDiscovery resolves
    # the hint-less exporter id through the in-process address book.
    introducer_ref = await recipient.fetch("introducer")
    granted = await recipient.send(introducer_ref, "get-greeter", [])
    if not isinstance(granted, Ref):
        fail("python-iroh-redeem-posture", f"introduction did not redeem to a capability: {granted!r}")
    print(
        "python-iroh-redeem-posture: recipient redeemed the hint-less give under its "
        "configured LocalDiscovery posture, got the greeter as an ordinary ref"
    )

    reply = await recipient.send(granted, "greet", [NAME])
    if not isinstance(reply, str) or NAME not in reply:
        fail("python-iroh-redeem-posture", f"greeter reply did not carry the name back: {reply!r}")
    print(f"python-iroh-redeem-posture: greeter replied: {reply}")

    print(
        "python-iroh-redeem-posture OK: a hint-less iroh give was redeemed by id through "
        "the recipient's configured LocalDiscovery posture (default Discovery would need the network)"
    )

    # Teardown. The Deno and Racket siblings close their dialing connections,
    # then their runtimes, then their servers, and let each accepted session end
    # on the resulting EOF. This leg closes those accepted sessions
    # by hand as well, the way an application that owns them may. Their
    # peers are already gone by then, so each close writes a farewell nobody can
    # read: that is the one thing this leg proves beyond the redeem itself, that
    # an unread farewell does not fail the endpoint's teardown when the runtime
    # closes.
    await recipient.close()
    await to_exporter.close()
    for session in (*exporter_served, *gifter_served):
        await session.close()
    await recipient_runtime.close()
    await gifter_runtime.close()
    await exporter_runtime.close()
    await exporter.close()
    await gifter.close()
    await exporter_task
    await gifter_task


if __name__ == "__main__":
    asyncio.run(asyncio.wait_for(run(), timeout=90.0))
