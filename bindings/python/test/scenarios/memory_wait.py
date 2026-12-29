"""A session the Host ends because input stayed held for memory."""

from __future__ import annotations

import asyncio
from unittest.mock import patch

from glowcap import GlowcapError, Host
from glowcap import _constants as _abi
from held_channel import accept, dial, held_pair, retire, turns

from .transport_ends import raised


async def run() -> None:
    """Under a limit with no room left a call is held, and the Host ends its
    session when the wait it was given runs out."""
    server, client = Host(), Host()
    server.publish("echo", lambda _verb, args: args[0])
    ends = held_pair()
    accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
    pending: list[asyncio.Future] = [accepted.serve(), dialed.serve()]
    try:
        await turns()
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
        server.set_memory_patience(20)
        began = asyncio.get_running_loop().time()
        with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 5):
            asking = asyncio.ensure_future(dialed.fetch("echo"))
            ended = await raised(accepted.serve())
        waited = asyncio.get_running_loop().time() - began
        assert waited >= 0.020, f"the session ended {waited:.3f}s into a 20 ms wait"
        assert isinstance(ended, GlowcapError) and ended.abort is not None, repr(ended)
        assert "OutOfMemory" in ended.abort.error_name, ended.abort
        await asyncio.gather(asking, return_exceptions=True)
    finally:
        await retire((server, client), ends, pending)
    print("python test OK: a session whose input stays held for memory is ended")
