"""An in-memory byte stream whose end, pauses, and failures a test decides."""

from __future__ import annotations

import asyncio

from glowcap import Host, Locator, tcp
from glowcap import _constants as _abi
from glowcap._session import Session


class HeldChannel:
    """One end of an in-memory stream. Once ``held`` is set, its writes collect
    there. While ``unread`` is set, a write waits for the partner to read. Once
    ``stuck`` is set, a write waits for the channel to close. Once ``broken`` is
    set, a write raises it. A read raises an ``OSError`` queued as its input,
    and ``close`` ends both reads."""

    designator_scheme = _abi.DESIGNATOR_SCHEME_ADDRESS

    def __init__(self) -> None:
        self.inbound: asyncio.Queue[bytes | OSError | None] = asyncio.Queue()
        self.partner: HeldChannel | None = None
        self.held: bytearray | None = None
        self.unread: asyncio.Event | None = None
        self.stuck = False
        self.broken: OSError | None = None
        self.closed = asyncio.Event()

    async def read(self):
        chunk = await self.inbound.get()
        if isinstance(chunk, OSError):
            raise chunk
        return chunk

    def deliver_and_end(self) -> None:
        """Hand the partner every held byte and the end of this stream at once."""
        assert self.held is not None and self.partner is not None
        self.partner.inbound.put_nowait(bytes(self.held))
        self.partner.inbound.put_nowait(None)
        self.held.clear()

    async def write(self, data):
        if self.broken is not None:
            raise self.broken
        if self.stuck:
            await self.closed.wait()
            raise OSError("channel closed")
        if self.unread is not None:
            await self.unread.wait()
            if self.broken is not None:
                raise self.broken
        if self.held is not None:
            self.held += data
        else:
            self.partner.inbound.put_nowait(bytes(data))

    def close(self):
        self.closed.set()
        if self.unread is not None:
            self.unread.set()
        self.inbound.put_nowait(None)
        if self.partner is not None:
            self.partner.inbound.put_nowait(None)


def held_pair() -> tuple[HeldChannel, HeldChannel]:
    server_end, client_end = HeldChannel(), HeldChannel()
    server_end.partner, client_end.partner = client_end, server_end
    return server_end, client_end


_ADDRESS = tcp.address_designator("127.0.0.1", 9015)


def accept(host: Host, channel: HeldChannel):
    return Session.establish_accepted(host, "tcp", _ADDRESS, channel, verified_channel_key=None)


def dial(host: Host, channel: HeldChannel):
    locator = Locator(_abi.TRANSPORT_TCP, _ADDRESS, {}, "boolean-false")
    return Session.establish_dialed_locator(host, locator, channel, verified_channel_key=None)


async def turns() -> None:
    """Run what is ready until every task here has parked."""
    for _ in range(50):
        await asyncio.sleep(0)


async def retire(hosts: tuple[Host, ...], ends: tuple[HeldChannel, ...], pending: list[asyncio.Future]) -> None:
    """End a pair whatever its test left behind. A failure under test reaches
    these joins too, and it must not replace the assertion that found it. A
    session that never settles ends with its event loop."""
    for end in ends:
        end.close()
    joins = asyncio.gather(*(host.close() for host in hosts), *pending, return_exceptions=True)
    await asyncio.wait((joins,), timeout=3)
