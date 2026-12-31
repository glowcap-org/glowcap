"""How memory waits end on a writer wake, admission or a deadline."""

from __future__ import annotations

import asyncio
from unittest.mock import patch

from glowcap import GlowcapError, Host, _pump, machine_memory_share
from glowcap import _constants as _abi
from held_channel import accept, dial, held_pair, retire, turns

from .transport_ends import raised, with_pair


def _least_limit(server: Host) -> int:
    """Give the server the least memory limit it accepts, and return it."""
    low = server.memory_allocated()
    high = low + (1 << 30)
    while low < high:
        middle = (low + high) // 2
        try:
            server.set_memory_limit(middle)
            high = middle
        except GlowcapError:
            low = middle + 1
    server.set_memory_limit(low)
    return low


async def run_floor() -> None:
    """A floor set while a call waits lets the Host read that call, with the
    limit still refusing new work."""
    server, client = Host(), Host()
    server.publish("echo", lambda _verb, args: args[0])
    ends = held_pair()
    accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
    pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
    try:
        await turns()
        # The least limit is all room for work that frees memory. A limit
        # larger by what the server holds refuses new work from exactly that
        # much, and has room under it for one call.
        held = server.memory_allocated()
        server.set_memory_limit(_least_limit(server) + held - 1)
        with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5):
            asking = asyncio.ensure_future(dialed.fetch("echo"))
            done, _ = await asyncio.wait({asking}, timeout=0.1)
            assert not done, "a Host that refuses new work served a call"
            server.set_memory_session_floor(0xFFFF_FFFF)
            await asyncio.wait_for(asking, 2)
    finally:
        await retire((server, client), ends, pending)
    print("python test OK: a floor set while a call waits lets the Host read it")


async def _a_flush_can_arrive_while_measuring_a_refused_take() -> None:
    async def body(session, _dialed, _end) -> None:
        # An eager task factory can run the clock's drain before the
        # measurement returns. Only that FLUSH can wake the refused pass.
        def measure() -> None:
            session.request_flush()

        with (
            patch.object(session.host, "_measure_memory_wait", measure),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000),
        ):
            async with asyncio.timeout(1):
                refusal = await _pump._refused(session, _abi.ERR_INTERNAL, take=True)
            assert refusal is None
            assert not session.host._waiting_writers

    await with_pair(body)


async def run() -> None:
    """Under a limit with no room left a call is held, and the Host ends its
    session when the wait it was given runs out."""
    await _a_flush_can_arrive_while_measuring_a_refused_take()
    server, client = Host(), Host()
    server.publish("echo", lambda _verb, args: args[0])
    ends = held_pair()
    accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
    pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
    try:
        await turns()
        _least_limit(server)
        server.set_memory_patience(60_000)
        began = asyncio.get_running_loop().time()
        # Neither the initial patience nor the I/O retry can satisfy
        # the three-second bound. Only a rearmed deadline can.
        with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000):
            asking = asyncio.ensure_future(dialed.fetch("echo"))
            pending.append(asking)
            async with asyncio.timeout(2):
                while not server.memory_standing().sessions_held:
                    await turns()
            server.set_memory_patience(20)
            ended = await raised(accepted.serve())
        waited = asyncio.get_running_loop().time() - began
        # The core sees the monotonic clock rounded down to milliseconds.
        assert waited >= 0.019, f"the session ended {waited:.3f}s into a 20 ms wait"
        assert isinstance(ended, GlowcapError) and ended.abort is not None, repr(ended)
        assert "OutOfMemory" in ended.abort.error_name, ended.abort
        standing = server.memory_standing()
        whole, half = machine_memory_share(100), machine_memory_share(50)
        assert whole > 0 and whole - half * 2 <= 1, (whole, half)
        assert standing.refusing and standing.sessions_ended == 1, standing
        await asyncio.gather(asking, return_exceptions=True)
    finally:
        await retire((server, client), ends, pending)
    print("python test OK: a session whose input stays held for memory is ended")
