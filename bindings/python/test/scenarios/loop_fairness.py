"""A driver loop that never goes idle still returns to asyncio."""

import asyncio

from glowcap import Host, tcp

# Far more deliveries than one pass of the loop runs, so a timer that fires
# before the last one interrupted the storm.
_STORM_DELIVERIES = 100_000


async def _a_loop_that_never_goes_idle_lets_a_timer_fire() -> None:
    # The actor tells itself on every delivery, so every driver step finds
    # work. A listener puts the Host on the driver loop.
    host = Host()
    _listener = await tcp.listen("127.0.0.1", 0, host=host)
    try:
        delivered = 0
        fired: asyncio.Future[int] = asyncio.get_running_loop().create_future()
        own = []

        def again(_verb, _args):
            nonlocal delivered
            delivered += 1
            if not fired.done() and delivered < _STORM_DELIVERIES:
                host.tell(own[0], "again")

        own.append(host.spawn(again))
        host.tell(own[0], "again")
        asyncio.get_running_loop().call_later(0.001, lambda: fired.set_result(delivered))
        assert 0 < await fired < _STORM_DELIVERIES, "the timer waited for the driver loop to go idle"
    finally:
        await host.close()


def run() -> None:
    asyncio.run(_a_loop_that_never_goes_idle_lets_a_timer_fire())


if __name__ == "__main__":
    run()
