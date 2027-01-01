"""Per-binding clear-keyed-tcp restart proof: happy path, key-squatter
refusal, and same-seed-fresh-port restart: the Python sibling of
``test/driver/clear_keyed_tcp_restart_test.zig``.

Needs ``python3`` and the installed glowcap archives. Run via
``zig build python-clear-keyed-tcp-restart``.
"""

from __future__ import annotations

import asyncio
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test" / "support" / "transport" / "python"))
from client_gate import fail, ignore_port_args, insert_bindings_path

insert_bindings_path()

from glowcap import Argument, DurableProvenance, GlowcapError, Locator, Runtime, tcp  # noqa: E402

ignore_port_args("python-clear-keyed-tcp-restart")

GREETING = "hello from the keyed listener"
SEED_HAPPY = bytes([0x71]) * 32
SEED_HONEST = bytes([0x72]) * 32
SEED_SQUATTER = bytes([0x73]) * 32
SEED_RESTART = bytes([0x74]) * 32


def greeter(verb: str | None, args: list[Argument]):
    if verb == "greet":
        return GREETING
    return None


async def serve_once(server) -> None:
    async for session in server:
        session.serve()
        return


async def call_greeter(partner: Locator, expected: str) -> None:
    async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.clear_keyed,)))]) as runtime:
        session = await runtime.connect(partner)
        try:
            # Keyed TCP carries a key-shaped designator. The verified session hello
            # must claim the dial target, but the cleartext channel does not prove
            # control of that durable key.
            proved = session.partner_identity()
            if proved.designator != expected:
                fail("clear-keyed-tcp-restart", f"partner claimed {proved.designator}, not the dialed {expected}")
            # Every session signs with a fresh key (ADR-0028), distinct
            # from the claimed durable designator.
            if proved.session_key.hex() == expected:
                fail(
                    "clear-keyed-tcp-restart",
                    "session key still equals the durable designator; sessions are not independently keyed",
                )
            # Raw keyed TCP carries the stable key-shaped locator but does not prove
            # that whoever answered controls it.
            if proved.provenance is not DurableProvenance.UNAUTHENTICATED:
                fail(
                    "clear-keyed-tcp-restart",
                    f"clear-keyed-tcp durable provenance is {proved.provenance}, not unauthenticated",
                )
            if proved.durable_identity_authenticated():
                fail("clear-keyed-tcp-restart", "raw clear-keyed-tcp authenticated an unproved locator claim")
            greeter_ref = await session.fetch("greeter")
            reply = await session.send(greeter_ref, "greet", [])
            if reply != GREETING:
                fail("clear-keyed-tcp-restart", f"unexpected greeting: {reply!r}")
        finally:
            await session.close()


async def scene_happy() -> None:
    server = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=SEED_HAPPY)
    server.host.publish("greeter", greeter)
    task = asyncio.create_task(serve_once(server))
    await call_greeter(server.locator, server.designator)
    await task
    await server.close()
    print("python-clear-keyed-tcp-restart: happy path ok")


async def scene_squatter() -> None:
    # Listener holds a different key than the dialed designator.
    honest = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=SEED_HONEST)
    designator = honest.designator
    await honest.close()
    squatter = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=SEED_SQUATTER)
    squatter.host.publish("greeter", greeter)
    task = asyncio.create_task(serve_once(squatter))
    partner = tcp.clear_keyed.locator(designator, "127.0.0.1", squatter.port)
    try:
        await call_greeter(partner, designator)
        fail("clear-keyed-tcp-restart", "squatter dial should have been refused")
    except GlowcapError as e:
        print(f"python-clear-keyed-tcp-restart: squatter refused ({e})")
    await asyncio.wait([task], timeout=2)
    await squatter.close()
    print("python-clear-keyed-tcp-restart: squatter refusal ok")


async def scene_restart() -> None:
    first = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=SEED_RESTART)
    first.host.publish("greeter", greeter)
    designator = first.designator
    task = asyncio.create_task(serve_once(first))
    await call_greeter(first.locator, designator)
    await task
    await first.close()

    second = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=SEED_RESTART)
    second.host.publish("greeter", greeter)
    if second.designator != designator:
        fail("clear-keyed-tcp-restart", f"restart designator drifted: {designator} vs {second.designator}")
    task = asyncio.create_task(serve_once(second))
    # Same designator, only the hint (port) updated.
    await call_greeter(tcp.clear_keyed.locator(designator, "127.0.0.1", second.port), designator)
    await task
    await second.close()
    print("python-clear-keyed-tcp-restart: restart ok")


async def main() -> None:
    await scene_happy()
    await scene_squatter()
    await scene_restart()
    print("python-clear-keyed-tcp-restart: all scenes ok")


if __name__ == "__main__":
    asyncio.run(main())
