"""A driver loop that never goes idle still returns to asyncio."""

import asyncio
import time

from glowcap import Host, tcp


async def _a_loop_that_never_goes_idle_lets_a_timer_fire() -> None:
    # The actor tells itself until the deadline, so every driver step finds
    # work. A timer on the same thread must fire long before the storm ends.
    # A listener puts the Host on the driver loop.
    host = Host()
    _listener = await tcp.listen("127.0.0.1", 0, host=host)
    try:
        storm_ends = time.monotonic() + 2.0
        own = []

        def again(_verb, _args):
            if time.monotonic() < storm_ends:
                host.tell(own[0], "again")

        own.append(host.spawn(again))
        host.tell(own[0], "again")
        await asyncio.sleep(0.05)
        fired = time.monotonic()
        assert fired < storm_ends - 1.0, "the timer waited for the driver loop to go idle"
    finally:
        await host.close()


def run() -> None:
    asyncio.run(_a_loop_that_never_goes_idle_lets_a_timer_fire())


if __name__ == "__main__":
    run()
