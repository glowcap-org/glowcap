"""Generic transport composition values.

The binding core knows only these two seams. Transport modules construct
providers for the FFI driver or connectors for an embedder-owned byte
channel. This module never names a concrete transport.
"""

from __future__ import annotations

import asyncio
import inspect
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import TYPE_CHECKING, TypeVar

from ._errors import _retain_cleanup_failure
from ._failure import FailureLayer, _record_runtime_failure

if TYPE_CHECKING:
    from ._host import Host
    from ._locator import Locator
    from ._loop import DriverLoop
    from ._session import Session


_Endpoint = TypeVar("_Endpoint")


async def _open_netlayer(
    name: str, construct: Callable[[], _Endpoint], release: Callable[[_Endpoint], Awaitable[None]]
) -> _Endpoint:
    """A worker cannot abandon an FFI constructor once it has started."""
    opening = asyncio.create_task(asyncio.to_thread(construct))
    cancelled = await _join_owned(opening)
    if cancelled is None:
        return opening.result()

    try:
        endpoint = opening.result()
    except BaseException as error:
        _record_runtime_failure(FailureLayer.TRANSPORT, f"{name}-construction-after-cancel", error)
    else:
        try:
            closing = asyncio.ensure_future(release(endpoint))
            await _join_owned(closing)
            closing.result()
        except BaseException as error:
            _record_runtime_failure(FailureLayer.TRANSPORT, f"{name}-release-after-cancel", error)
    raise cancelled


async def _await_maybe(value):
    if inspect.isawaitable(value):
        return await value
    return value


async def _join_owned(task: asyncio.Future) -> asyncio.CancelledError | None:
    """Delay caller cancellation until the owned operation has finished."""
    cancelled: asyncio.CancelledError | None = None
    while not task.done():
        try:
            # Unlike awaiting the Task, this never propagates observer
            # cancellation into the transport or projects its result early.
            await asyncio.wait((task,))
        except asyncio.CancelledError as error:
            cancelled = cancelled or error
    return cancelled


async def _join_retirement(work: Awaitable[None]) -> None:
    task = asyncio.ensure_future(work)
    cancelled = await _join_owned(task)
    try:
        task.result()
    except BaseException as cleanup:
        if cancelled is None:
            raise
        _retain_cleanup_failure(cancelled, cleanup)
    if cancelled is not None:
        raise cancelled


async def _rollback_failed_transport(primary: BaseException, transport) -> None:
    """Join connector rollback and attach it to the failed establishment.

    The close request and the join each run whatever the other did, so a
    failed close never leaves the transport's release running unjoined."""
    try:
        transport.close()
    except BaseException as cleanup_error:
        _retain_cleanup_failure(primary, cleanup_error)
    try:
        wait_closed = getattr(transport, "wait_closed", None)
        if wait_closed is not None:
            await _join_retirement(_await_maybe(wait_closed()))
    except BaseException as cleanup_error:
        _retain_cleanup_failure(primary, cleanup_error)


def _rollback_failed_provider(primary: BaseException, cleanup: Callable[[], None]) -> None:
    """Retire rejected provider state and attach any cleanup consequence."""
    try:
        cleanup()
    except BaseException as cleanup_error:
        _retain_cleanup_failure(primary, cleanup_error)


@dataclass(frozen=True, slots=True)
class Provider:
    """One explicitly composed FFI provider package.

    ``installer`` owns archive loading, configuration, registration, and
    resident lifetime. The driver registry is the sole transport-symbol
    authority.
    """

    installer: Callable[[DriverLoop], Awaitable[object] | object]

    def __post_init__(self) -> None:
        if not callable(self.installer):
            raise TypeError("provider installer must be callable")

    async def install(self, loop: DriverLoop):
        """Install this configured package exactly once on ``loop``."""
        return await _await_maybe(self.installer(loop))


@dataclass(frozen=True, slots=True)
class Connector:
    """One explicit byte-fed transport realization.

    The callback is transport-owned and receives the shared Host, the complete
    locator, the handshake budget, the introducer, and the pending dial
    as a (ticket, route index) pair or None. It returns an
    established Session. The generic dialer does not inspect or reinterpret
    the locator.

    The introducer is the live Session that supplied the handoff this dial
    redeems, captured before the callback starts, or ``None`` for an
    application dial and for a pending dial whose introducing session has
    closed. The callback borrows it for signaling context and does not own
    its lifetime.

    The channel the callback gives its Session has ``read``, ``write`` and
    ``close``, and may add ``wait_closed`` and ``abort``. ``close`` ends a
    parked ``read``. When the partner misses the close deadline, the Session
    calls ``abort`` and cancels a ``write`` or ``wait_closed`` still waiting. A
    channel that buffers bytes the partner has not read declares ``abort`` to
    drop them, so its connection does not outlive the Session.
    """

    transports: tuple[str, ...]
    realize: Callable[[Host, Locator, int | None, Session | None, tuple[int, int] | None], Awaitable[Session]]

    def __post_init__(self) -> None:
        symbols = tuple(self.transports)
        if not symbols or any(not isinstance(symbol, str) or not symbol for symbol in symbols):
            raise ValueError("connector must advertise at least one transport symbol")
        if len(set(symbols)) != len(symbols):
            raise ValueError("connector transport symbols must be unique")
        object.__setattr__(self, "transports", symbols)
        if not callable(self.realize):
            raise TypeError("connector realizer must be callable")
        try:
            signature = inspect.signature(self.realize)
        except ValueError:
            return  # a callable with no inspectable signature is checked at its first dial
        try:
            signature.bind(*(None,) * 5)
        except TypeError:
            raise TypeError(
                "connector realizer must accept five positional arguments: "
                "host, locator, handshake_timeout_ms, introducer, pending_dial"
            ) from None

    def handles(self, transport: str) -> bool:
        return transport in self.transports

    async def connect(
        self,
        host: Host,
        locator: Locator,
        handshake_timeout_ms: int | None,
        introducer: Session | None,
        pending_dial: tuple[int, int] | None = None,
    ) -> Session:
        if not self.handles(locator.transport):
            raise ValueError(f"connector does not advertise locator transport {locator.transport!r}")
        return await self.realize(host, locator, handshake_timeout_ms, introducer, pending_dial)
