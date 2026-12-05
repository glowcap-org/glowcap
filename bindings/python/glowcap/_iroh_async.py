"""Asyncio readiness, byte-channel, and Session projection for iroh."""

from __future__ import annotations

import asyncio
import ctypes
from collections.abc import Callable
from functools import partial

from ._abi_value import _DEFAULT_CODEC
from ._constants import ERR_CLOSED as _ERR_CLOSED
from ._constants import ERR_INVALID_ARGUMENT as _ERR_INVALID_ARGUMENT
from ._constants import HINT_DIRECT_ADDRESSES, TRANSPORT_IROH
from ._constants import WOULD_BLOCK as _WOULD_BLOCK
from ._constants_gen import BINDING_IROH_READ_CHUNK_BYTES, BINDING_READINESS_DRAIN_CAP
from ._constants_gen import IROH_EV_ACCEPT as _IROH_EV_ACCEPT
from ._constants_gen import IROH_EV_CLOSED as _IROH_EV_CLOSED
from ._constants_gen import IROH_EV_CONNECT as _IROH_EV_CONNECT
from ._constants_gen import IROH_EV_READABLE as _IROH_EV_READABLE
from ._constants_gen import IROH_EV_WRITABLE as _IROH_EV_WRITABLE
from ._errors import GlowcapError, _retain_cleanup_failure, _run_every_step
from ._ffi_iroh import _IrohReadyEvent
from ._host import Host
from ._iroh_endpoint import IrohConfig, IrohConnection, IrohNetlayer, Reachability, adopt_loop_provider
from ._server import DriverServer, _rollback_listener_construction, listener_seed, prepare_driver_loop
from ._transport import Connector


def connector(config: IrohConfig) -> Connector:
    """Build the explicit byte connector for iroh."""

    async def realize(host, locator, handshake_timeout_ms, _introducer, pending_dial):
        direct = locator.hints.get(HINT_DIRECT_ADDRESSES, "")
        if not isinstance(direct, str):
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "iroh direct-addresses hint must be text")
        channel, proof = await _open_byte_channel(locator.designator, direct, config.reachability)
        from ._session import Session

        return await Session.establish_dialed_locator(
            host, locator, channel, handshake_timeout_ms, verified_channel_key=proof, pending_dial=pending_dial
        )

    return Connector((TRANSPORT_IROH,), realize)


# ── The iroh readiness dispatcher (ADR-0019) ────────────────────────────────

_DRAIN_READY_CAP = BINDING_READINESS_DRAIN_CAP
_READ_CHUNK_BYTES = BINDING_IROH_READ_CHUNK_BYTES


class _ConnWaiters:
    """Per-connection readiness state. A loop connection is single-owner (one task
    drives it), so at most one task waits for readable and one for writable. A
    ``*_pending`` flag holds an edge that arrived before its waiter so no wakeup
    is lost."""

    __slots__ = ("conn", "readable", "writable", "readable_pending", "writable_pending", "closed")

    def __init__(self, conn: IrohConnection) -> None:
        self.conn = conn
        self.readable: asyncio.Future | None = None
        self.writable: asyncio.Future | None = None
        self.readable_pending = False
        self.writable_pending = False
        self.closed = False


class _IrohLoop:
    """The per-netlayer readiness dispatcher for the iroh loop surface (ADR-0019).

    It registers the netlayer's single readiness fd with the asyncio event loop
    (:meth:`asyncio.loop.add_reader`) and, when the fd signals, drains the pending
    readiness records and fans each out to the connection waiting on
    it. Everything runs on the one event-loop thread, no dedicated thread, no
    cross-thread posting, and because the drain touches only the endpoint, never
    a per-connection buffer, a connection can be released at any time without
    racing a read. ``close`` removes the fd reader and wakes every waiter, so the
    caller can then free the netlayer with no callback still touching it.

    This is the Python sibling of the Deno binding's ``IrohLoop`` and Zig's
    ``driver.HostRuntime`` over ``iroh.MultiplexedAdapter``: one reactor
    multiplexes many connections."""

    def __init__(self, netlayer: IrohNetlayer):
        self._netlayer = netlayer
        self._conns: dict[int, _ConnWaiters] = {}
        self._dials: dict[int, asyncio.Future] = {}
        self._next_request = 1
        self._closed = False
        self._failure: BaseException | None = None
        self._fd = -1
        self._aio_loop: asyncio.AbstractEventLoop | None = None
        # Reused across `drain_ready` calls; owned by the event-loop thread.
        self._buf = (_IrohReadyEvent * _DRAIN_READY_CAP)()

    def start(self) -> None:
        """Register the readiness fd with the running event loop (idempotent)."""
        if self._aio_loop is None:
            self._aio_loop = asyncio.get_running_loop()
            self._fd = self._netlayer.readiness_fd()
            self._aio_loop.add_reader(self._fd, self._on_ready)

    def register(self, conn: IrohConnection) -> None:
        self._conns[conn.key()] = _ConnWaiters(conn)

    async def dial(self, node_id: str, addr_hints: str) -> IrohConnection:
        request_id = self._next_request
        self._next_request += 1
        fut = asyncio.get_running_loop().create_future()
        self._dials[request_id] = fut
        try:
            self._netlayer.start_connect(request_id, node_id, addr_hints)
        except BaseException:
            self._dials.pop(request_id, None)
            raise
        try:
            return await fut
        except asyncio.CancelledError:
            # A failed cancel replaces the cancellation: it is the caller's only way to see it.
            self._netlayer.cancel_connect(request_id)
            raise

    def unregister(self, conn: IrohConnection) -> None:
        w = self._conns.pop(conn.key(), None)
        if w is not None:
            self._wake_closed(w)

    def wait_readable(self, conn: IrohConnection) -> asyncio.Future:
        """A future resolving ``True`` when this connection is readable, ``False``
        if it closed."""
        fut = asyncio.get_running_loop().create_future()
        w = self._conns.get(conn.key())
        if self._failure is not None:
            fut.set_exception(self._failure)
        elif w is None or w.closed:
            fut.set_result(False)
        elif w.readable_pending:
            w.readable_pending = False
            fut.set_result(True)
        else:
            w.readable = fut
        return fut

    def wait_writable(self, conn: IrohConnection) -> asyncio.Future:
        """A future resolving ``True`` when this connection is writable, ``False``
        if it closed."""
        fut = asyncio.get_running_loop().create_future()
        w = self._conns.get(conn.key())
        if self._failure is not None:
            fut.set_exception(self._failure)
        elif w is None or w.closed:
            fut.set_result(False)
        elif w.writable_pending:
            w.writable_pending = False
            fut.set_result(True)
        else:
            w.writable = fut
        return fut

    @property
    def failure(self) -> BaseException | None:
        """The exact readiness-dispatch failure, if the endpoint faulted."""
        return self._failure

    def close(self, failure: BaseException | None = None) -> None:
        """Remove the fd reader, wake every waiter, and release every connection
        still registered here (TS ``IrohLoop.close`` parity). The caller releases
        the netlayer after this. Each conn's own ``release`` is idempotent."""
        if self._closed:
            return
        self._failure = failure
        self._closed = True
        cancel_failure: BaseException | None = None
        raised: Exception | None = None

        def cancel(request_id: int) -> None:
            nonlocal cancel_failure
            try:
                self._netlayer.cancel_connect(request_id)
            except Exception as error:
                # Every dial is still settled and the rest of the close still
                # runs; the first failed cancel is the loop's failure.
                if cancel_failure is None:
                    cancel_failure = error

        steps: list[Callable[[], object]] = []
        if self._aio_loop is not None and self._fd >= 0:
            steps.append(self._remove_reader)
        for w in list(self._conns.values()):
            steps.append(partial(self._wake_closed, w, failure))
            steps.append(w.conn.close)
        steps.append(self._conns.clear)
        steps.extend(partial(cancel, request_id) for request_id in list(self._dials))
        try:
            _run_every_step(steps)
        except Exception as error:
            raised = error
            raise
        finally:
            # An interrupt anywhere above still propagates, after every step ran,
            # every dial is settled and none stays registered.
            for fut in self._dials.values():
                if not fut.done():
                    fut.set_exception(failure or GlowcapError(_ERR_CLOSED, "iroh loop closed"))
            self._dials.clear()
            # A failure passed to close() wins; else the first one the close met.
            if self._failure is None:
                self._failure = raised or cancel_failure

    def _remove_reader(self) -> None:
        fd, self._fd = self._fd, -1
        assert self._aio_loop is not None
        self._aio_loop.remove_reader(fd)

    def _wake_closed(self, w: _ConnWaiters, failure: BaseException | None = None) -> None:
        w.closed = True
        for attr in ("readable", "writable"):
            fut = getattr(w, attr)
            if fut is not None:
                setattr(w, attr, None)
                if not fut.done():
                    if failure is not None:
                        fut.set_exception(failure)
                    else:
                        fut.set_result(False)

    def _on_ready(self) -> None:
        # The event loop calls this on the loop thread whenever the readiness fd
        # signals. Drain the queue in batches until a short count (a deeper queue
        # than one drain holds is never stranded), dispatching each record. A
        # fault means the endpoint was closed under us, stop watching the fd.
        if self._closed:
            return
        while True:
            try:
                n = self._netlayer.drain_ready(self._buf, _DRAIN_READY_CAP)
            except BaseException as error:
                self.close(error)
                return
            for i in range(n):
                self._dispatch(self._buf[i].subject, self._buf[i].events)
            if n < _DRAIN_READY_CAP:
                return

    def _dispatch(self, subject: int, events: int) -> None:
        if events & _IROH_EV_ACCEPT:
            # An accept record carries no connection for this loop to route.
            return
        if events & _IROH_EV_CONNECT:
            fut = self._dials.pop(subject, None)
            try:
                conn = self._netlayer.finish_connect(subject)
            except BaseException as exc:
                if fut is not None and not fut.done():
                    fut.set_exception(exc)
                return
            if fut is None or fut.done():
                conn.close()
            else:
                fut.set_result(conn)
            return
        w = self._conns.get(subject)
        if w is None:
            return  # a record for an already-released connection
        if events & _IROH_EV_CLOSED:
            w.closed = True
        if events & (_IROH_EV_READABLE | _IROH_EV_CLOSED):
            if w.readable is not None:
                fut = w.readable
                w.readable = None
                if not fut.done():
                    fut.set_result(not w.closed)
            else:
                w.readable_pending = True
        if events & (_IROH_EV_WRITABLE | _IROH_EV_CLOSED):
            if w.writable is not None:
                fut = w.writable
                w.writable = None
                if not fut.done():
                    fut.set_result(not w.closed)
            else:
                w.writable_pending = True


class _IrohTransport:
    """The iroh transport: a non-blocking :class:`IrohConnection` driven by an
    :class:`_IrohLoop` (ADR-0019), reshaped into the byte transport a
    :class:`glowcap.Session`'s serve loop reads. ``read`` sources raw
    inbound bytes through the sidecar's non-blocking ``try_read``, the
    readiness loop, not a parked blocking read, decides when bytes are
    available, and the host's stream delimiter frames them above. ``write``
    goes through the non-blocking ``try_write``, re-arming on the next writable
    record when the sidecar buffer is full (the session's one writer task
    serializes the writes, so the retry never interleaves frames). The write
    contract every transport record shares: ``write()`` moves bytes only: it
    must not call host verbs or feed a connection, because it runs inside the
    writer's pass and a reentrant flush would deadlock or interleave frames.

    Lifetime: a server-accepted transport borrows the server's loop and
    netlayer. A dialing transport minted its own netlayer and loop
    (``owns_loop``) and tears both down on close, in this order,
    unregister, release the connection, close the loop, release the netlayer,
    so no callback still touches the endpoint when it is freed. No call ever
    parks on this connection, so ``close`` cannot race a parked read."""

    def __init__(
        self, conn: IrohConnection, loop: _IrohLoop, owned_netlayer: IrohNetlayer | None = None, owns_loop: bool = False
    ):
        self._conn = conn
        self._loop = loop
        self._owns_loop = owns_loop
        self._owned_netlayer = owned_netlayer
        self._read_buf = (ctypes.c_uint8 * _READ_CHUNK_BYTES)()
        self._closed = False

    async def read(self) -> bytes | None:
        while True:
            # Drain every byte available (the readiness signal is
            # edge-ish, so leaving bytes buffered in the sidecar could stall
            # until fresh data); the chunks are copied out so the read buffer
            # can be reused by the next read.
            chunks: list[bytes] = []
            while True:
                n = self._conn.try_read_into(self._read_buf)
                if n == _WOULD_BLOCK:
                    break
                if n == _ERR_CLOSED:
                    # Drained, then a clean end of stream: hand back what
                    # arrived first; the next read reports the close.
                    return b"".join(chunks) if chunks else None
                chunks.append(ctypes.string_at(self._read_buf, n))
            if chunks:
                return b"".join(chunks)
            # Nothing buffered yet: park on this connection's readiness, not a
            # wire read. False means it was released/closed under us.
            if not await self._loop.wait_readable(self._conn):
                return None

    async def write(self, data: bytes) -> None:
        offset = 0
        while offset < len(data):
            n = self._conn.try_write(data, offset)
            if n != _WOULD_BLOCK:
                offset += n
                continue
            if not await self._loop.wait_writable(self._conn):
                raise GlowcapError(_ERR_CLOSED, "iroh connection closed while writing")

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        # Drop the routing entry first so no further readiness record resolves
        # a waiter on this connection, then free the sidecar connection (no
        # call parks on it, so the release cannot race a read). The dialing
        # transport owns the loop and netlayer: close the loop (removing the
        # readiness-fd reader and waking every waiter) before releasing the
        # netlayer, so no callback still touches the endpoint when it is freed.
        # Each step runs even when an earlier one failed, and the first failure
        # is the one raised with the later ones retained on it.
        steps: list[Callable[[], object]] = [partial(self._loop.unregister, self._conn), self._conn.close]
        if self._owns_loop:
            steps.append(self._loop.close)
            if self._owned_netlayer is not None:
                steps.append(self._owned_netlayer._start_close_task)
        _run_every_step(steps)

    async def wait_closed(self) -> None:
        """Join an owned endpoint release started by synchronous ``close``."""
        first: BaseException | None = None

        def fail(error: BaseException) -> None:
            nonlocal first
            if first is None:
                first = error
            elif error is not first:
                _retain_cleanup_failure(first, error)

        try:
            if not self._closed:
                self.close()
        except BaseException as error:
            fail(error)
        # A failed close still started the release; the join runs regardless.
        if self._owned_netlayer is not None:
            try:
                await self._owned_netlayer.close()
            except BaseException as error:
                fail(error)
        if self._loop.failure is not None:
            fail(self._loop.failure)
        if first is not None:
            raise first


async def _open_byte_channel(
    node_id: str, direct_addresses: str, reachability: int | Reachability, worker_threads: int | None = None
) -> tuple[_IrohTransport, str | None]:
    """Open one runtime-owned iroh channel and return its remote proof.

    One transport attempt. A dial staged through the driver loop retries
    transient faults on the runtime's ``GLOWCAP_DISCOVERY_DIAL_*`` budget
    (ADR-0018); a raw transport dial raises its first fault.
    """
    netlayer = await IrohNetlayer.open(IrohConfig(reachability, worker_threads=worker_threads))
    loop = _IrohLoop(netlayer)
    loop.start()
    try:
        conn = await loop.dial(node_id, direct_addresses)
    except BaseException:
        loop.close()
        await netlayer.close()
        raise
    loop.register(conn)
    return (_IrohTransport(conn, loop, netlayer, owns_loop=True), conn.remote_node_id())


async def dial_locator_for_relay(locator: str, reachability: int | Reachability) -> _IrohTransport:
    """Dial an iroh ``ocapn://`` locator to a raw byte channel for a
    byte-transparent relay: no CapTP handshake, since the relay only pipes bytes
    and the two ends key the session end to end. This is the Python parallel to
    the TypeScript ``dialLocatorForRelay``. The iroh readiness compose lives in
    each binding, over the same C-ABI conn and readiness primitives, as
    the iroh serve loop does.

    Returns an ``_IrohTransport`` (``async read() -> bytes | None``,
    ``async write(bytes)``, ``close()``). ``close`` unregisters the connection,
    stops the readiness loop, and releases the ephemeral netlayer it minted.
    One call makes one transport attempt. The embedding application owns any
    reconnect policy around that relay request."""
    from ._locator import parse_locator

    parsed = parse_locator(locator)
    if parsed.transport != TRANSPORT_IROH:
        raise ValueError(f"expected an iroh locator, got transport {parsed.transport!r}")
    node_id = parsed.designator
    direct_addresses = parsed.hints.get(HINT_DIRECT_ADDRESSES, "")
    if not isinstance(direct_addresses, str):
        raise ValueError("iroh direct-addresses hint must be a string")

    channel, _proof = await _open_byte_channel(node_id, direct_addresses, reachability, worker_threads=1)
    return channel


class IrohServer(DriverServer):
    """A driver-owned iroh listener.

    The supplied Host, when present, is transferred into the same driver loop
    that owns the iroh resident. The driver owns listener admission and keeps
    yielded sessions alive until their own release.
    """

    def __init__(self, driver_loop, listener, *, retire_loop: bool):
        super().__init__(driver_loop, listener, retire_loop=retire_loop)

    @classmethod
    async def _open(cls, config: IrohConfig, seed: bytes | None = None, host: Host | None = None) -> IrohServer:
        selected_seed = listener_seed(seed, host)
        return await cls._open_ffi_loop(config, selected_seed, host)

    @classmethod
    async def _open_ffi_loop(cls, config: IrohConfig, secret_seed: bytes, host: Host | None) -> IrohServer:
        selected_codec = host.codec if host is not None else _DEFAULT_CODEC
        prepared = prepare_driver_loop(host, selected_codec, seed=secret_seed)
        loop = prepared.loop
        listener = None
        try:
            node_id = await adopt_loop_provider(loop, config, seed=secret_seed)
            listener = loop.listen(TRANSPORT_IROH, node_id)
            loop.start()
            await loop.wait_listener(listener)
            loop.select_listener(listener)
            return cls(loop, listener, retire_loop=prepared.owns_loop)
        except BaseException as error:
            _rollback_listener_construction(error, loop, listener, prepared.owns_loop)
            raise

    @property
    def node_id(self) -> str:
        return self.designator

    @property
    def direct_addresses(self) -> str:
        locator = self._driver_loop.listener_locator(self._listener)
        direct = locator.hints.get(HINT_DIRECT_ADDRESSES, "")
        if not isinstance(direct, str):
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "iroh direct-addresses hint is not text")
        return direct


async def listen(config: IrohConfig, *, seed: bytes | None = None, host: Host | None = None) -> IrohServer:
    """Bind an iroh endpoint and return an :class:`IrohServer` you iterate for
    each accepted :class:`glowcap.Session`. ``reachability`` (a
    :class:`Reachability`) is required and sets the endpoint's addressing
    posture. There is no default. ``seed`` is a 32-byte Ed25519 secret
    for a stable endpoint id, or ``None`` for a fresh random one shared with
    the :class:`Host`. Pass ``host`` only when it was built from the same seed
    (one identity for netlayer and session). ``config`` carries the endpoint's
    timeouts (see :class:`IrohConfig`). A server that treats a live session as
    presence should set ``idle_timeout_ms``, because that is what ends a
    connection whose peer was killed rather than closed. Needs the iroh ABI
    library (``zig build iroh-abi``)."""
    return await IrohServer._open(config, seed, host)
