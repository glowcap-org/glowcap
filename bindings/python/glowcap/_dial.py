"""Managed runtime and the byte-fed handoff dial seam.

``Runtime`` is the public composition boundary. It owns one Host and either a
FFI DriverLoop with installed providers or a byte-fed connector set. The
per-operation path only selects the already-retained authority for a locator.
Transport configuration never re-enters the dial call.
"""

from __future__ import annotations

import asyncio
import ctypes
from collections.abc import Callable, Iterable
from typing import TYPE_CHECKING, TypedDict

from . import _constants as _abi
from ._abi_value import _validate_handshake_timeout
from ._errors import GlowcapError, TerminalFailures, _check_host, _retain_cleanup_failure
from ._ffi_host import _host
from ._ffi_ocapn import _LocatorHintView, _LocatorView
from ._host import Host
from ._lifecycle import _UNSET, PendingWork, _close_options
from ._locator import Locator, _OwnedLocator
from ._transport import Connector, Provider, _join_owned, _join_retirement

if TYPE_CHECKING:
    from ._context import Context
    from ._loop import DriverLoop
    from ._session import Session

_ERR_INVALID_ARGUMENT = _abi.ERR_INVALID_ARGUMENT


class _HostOptions(TypedDict, total=False):
    """The keyword parameters of :class:`Host` that ``Runtime.open`` forwards."""

    seed: bytes
    profile: str
    codec: str
    captp_version: str
    features: object
    context: Context
    frame_cap: int
    local_turn_budget: int


def _composition(values, label):
    try:
        result = tuple(values)
    except TypeError:
        raise GlowcapError(_ERR_INVALID_ARGUMENT, f"Runtime {label}s must be iterable") from None
    if not result:
        raise GlowcapError(_ERR_INVALID_ARGUMENT, f"Runtime requires at least one {label}")
    return result


def _validate_composition(values, expected, label):
    for value in values:
        if not isinstance(value, expected):
            raise TypeError(f"Runtime {label}s must contain {expected.__name__} values")


class Runtime:
    """One managed Host and one long-lived transport composition.

    ``Runtime.open`` returns an awaitable async context manager. Both of these
    forms are supported::

        async with Runtime.open(providers=[tcp.provider()]) as runtime:
            session = await runtime.connect(tcp.noise.locator(designator, "127.0.0.1", 9099))

        runtime = await Runtime.open(providers=[tcp.provider()])
        session = await runtime.connect(locator)
        await runtime.close()
    """

    def __init__(
        self,
        providers: tuple[Provider, ...],
        connectors: tuple[Connector, ...],
        *,
        adopt_host: Host | None,
        host_options: _HostOptions,
        handshake_timeout_ms: int | None,
    ) -> None:
        self._providers = providers
        self._connectors = connectors
        self._adopt_host = adopt_host
        self._host_options = host_options
        self._handshake_timeout_ms = handshake_timeout_ms
        self._host: Host | None = None
        self._loop: DriverLoop | None = None
        self._opening_waiters = 0
        self._claimed = False
        self._abandoned = False
        self._opening: asyncio.Task[None] | None = None
        self._closed = False
        self._failure_ledger = TerminalFailures()

    def _record_terminal_failure(self, error: BaseException) -> None:
        self._failure_ledger.record(error)

    def _raise_terminal_failure(self) -> None:
        self._failure_ledger.raise_first()

    @property
    def terminal_failures(self) -> tuple[BaseException, ...]:
        """Runtime-owned failures in observation order."""
        return self._failure_ledger.snapshot()

    @property
    def terminal_failure_count(self) -> int:
        """Observed terminal failures, including unretained overflow."""
        return self._failure_ledger.count

    @classmethod
    def open(
        cls,
        *,
        providers: Iterable[Provider] | None = None,
        connectors: Iterable[Connector] | None = None,
        adopt_host: Host | None = None,
        seed: bytes | None = None,
        profile: str | None = None,
        codec: str | None = None,
        captp_version: str | None = None,
        features: object = None,
        context: Context | None = None,
        frame_cap: int | None = None,
        local_turn_budget: int | None = None,
        handshake_timeout_ms: int | None = _abi.HANDSHAKE_TIMEOUT_MS,
    ) -> Runtime:
        """Construct a runtime. FFI setup is completed on first await/use.

        ``providers`` or ``connectors`` (exactly one) name the transport
        composition. ``seed``, ``profile``, ``codec``, ``captp_version``,
        ``features``, ``context``, ``frame_cap``, and ``local_turn_budget`` are
        the options of :class:`Host` and configure the Host this Runtime mints,
        so the frame cap is fixed when the Host is built and a driver loop
        inherits it. ``adopt_host`` transfers an existing Host instead and
        refuses every Host option, ``frame_cap`` included.
        """
        _validate_handshake_timeout(handshake_timeout_ms)
        if (providers is None) == (connectors is None):
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "Runtime.open requires providers or connectors, but not both")
        if providers is not None:
            selected_providers = _composition(providers, "provider")
            selected_connectors: tuple[Connector, ...] = ()
            _validate_composition(selected_providers, Provider, "provider")
        else:
            selected_providers = ()
            selected_connectors = _composition(connectors, "connector")
            _validate_composition(selected_connectors, Connector, "connector")
        host_options: _HostOptions = {}
        if seed is not None:
            host_options["seed"] = seed
        if profile is not None:
            host_options["profile"] = profile
        if codec is not None:
            host_options["codec"] = codec
        if captp_version is not None:
            host_options["captp_version"] = captp_version
        if features is not None:
            host_options["features"] = features
        if context is not None:
            host_options["context"] = context
        if frame_cap is not None:
            host_options["frame_cap"] = frame_cap
        if local_turn_budget is not None:
            host_options["local_turn_budget"] = local_turn_budget
        if adopt_host is not None and host_options:
            raise GlowcapError(
                _ERR_INVALID_ARGUMENT, f"adopt_host cannot be combined with Host options ({', '.join(host_options)})"
            )
        if profile not in (None, "interop", "glowcap"):
            raise GlowcapError(_ERR_INVALID_ARGUMENT, f"unknown Host profile {profile!r}")
        if profile is not None and (codec is not None or captp_version is not None):
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "profile cannot be combined with codec or captp_version")
        return cls(
            selected_providers,
            selected_connectors,
            adopt_host=adopt_host,
            host_options=host_options,
            handshake_timeout_ms=handshake_timeout_ms,
        )

    def __await__(self):
        return self._ensure_open().__await__()

    async def __aenter__(self) -> Runtime:
        return await self._ensure_open()

    async def __aexit__(self, *exc) -> None:
        await self.close()

    def _check_admission(self) -> None:
        # Host release seals admission even if a cancelled close waiter still
        # owes a join. _closed records completion of that join.
        if self._closed or self._abandoned or (self._host is not None and self._host._release_started):
            raise GlowcapError(_abi.ERR_CLOSED, "Runtime is closed")

    async def _ensure_open(self) -> Runtime:
        self._check_admission()
        if self._claimed:
            return self
        if self._opening is None:
            self._opening = asyncio.ensure_future(self._open())
        self._opening_waiters += 1
        try:
            await asyncio.shield(self._opening)
            self._check_admission()
            self._claimed = True
            return self
        except asyncio.CancelledError:
            # A cancelled entry has no __aexit__. Only the last waiter may
            # retire setup, and only before anyone has received the Runtime.
            if self._claimed or self._opening_waiters > 1:
                raise
            self._abandoned = True
            # An installer can itself be waiting for cancellation. A failed
            # installation has already moved on to rollback, which must finish.
            if not self.terminal_failure_count:
                self._opening.cancel()
            try:
                await _join_retirement(self.close())
            except asyncio.CancelledError:
                pass  # Raised below as the caller's own.
            except Exception as error:
                self._record_terminal_failure(error)
            raise
        finally:
            self._opening_waiters -= 1

    async def _open(self) -> None:
        from ._loop import DriverLoop

        host = self._adopt_host
        created_host = host is None
        loop = None
        try:
            if host is None:
                host = Host(**self._host_options)
            if self._providers:
                existing_loop = host.driver_loop is not None
                if existing_loop:
                    loop = host._driver_loop
                    assert loop is not None
                else:
                    loop = DriverLoop.take_host(
                        host,
                        # No caller deadline: the C ABI's unbounded-wait sentinel.
                        handshake_ms=_abi.DRIVER_WAIT_UNBOUNDED
                        if self._handshake_timeout_ms is None
                        else self._handshake_timeout_ms,
                    )
                # A supplied Host may retain an unarmed loop after a refused
                # registration. start() is idempotent once the reader is live.
                loop.start()
                for provider in self._providers:
                    await provider.install(loop)
                managed_host = loop.wrapper_host()
                # The FFI provider registry is the lifetime authority;
                # Runtime keeps no parallel provider table.
                self._host = managed_host
                self._loop = loop
                self._providers = ()
            else:
                if host.driver_loop is not None:
                    raise GlowcapError(
                        _ERR_INVALID_ARGUMENT, "a byte-fed Runtime cannot use a Host already owned by a driver loop"
                    )
                host.install_connectors(self._connectors)
                # Host._connectors is the one durable byte-fed authority used by
                # handoff redemption; Runtime only owns the Host and mode.
                self._host = host
                self._connectors = ()
        except BaseException as error:
            if not (self._abandoned and isinstance(error, asyncio.CancelledError)):
                self._record_terminal_failure(error)
            if created_host:
                try:
                    if loop is None:
                        if host is not None:
                            await host.close()
                    elif loop._aio is None:
                        # No provider or session has been admitted. Retiring
                        # this unpublished loop cannot depend on the reader
                        # whose registration just failed.
                        release = loop._release_ffi("runtime.open.release")
                        if release.error is not None:
                            self._record_terminal_failure(release.error)
                    else:
                        loop.close()
                        await loop.wait_closed()
                except BaseException as cleanup_error:
                    self._record_terminal_failure(cleanup_error)
            raise

    @property
    def host(self) -> Host:
        """The Host owned by this runtime after setup."""
        if self._host is None or not self._claimed:
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "Runtime is not open")
        return self._host

    async def connect(self, partner: Locator, *, handshake_timeout_ms: int | None = None):
        """Connect using the runtime's retained transport authority."""
        await self._ensure_open()
        if handshake_timeout_ms is not None:
            _validate_handshake_timeout(handshake_timeout_ms)
        timeout = self._handshake_timeout_ms if handshake_timeout_ms is None else handshake_timeout_ms
        if self._loop is not None:
            if handshake_timeout_ms is not None and timeout != self._handshake_timeout_ms:
                raise GlowcapError(
                    _ERR_INVALID_ARGUMENT, "FFI Runtime handshake_timeout_ms is configured at Runtime.open"
                )
            from ._loop import dial_shared_loop

            return await dial_shared_loop(self._loop, partner)
        connector = self.host._connector_for(partner.transport)
        if connector is None:
            raise GlowcapError(_ERR_INVALID_ARGUMENT, f"Runtime has no connector for {partner.transport!r}")
        return await connector.connect(self.host, partner, timeout, None)

    async def close(self, *, pending: PendingWork = PendingWork.CANCEL, grace_ms: object = _UNSET) -> None:
        _close_options(pending, grace_ms)
        if self._closed:
            self._raise_terminal_failure()
            return
        opening_error: BaseException | None = None
        cancellation: asyncio.CancelledError | None = None
        opening = self._opening
        if opening is not None:
            cancellation = await _join_owned(opening)
            if not opening.cancelled():
                opening_error = opening.exception()
            elif not self._abandoned:
                opening_error = asyncio.CancelledError()
        close_error: BaseException | None = None
        if self._host is not None:
            try:
                await self._host.close(pending=pending, grace_ms=grace_ms)
            except asyncio.CancelledError:
                # The Host retains its release task for a later close waiter.
                raise
            except BaseException as error:
                self._record_terminal_failure(error)
                close_error = error
            # A released native handle alone does not mean the Host joined
            # its behavior tasks. Only a completed close crosses both barriers.
            if self._host.released:
                self._closed = True
        else:
            # A Runtime that never committed an open Host owns no provider,
            # connector task, or admitted operation after `_open` unwinds.
            self._closed = True
        if cancellation is not None:
            raise cancellation
        if opening_error is not None:
            raise opening_error
        if close_error is not None:
            raise close_error
        if self._abandoned:
            self._raise_terminal_failure()


async def dial_exporter(locator: Locator, host: Host, introducer: Session | None, pending_dial: tuple[int, int]):
    """Redeem a DIAL action through the Host's retained connector authority."""
    connector = host._connector_for(locator.transport)
    if connector is None:
        raise GlowcapError.transport_unavailable(
            f"handoff redeem has no registered connector for {locator.transport!r}"
        )
    return await connector.connect(host, locator, _abi.HANDSHAKE_TIMEOUT_MS, introducer, pending_dial)


async def _submit_dial_report(host: Host, ticket: int, route_index: int, submit: Callable[[], int]) -> bool:
    while not host.released and not host.dial_cancel_requested(ticket, route_index):
        rc = submit()
        if rc != _abi.DIAL_REPORT_MEMORY_RETRY:
            _check_host(rc)
            return True
        # An allocation refusal leaves the exact report uncommitted.
        await host.wait_for_retry(lambda: host.released)
    return False


async def _report_dial_failed(host: Host, ticket: int, route_index: int, cause: int, reason: bytes) -> None:
    from ._ffi_ocapn import _byte_buf

    _buf, ptr = _byte_buf(reason)
    try:
        await _submit_dial_report(
            host,
            ticket,
            route_index,
            lambda: _host.glowcap_host_dial_failed(host.raw, ticket, route_index, cause, ptr, len(reason)),
        )
    except asyncio.CancelledError:
        if not host.released and not host.dial_cancel_requested(ticket, route_index):
            _hand_over_dial_failed(host, ticket, route_index, cause, reason)
        raise
    host.signal_close_activity()


def _hand_over_dial_failed(host: Host, ticket: int, route_index: int, cause: int, reason: bytes) -> None:
    """Report from a new task. Only the Host's CANCEL_DIAL ends a dial without its
    report, and a task cancelled by anyone else must still end."""
    host.start_dial_task(ticket, route_index, lambda: _report_dial_failed(host, ticket, route_index, cause, reason))


async def run_dial_ticket(host: Host, ticket: int, route_index: int) -> None:
    """Execute one concrete DIAL attempt and report its outcome."""
    session = None
    try:
        if host.released:
            return
        view = _LocatorView()
        count = ctypes.c_size_t()
        hints = None
        rc = _host.glowcap_host_pending_dial(
            host.raw, ticket, route_index, None, 0, ctypes.byref(view), ctypes.byref(count)
        )
        if rc == _abi.ERR_BUFFER_TOO_SMALL:
            capacity = count.value
            hints = (_LocatorHintView * capacity)()
            view = _LocatorView()
            count = ctypes.c_size_t()
            rc = _host.glowcap_host_pending_dial(
                host.raw, ticket, route_index, hints, capacity, ctypes.byref(view), ctypes.byref(count)
            )
        _check_host(rc)
        with _OwnedLocator.clone_view(ctypes.cast(ctypes.byref(view), ctypes.c_void_p)) as owned:
            locator = owned.value()
        source = ctypes.c_void_p()
        _check_host(_host.glowcap_host_pending_dial_introducer(host.raw, ticket, route_index, ctypes.byref(source)))
        introducer = host.get_session(source.value) if source.value else None
        session = await dial_exporter(locator, host, introducer, (ticket, route_index))
        adopted = ctypes.c_uint8()
        established = session
        committed = await _submit_dial_report(
            host,
            ticket,
            route_index,
            lambda: _host.glowcap_host_dialed(host.raw, ticket, route_index, established.raw, ctypes.byref(adopted)),
        )
        if not committed or not adopted.value:
            unadopted, session = session, None
            await unadopted._retire_unadopted()
            return
        # A reported dial retires close-relevant pending work; wake any parked
        # close driver.
        host.signal_close_activity()
        session.host_dialed = True
        session.serve()
        session = None
    except BaseException as error:
        if session is not None:
            try:
                await session._retire_unadopted()
            except BaseException as cleanup:
                if cleanup is not error:
                    _retain_cleanup_failure(error, cleanup)
        if host.released:
            return
        # The core owns cancellation only after issuing CANCEL_DIAL.
        if isinstance(error, asyncio.CancelledError) and host.dial_cancel_requested(ticket, route_index):
            raise
        cause = _abi.RouteFailure.PEER_UNREACHABLE
        reason = b"connector failed without a diagnostic"
        try:
            if isinstance(error, GlowcapError):
                reported = _abi.RouteFailure.from_cause(error.cause)
                if reported is not None:
                    cause = reported
            diagnostic = (
                f"glowcap error {error.code}: {error.message or ''}"
                if isinstance(error, GlowcapError) and cause == _abi.RouteFailure.TRANSPORT_UNAVAILABLE
                else str(error) or type(error).__name__
            )
            reason = diagnostic.encode("utf-8", errors="backslashreplace")
        except BaseException:
            # Rendering the rejection cannot retire the worker before it reports the route.
            pass
        if not isinstance(error, Exception):
            _hand_over_dial_failed(host, ticket, route_index, cause, reason)
            raise
        await _report_dial_failed(host, ticket, route_index, cause, reason)
