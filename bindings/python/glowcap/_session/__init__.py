"""Application-owned CapTP Session state and construction.

The package root owns the public class identity, every mutable field, and the
dial/accept handshake. :mod:`.lifecycle` owns terminal transition effects.
:mod:`.verbs` owns capability, identity, and GC operations. The leaves have no
initializer, finalizer, or runtime edge back to this root.
"""

from __future__ import annotations

import asyncio
import ctypes

from .. import _constants as _abi
from .. import _pump
from .._abi_value import _validate_handshake_timeout
from .._errors import GlowcapError, PartnerAbort, TerminalFailures, _check_host, _retain_cleanup_failure
from .._ffi_host import _host
from .._ffi_ocapn import _byte_buf, _ManagedFrame
from .._host import Host
from .._locator import Locator, _OwnedLocator
from .._transport import _join_retirement, _rollback_failed_transport
from .lifecycle import _LifecycleMixin
from .profile import SessionProfile, read_session_profile, read_session_transport_name
from .verbs import PartnerIdentity, SendRedeemingResult, _VerbsMixin
from .writer import Outbound

_ERR_CLOSED = _abi.ERR_CLOSED
_ERR_TIMEOUT = _abi.ERR_TIMEOUT
_HANDSHAKE_TIMEOUT_MS = _abi.HANDSHAKE_TIMEOUT_MS


class _OutboundScratch:
    """One Session's reusable C descriptors, used by its one writer."""

    __slots__ = ("frame", "prefix", "prefix_len")

    def __init__(self) -> None:
        self.frame = _ManagedFrame()
        self.prefix = (ctypes.c_ubyte * _abi.HOST_OUTBOUND_PREFIX_CAP)()
        self.prefix_len = ctypes.c_size_t()


class Session(_LifecycleMixin, _VerbsMixin):
    """A live CapTP session with one OCapN partner.

    The root is the sole storage and construction owner. The two private bases
    partition methods only: they define no initializer, finalizer, fields,
    cooperative ``super`` chain, or overlapping operation.
    """

    def __init__(self, ptr: ctypes.c_void_p, host: Host, transport):
        self._ptr: ctypes.c_void_p | None = ptr
        self._key = ptr.value or 0
        self._host = host
        self._transport = transport
        host._bind_running_loop()
        self._serve_task: asyncio.Task | None = None
        self._closing = False
        self._released = False
        self._partner_abort: PartnerAbort | None = None
        self._release_pending = False
        self._close_future: asyncio.Future[None] | None = None
        self._wire_failure: BaseException | None = None
        self._failure_ledger = TerminalFailures()
        # Every close caller shields this one effect owner. It remains strongly
        # held after completion so repeated close observes the exact outcome.
        self._terminal_task: asyncio.Task[None] | None = None
        # Loop-backed repeats can escalate pending-work policy while the first
        # close is in flight. The terminal coordinator drains every request.
        self._loop_close_tasks: set[asyncio.Task[None]] = set()
        self._close_request_signature: tuple[int, int, int] | None = None
        # Set by the one report of a closed transport. Pump-internal.
        self.transport_reported = False
        # Set while the writer holds a frame it took and has not finished
        # writing. Pump-internal.
        self.frame_unwritten = False
        self._transport_close_started = False
        self._close_deadline: asyncio.TimerHandle | None = None
        # Whether that deadline passed, and the terminal join it ends if so.
        self._close_expired = False
        self._close_join: asyncio.Timeout | None = None
        # FFI byte-fed progress is a child effect of the terminal
        # coordinator and must outlive cancellation of any one close waiter.
        self._close_task: asyncio.Task[None] | None = None
        self._retirement = asyncio.Event()
        # The writer task that owns every write to the transport.
        self._outbound = Outbound(self)
        # Reused only by the writer, one pass at a time. Payload bytes are
        # still copied before await because Python cannot retain the FFI frame
        # across it.
        self._outbound_scratch = _OutboundScratch()
        self._hosted = host._hosted
        self._gc_enabled = False
        try:
            self._loop: asyncio.AbstractEventLoop | None = asyncio.get_running_loop()
        except RuntimeError:
            self._loop = None
        host.register_session(self._key, self)

    # ── Construction: establish, dial, accept ───────────────────────────────

    @classmethod
    def _open_dialed_locator(
        cls, host: Host, locator: Locator, transport, pending_dial: tuple[int, int] | None = None
    ) -> Session:
        """Mint a dialing half without driving the signed handshake."""
        # Refuse a foreign loop before the mint: a handle minted and then
        # refused by the constructor would stay in the Host with no owner.
        host._bind_running_loop()
        out = ctypes.c_void_p()
        if pending_dial is None:
            with _OwnedLocator.create(locator) as owned:
                _check_host(
                    _host.glowcap_host_session_open_dialed_locator(host.raw, owned.borrow_view(), ctypes.byref(out))
                )
        else:
            _check_host(_host.glowcap_host_session_open_pending_dial(host.raw, *pending_dial, ctypes.byref(out)))
        return cls._adopt_minted(out, host, transport)

    @classmethod
    async def establish_dialed_locator(
        cls,
        host: Host,
        locator: Locator,
        transport,
        handshake_timeout_ms: int | None = _HANDSHAKE_TIMEOUT_MS,
        *,
        verified_channel_key: str | None,
        pending_dial: tuple[int, int] | None = None,
    ) -> Session:
        """Mint and establish the dialing half over an owned byte channel.

        ``verified_channel_key`` is the partner key the transport itself
        authenticated, or ``None`` for a transport with no channel proof. Every
        caller states it, so a transport with a proof cannot drop it in silence."""
        try:
            session = cls._open_dialed_locator(host, locator, transport, pending_dial)
        except BaseException as primary:
            await _rollback_failed_transport(primary, transport)
            raise
        return await session._bind_channel_proof_and_establish(verified_channel_key, handshake_timeout_ms)

    @classmethod
    async def establish_accepted(
        cls,
        host: Host,
        transport_name: str,
        server_designator: str,
        transport,
        accepted_local_addr: str = "",
        handshake_timeout_ms: int | None = _HANDSHAKE_TIMEOUT_MS,
        *,
        verified_channel_key: str | None,
    ) -> Session:
        """Mint and establish an accepted byte channel from a listener.

        ``verified_channel_key`` is stated by every caller, as for
        :meth:`establish_dialed_locator`. The transport is consumed on every
        outcome: a refusal closes it before raising."""
        try:
            session = cls._open_accepted(host, transport_name, server_designator, transport, accepted_local_addr)
        except BaseException as primary:
            await _rollback_failed_transport(primary, transport)
            raise
        return await session._bind_channel_proof_and_establish(verified_channel_key, handshake_timeout_ms)

    @classmethod
    def _open_accepted(
        cls, host: Host, transport_name: str, server_designator: str, transport, accepted_local_addr: str
    ) -> Session:
        """Mint an accepted half without driving the signed handshake."""
        transport_raw = transport_name.encode()
        server_raw = server_designator.encode()
        local_raw = accepted_local_addr.encode()
        transport_buf, transport_ptr = _byte_buf(transport_raw)
        server_buf, server_ptr = _byte_buf(server_raw)
        local_buf, local_ptr = _byte_buf(local_raw)
        designator_scheme = getattr(transport, "designator_scheme", None)
        if designator_scheme is None:
            raise GlowcapError(
                _abi.ERR_INVALID_ARGUMENT, "accepted byte-channel provider must declare its designator scheme"
            )
        host._bind_running_loop()
        out = ctypes.c_void_p()
        _check_host(
            _host.glowcap_host_session_open_accepted(
                host.raw,
                transport_ptr,
                len(transport_raw),
                designator_scheme,
                server_ptr,
                len(server_raw),
                local_ptr,
                len(local_raw),
                ctypes.byref(out),
            )
        )
        del transport_buf, server_buf, local_buf
        return cls._adopt_minted(out, host, transport)

    @classmethod
    def _adopt_minted(cls, out: ctypes.c_void_p, host: Host, transport) -> Session:
        """Wrap a freshly minted handle, releasing it if the wrapper refuses."""
        try:
            return cls(out, host, transport)
        except BaseException as primary:
            try:
                _check_host(_host.glowcap_host_session_release(out))
            except BaseException as cleanup:
                _retain_cleanup_failure(primary, cleanup)
            raise

    async def _bind_channel_proof_and_establish(
        self, verified_channel_key: str | None, handshake_timeout_ms: int | None
    ) -> Session:
        """Consume post-mint setup under this Session's transport ownership."""
        try:
            if verified_channel_key:
                self.bind_verified_channel_key(verified_channel_key)
            return await self._establish(handshake_timeout_ms)
        except BaseException as primary:
            try:
                await self._retire_unadopted()
            except BaseException as cleanup:
                if cleanup is not primary:
                    _retain_cleanup_failure(primary, cleanup)
            raise

    async def _retire_unadopted(self) -> None:
        self.close_transport()
        await _join_retirement(self._start_terminal_coordinator())

    async def _establish(self, handshake_timeout_ms: int | None = _HANDSHAKE_TIMEOUT_MS) -> Session:
        """Drive the bounded signed handshake and abandon on every failure."""
        try:
            _validate_handshake_timeout(handshake_timeout_ms)
            if handshake_timeout_ms:
                await asyncio.wait_for(_pump._run_handshake(self), handshake_timeout_ms / 1000)
            else:
                await _pump._run_handshake(self)
            return self
        except TimeoutError:
            self.close_transport()
            raise GlowcapError(
                _ERR_TIMEOUT, f"the partner did not finish the OCapN handshake within {handshake_timeout_ms}ms"
            ) from None
        except BaseException:
            self.close_transport()
            raise

    # ── Binding-internal state seam ─────────────────────────────────────────

    @property
    def raw(self) -> ctypes.c_void_p:
        self._host._assert_owner()
        if self._ptr is None:
            raise GlowcapError(_ERR_CLOSED, "the session has been released")
        return self._ptr

    @property
    def host(self) -> Host:
        """The Host shared by this session and all sibling sessions."""
        return self._host

    @property
    def released(self) -> bool:
        return self._released

    @property
    def closing_flag(self) -> bool:
        return self._closing

    @closing_flag.setter
    def closing_flag(self, value: bool) -> None:
        self._closing = value

    @property
    def is_closing(self) -> bool:
        return self._closing or self._released

    @property
    def close_requested(self) -> bool:
        """Whether this session is ending by request, its own or its Host's, or
        by a CLOSE the core already delivered. Pump seam."""
        return self.is_closing or self.close_delivered or self._host.release_started

    @property
    def failed(self) -> bool:
        """Whether a failure ended this session. Pump seam."""
        return self._wire_failure is not None

    @property
    def transport_close_started(self) -> bool:
        """Whether this side began closing the transport, which ends a pending
        read and write itself. Pump seam."""
        return self._transport_close_started

    @property
    def session_open(self) -> bool:
        self._host._assert_owner()
        return not self._released and _host.glowcap_host_session_is_open(self._ptr) == 1

    @property
    def profile(self) -> SessionProfile:
        """The settled version, codec, and mutually supported feature bits."""
        return read_session_profile(self.raw)

    @property
    def transport_name(self) -> str:
        """The exact netlayer symbol this connection was opened through."""
        return read_session_transport_name(self.raw)

    @property
    def close_delivered(self) -> bool:
        """The core delivered CLOSE, and the writer owns the transport close."""
        return self._outbound.close_delivered

    def request_flush(self) -> int:
        """Wake this session's writer, how a FLUSH action lands. Returns
        before any byte is written, with the pass that takes every frame
        queued so far. Binding-internal."""
        return self._outbound.request()

    async def written(self, covering: int) -> None:
        """Wait until that writer pass has finished. Pump seam."""
        await self._outbound.written(covering)

    @property
    def writing(self) -> bool:
        """Whether a writer pass is running or requested. Pump seam."""
        return self._outbound.writing

    async def writer_exited(self) -> None:
        """Return once this session's writer has exited. Pump seam."""
        await self._outbound.exited()

    def close_after_flush(self, result: int) -> None:
        """Have the writer drain what the core queued ahead of a CLOSE
        action, then retire the session and settle an explicit close with
        ``result``. Binding-internal."""
        self.arm_close_deadline()
        self._outbound.close_after_flush(result)

    def _own_writer(self, task: asyncio.Task[None]) -> None:
        self._host._own_session_writer(task)

    @property
    def outbound_scratch(self) -> _OutboundScratch:
        return self._outbound_scratch

    @property
    def transport(self):
        return self._transport

    @property
    def gc(self):
        return self._host.gc

    @property
    def gc_enabled(self) -> bool:
        return self._gc_enabled

    @property
    def hosted(self) -> dict[int, int]:
        return self._hosted

    def schedule_on_loop(self, run) -> None:
        """Hop a finalizer drain onto the Session's owning event loop."""
        loop = self._loop
        if loop is None:
            return
        try:
            loop.call_soon_threadsafe(run)
        except RuntimeError:
            pass  # closed-loop Host teardown reclaims the partner export

    def guard_open(self) -> None:
        """Refuse an operation after terminal teardown has begun."""
        self._host._assert_owner()
        if self._closing or self._released:
            self.raise_wire_failure()
            raise GlowcapError(_ERR_CLOSED, "connection closed")


__all__ = ["PartnerIdentity", "SendRedeemingResult", "Session"]
