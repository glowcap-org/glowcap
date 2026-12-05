"""Connector scenarios: a realizer's arity is checked when the Connector is
built, and a Host closing over a cancelled dial finishes by itself."""

from __future__ import annotations

import asyncio

from glowcap import Host, Locator, PendingWork
from glowcap._constants import TRANSPORT_TCP
from glowcap._transport import Connector


async def _closing_host_finishes_after_its_dial_is_cancelled() -> None:
    """Host close cancels the one pending dial. The cancel acknowledgement is
    the last close-relevant event, so the close completes with no verb after it."""
    host = Host()
    locator = Locator(TRANSPORT_TCP, "127.0.0.1:9012", {})
    started = asyncio.Event()

    async def connect(_host, _locator, _budget, _introducer, _attempt):
        started.set()
        await asyncio.Event().wait()

    host.install_connectors((Connector((TRANSPORT_TCP,), connect),))
    fetch = asyncio.create_task(host.fetch_at(locator, "svc"))
    await started.wait()
    async with asyncio.timeout(4):
        await host.close(pending=PendingWork.CANCEL)
    assert host.released
    assert isinstance(next(iter(await asyncio.gather(fetch, return_exceptions=True))), BaseException)


def _connector_realizer_arity_is_checked_at_construction() -> None:
    """A realizer that cannot take the five dial arguments is refused when the
    Connector is built, not at its first dial."""

    async def four(_host, _locator, _timeout, _introducer):
        raise AssertionError("never dialed")

    async def six(_host, _locator, _timeout, _introducer, _pending_dial, _extra):
        raise AssertionError("never dialed")

    async def variadic(*_args):
        raise AssertionError("never dialed")

    async def defaulted(_host, _locator, _timeout, _introducer, _pending_dial=None):
        raise AssertionError("never dialed")

    for refused in (four, six):
        try:
            Connector((TRANSPORT_TCP,), refused)
        except TypeError as error:
            assert "five positional arguments" in str(error), error
        else:
            raise AssertionError(f"{refused.__name__} must be refused at construction")
    for accepted in (variadic, defaulted):
        Connector((TRANSPORT_TCP,), accepted)
