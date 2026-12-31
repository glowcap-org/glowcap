"""Internal Host connector, publication, and session-directory operations."""

from __future__ import annotations

import ctypes
import secrets
from typing import TYPE_CHECKING, NamedTuple

from .. import _constants as _abi
from .._abi_value import _c_uint, _ref_to_c
from .._constants_gen import SESSION_LIMIT_OPTIONS_ABI_VERSION
from .._errors import GlowcapError, _check_host
from .._ffi_host import _host, _SessionLimitOptions
from .._ffi_ocapn import _byte_buf, _Reference
from .._promise import RemotePromise, _retain_promise_id
from .._trampoline import _HOSTED_FREE, _TRAMPOLINE, _BehaviorEntry
from .._trampoline import _register_behavior as _register_global_behavior
from .._trampoline import _unregister_behavior as _unregister_global_behavior
from .._value import Behavior, Ref
from .state import HostMixinBase

_ERR_INVALID_ARGUMENT = _abi.ERR_INVALID_ARGUMENT

if TYPE_CHECKING:
    from .._session import Session
    from .._transport import Connector


def machine_memory_share(percent: int) -> int:
    """The bytes that ``percent`` hundredths of this machine's memory is.

    On Linux a control group limit smaller than the machine counts in its
    place, so a container reads its own limit. Pass the result to
    ``Host.set_memory_limit`` once, when the Host starts. A store's record
    cache and what the application allocates are outside a Host's count, so
    choose a share that leaves them room.
    """
    out = ctypes.c_uint64()
    share = _c_uint("percent", percent, ctypes.c_uint32, minimum=1)
    _check_host(_host.glowcap_host_machine_memory_share(share, ctypes.byref(out)))
    return out.value


class MemoryStanding(NamedTuple):
    """Where a Host stands against its memory limit (``Host.memory_standing``)."""

    refusing: bool
    """The Host holds calls that start new work and refuses new sessions."""
    sessions_held: int
    """Sessions that wait for memory now, with input to read or output to send."""
    sessions_refused: int
    """Sessions refused as they opened, since the Host began."""
    sessions_ended: int
    """Sessions ended to give memory back, since the Host began."""


class _PublicationMixin(HostMixinBase):
    def retain(self, ref: Ref | RemotePromise) -> Ref:
        """Keep an independent occurrence of a reference or far answer from this Host.

        Releasing either wrapper leaves the other usable. The returned
        occurrence is collected when unreachable even if Session GC is off.
        """
        if isinstance(ref, RemotePromise):
            return self._gc.adopt_ref(_retain_promise_id(self, ref))
        raw = self.raw
        c_ref = _ref_to_c(ref)
        out = _Reference()
        _check_host(_host.glowcap_host_ref_retain(raw, ctypes.byref(c_ref), ctypes.byref(out)))
        return self._gc.adopt_ref(out.id)

    def release(self, ref: Ref) -> None:
        """Give back one occurrence, spending this wrapper after success."""
        self._gc.release_ref(self.raw, ref)

    def register_connector(self, connector: Connector) -> None:
        """Retain an explicit byte-fed connector for future handoff dials.

        Registration is keyed by the connector's advertised symbols. Replacing
        a different connector is refused so a later redeem cannot silently use
        a changed transport authority.
        """
        self.install_connectors((connector,))

    def install_connectors(self, connectors) -> None:
        """Publish a connector set atomically.

        Validation walks the complete set and the existing registry before the
        first assignment. A failed install therefore cannot leave a later
        handoff symbol pointing at a connector that was only partly composed.
        """
        from .._transport import Connector

        pending: dict[str, Connector] = {}
        for connector in connectors:
            if not isinstance(connector, Connector):
                raise TypeError("connectors must contain glowcap transport Connector values")
            for transport in connector.transports:
                prior = self._connectors.get(transport)
                if prior is not None and prior is not connector:
                    raise GlowcapError(
                        _ERR_INVALID_ARGUMENT, f"host already has a different connector for {transport!r}"
                    )
                pending_prior = pending.get(transport)
                if pending_prior is not None and pending_prior is not connector:
                    raise GlowcapError(
                        _ERR_INVALID_ARGUMENT, f"connector set has conflicting authorities for {transport!r}"
                    )
                pending[transport] = connector
        self._connectors.update(pending)

    def _connector_for(self, transport: str) -> Connector | None:
        return self._connectors.get(transport)

    async def enliven(self, sturdyref: str, *, captp_version: str | None = None) -> Ref:
        """Enliven a complete sturdyref without naming a session (ADR-0007):
        the Host selects an open session, joins a matching staged dial,
        or queues a DIAL action. An unmatched handshake or competing route
        plan raises a would-block error before allocating a vow.
        :meth:`Session.enliven` always uses that session and checks the peer."""
        swiss = sturdyref.encode()
        buf, ptr = _byte_buf(swiss)
        out = ctypes.c_uint64()
        if captp_version is None:
            code = _host.glowcap_host_enliven(self.raw, ptr, len(swiss), ctypes.byref(out))
        else:
            from .._abi_value import _captp_version_id

            code = _host.glowcap_host_enliven_for_version(
                self.raw, _captp_version_id(captp_version), ptr, len(swiss), ctypes.byref(out)
            )
        _check_host(code)
        return await self._await_host_capability(out.value, "enliven")

    async def fetch_at(self, locator, name: str) -> Ref:
        """Fetch ``name`` at a typed locator through this Host's profile."""
        from .._locator import _OwnedLocator

        encoded = name.encode()
        _buf, ptr = _byte_buf(encoded)
        out = ctypes.c_uint64()
        with _OwnedLocator.create(locator) as owned:
            _check_host(
                _host.glowcap_host_fetch_at(self.raw, owned.borrow_view(), ptr, len(encoded), ctypes.byref(out))
            )
        return await self._await_host_capability(out.value, "fetch")

    async def _await_host_capability(self, vow: int, operation: str) -> Ref:
        from .._promise import _await_minted, _classify_live_ref

        result = await _await_minted(self, vow, track_gc=False)
        return _classify_live_ref(self._gc, result, operation)

    def set_advertised_locator(self, locator) -> None:
        """Retain a validated clone of this Host's complete location."""
        from .._locator import _OwnedLocator

        with _OwnedLocator.create(locator) as owned:
            _check_host(_host.glowcap_host_set_advertised_locator(self.raw, owned.borrow_view()))

    def remove_advertised_locator(self, transport: str) -> None:
        """Remove this Host's retained locator for ``transport``."""
        data = transport.encode()
        buf, ptr = _byte_buf(data)
        _check_host(_host.glowcap_host_remove_advertised_locator(self.raw, ptr, len(data)))

    def set_session_limits(
        self,
        *,
        max_frame_bytes: int = 0,
        queue_cap: int = 0,
        outbound_high_water_bytes: int = 0,
        max_retained_sent_answer_bytes: int = 0,
        max_sessions: int = 0,
    ) -> None:
        """Apply selective limits to peers minted after this call.

        Zero leaves that field unchanged. The durable sent-answer budget is
        separate from transient outbound flow pressure. ``max_sessions`` is
        the Host-wide cap on live sessions.
        """
        values = [
            _c_uint(name, value, ctypes.c_size_t)
            for name, value in (
                ("max_frame_bytes", max_frame_bytes),
                ("queue_cap", queue_cap),
                ("outbound_high_water_bytes", outbound_high_water_bytes),
                ("max_retained_sent_answer_bytes", max_retained_sent_answer_bytes),
                ("max_sessions", max_sessions),
            )
        ]
        options = _SessionLimitOptions(SESSION_LIMIT_OPTIONS_ABI_VERSION, ctypes.sizeof(_SessionLimitOptions), *values)
        _check_host(_host.glowcap_host_set_session_limits(self.raw, ctypes.byref(options)))

    def set_ingress_limits(self, *, max_pending_turns: int, max_pending_bytes: int, max_chunk_bytes: int) -> None:
        """Configure queue bounds before any session or eventual send.

        Byte bounds include message spines and queue rows. Configuration
        allocates no payload storage.
        """
        values = [
            _c_uint(name, value, ctypes.c_uint32, minimum=1)
            for name, value in (
                ("max_pending_turns", max_pending_turns),
                ("max_pending_bytes", max_pending_bytes),
                ("max_chunk_bytes", max_chunk_bytes),
            )
        ]
        _check_host(_host.glowcap_host_set_ingress_limits(self.raw, *values))

    def set_memory_limit(self, limit_bytes: int | None) -> None:
        """Limit the memory this Host allocates, or remove the limit with ``None``.

        The limit must cover current use and leave room to process releases.
        Near the limit, new calls wait while earlier releases and answers get
        through. If a read or sealed write still needs memory after the wait,
        the Host can close one session. It weighs memory held, stalled
        output and the work a close would interrupt.
        """
        limit = 0 if limit_bytes is None else _c_uint("limit_bytes", limit_bytes, ctypes.c_uint64, minimum=1)
        _check_host(_host.glowcap_host_set_memory_limit(self.raw, limit))
        # Room is progress for input the Host held, and no caller waits on it.
        self.schedule_kick()

    def set_memory_patience(self, patience_ms: int) -> None:
        """Set how long a partner's input may stay refused for memory before
        the Host can close a session, in milliseconds.

        The default is five seconds. A long wait keeps every session and
        serves calls late. A short one ends a session sooner, so the others
        are served sooner. Zero is refused. A change applies to input that
        already waits.
        """
        patience = _c_uint("patience_ms", patience_ms, ctypes.c_uint32, minimum=1)
        _check_host(_host.glowcap_host_set_memory_patience(self.raw, patience))
        if self._driver_loop is not None:
            self._driver_loop.schedule_step()
        elif self._memory_timer is not None:
            self._measure_memory_wait()

    def set_memory_session_floor(self, floor_bytes: int) -> None:
        """Set how many bytes a session may hold and still have its new calls
        read while the Host refuses new work for memory.

        Such a call is read when it and a reply as large as a frame fit below
        the room the Host keeps for work that frees memory, so one session
        that fills the Host does not make a quiet one wait. Input a session
        has waiting does not count. The default of zero gives no session
        that room.
        """
        floor = _c_uint("floor_bytes", floor_bytes, ctypes.c_uint32)
        _check_host(_host.glowcap_host_set_memory_session_floor(self.raw, floor))
        # A higher floor is progress for input the Host held, and no caller waits on it.
        self.schedule_kick()

    def memory_allocated(self) -> int:
        """The bytes this Host and its sessions hold now."""
        return self._memory()[0]

    def memory_limit(self) -> int | None:
        """This Host's memory limit in bytes, or ``None`` when it has none."""
        return self._memory()[1] or None

    def least_memory_limit(self) -> int:
        """The least limit ``set_memory_limit`` takes now: what the Host has
        allocated, and no less than the room its largest frame needs."""
        return self._memory()[2]

    def memory_standing(self) -> MemoryStanding:
        """Where this Host stands against its memory limit. glowcap logs none
        of it, so an application reads it to show or record."""
        refusing, held = ctypes.c_uint32(), ctypes.c_uint32()
        refused, ended = ctypes.c_uint64(), ctypes.c_uint64()
        _check_host(
            _host.glowcap_host_memory_standing(
                self.raw, ctypes.byref(refusing), ctypes.byref(held), ctypes.byref(refused), ctypes.byref(ended)
            )
        )
        return MemoryStanding(bool(refusing.value), held.value, refused.value, ended.value)

    def _memory(self) -> tuple[int, int, int]:
        allocated, limit, least = ctypes.c_uint64(), ctypes.c_uint64(), ctypes.c_uint64()
        _check_host(
            _host.glowcap_host_memory(self.raw, ctypes.byref(allocated), ctypes.byref(limit), ctypes.byref(least))
        )
        return allocated.value, limit.value, least.value

    def designator(self) -> str:
        """The canonical key designator (64 lowercase hex digits) for this
        node's identity seed: what a keyed-tcp locator names as its
        designator (ADR-0028)."""
        out = (ctypes.c_ubyte * 64)()
        buf, ptr = _byte_buf(self._seed)
        _check_host(_host.glowcap_host_designator_from_seed(ptr, 32, out, 64))
        return bytes(out).decode("ascii")

    def sealed_designator(self) -> str:
        """This node's name on a sealed transport (128 lowercase hex digits):
        what a noise-tcp or noise-relay locator names as its designator
        (ADR-0082). Its first 64 digits are `designator()`. Each call derives
        the node's ML-DSA-87 key again, so keep the result."""
        out = (ctypes.c_ubyte * 128)()
        buf, ptr = _byte_buf(self._seed)
        _check_host(_host.glowcap_host_sealed_designator_from_seed(ptr, 32, out, 128))
        return bytes(out).decode("ascii")

    def publish(self, name: str, behavior: Behavior) -> None:
        """Host ``behavior`` once and bind ``name`` as a Host-wide alias.

        Fetch lazily projects the actor onto a session. A deposited gift keeps
        that exact actor when a recipient later withdraws over its own exporter
        session (ADR-0039)."""
        # A Host publication is bound to no single session: its forwards always go
        # through the host, and a turn it runs belongs to whichever session
        # the deliver arrived on.
        data = name.encode()
        buf, ptr = _byte_buf(data)
        ctx = self._register_behavior(_BehaviorEntry(run=behavior, resolve_local=None))
        try:
            _check_host(
                _host.glowcap_host_publish(self.raw, ptr, len(data), _TRAMPOLINE, ctypes.c_void_p(ctx), _HOSTED_FREE)
            )
        except BaseException:
            self._unregister_behavior(ctx)
            raise

    def publish_reference(self, reference: Ref, entropy: bytes | None = None) -> str:
        """Publish the exact held reference, preserving its original authority.

        The publication owns an independent root until ``remove_durable``.
        After removal, the same entropy restores the name. Live collisions refuse.
        """
        entropy_bytes = secrets.token_bytes(_abi.HOST_DURABLE_ENTROPY_LEN) if entropy is None else bytes(entropy)
        if len(entropy_bytes) != _abi.HOST_DURABLE_ENTROPY_LEN:
            raise GlowcapError(_ERR_INVALID_ARGUMENT, "invalid durable entropy length")
        c_ref = _ref_to_c(reference)
        ebuf, eptr = _byte_buf(entropy_bytes)
        out = (ctypes.c_ubyte * _abi.HOST_DURABLE_SWISS_LEN)()
        written = _host.glowcap_host_publish_reference(
            self.raw, ctypes.byref(c_ref), eptr, len(entropy_bytes), out, len(out)
        )
        if written <= 0:
            _check_host(written)
        if written != len(out):
            raise GlowcapError(_abi.ERR_INTERNAL, "publication returned an invalid name length")
        self.schedule_kick()
        return bytes(out).decode("ascii")

    def unpublish(self, name: str) -> bool:
        """Remove the Host-wide alias ``name`` (alias-only).

        A later fetch misses on every session, while issued refs and deposited
        gifts keep the exact actor, whose behavior stays hosted for the Host's
        life. Returns ``False`` when no such alias exists."""
        data = name.encode()
        buf, ptr = _byte_buf(data)
        rc = _host.glowcap_host_unpublish(self.raw, ptr, len(data))
        if rc == _abi.ERR_NOT_FOUND:
            return False
        _check_host(rc)
        self.schedule_kick()
        return True

    def publish_durable(self, behavior: Behavior, entropy: bytes | None = None) -> str:
        """Publish ``behavior`` under a freshly minted durable swiss name and
        return that name: the swiss to place in a sturdyref beside this
        host's own locator (ADR-0007).

        The name is unpredictable, never reassigned, structurally disjoint
        from every mutable alias, and removable only through
        :meth:`remove_durable`. When supplied, ``entropy`` must be exactly
        ``HOST_DURABLE_ENTROPY_LEN`` bytes and restores the same name on a
        Host reconstructed from the same seed. Otherwise this method draws
        it from the OS RNG."""
        raw = self.raw
        width = _abi.HOST_DURABLE_ENTROPY_LEN
        if entropy is None:
            entropy_bytes = secrets.token_bytes(width)
        else:
            entropy_bytes = bytes(entropy)
            if len(entropy_bytes) != width:
                raise GlowcapError(_ERR_INVALID_ARGUMENT, f"durable entropy must be exactly {width} bytes")
        ebuf, eptr = _byte_buf(entropy_bytes)
        swiss_len = _abi.HOST_DURABLE_SWISS_LEN
        out = (ctypes.c_ubyte * swiss_len)()
        ctx = self._register_behavior(_BehaviorEntry(run=behavior, resolve_local=None))
        try:
            written = _host.glowcap_host_publish_durable(
                raw, eptr, len(entropy_bytes), _TRAMPOLINE, ctypes.c_void_p(ctx), _HOSTED_FREE, out, swiss_len
            )
            if written <= 0:
                _check_host(written)
        except BaseException:
            self._unregister_behavior(ctx)
            raise
        name = bytes(out[:written]).decode("ascii")
        self.schedule_kick()
        return name

    def _register_behavior(self, entry: _BehaviorEntry) -> int:
        """Retain one callback entry for this Host's FFI lifetime, or until the
        library's free callback when the registration passes one."""
        ctx = _register_global_behavior(entry, self)
        self._behavior_entries[ctx] = entry
        return ctx

    def _ffi_behavior_released(self, ctx: int) -> None:
        """The library freed an FFI-owned registration: its actor is gone."""
        entry = self._behavior_entries.pop(ctx, None)
        if entry is not None and entry.hosted_id is not None and self._hosted.get(entry.hosted_id) == ctx:
            del self._hosted[entry.hosted_id]

    def _unregister_behavior(self, ctx: int) -> None:
        """Undo a refused callback mint before it joins Host authority.
        Idempotent with the library's free callback."""
        self._behavior_entries.pop(ctx, None)
        _unregister_global_behavior(ctx)

    def remove_durable(self, swiss: str) -> bool:
        """Remove a minted durable publication (ADR-0007).

        After removal the sturdyref misses, while issued refs and deposited
        gifts keep the actor. Returns ``False`` when no such durable
        name exists."""
        data = swiss.encode()
        buf, ptr = _byte_buf(data)
        rc = _host.glowcap_host_remove_durable(self.raw, ptr, len(data))
        if rc == _abi.ERR_NOT_FOUND:
            return False
        _check_host(rc)
        self.schedule_kick()
        return True

    def register_session(self, ptr: int, session: Session) -> None:
        """Track a live session by its session address. Binding-internal: the
        :class:`Session` constructor calls it."""
        self._sessions[ptr] = session

    def unregister_session(self, ptr: int) -> None:
        """Stop tracking a released session. Binding-internal."""
        self._sessions.pop(ptr, None)

    def exporter_for(self, ref: Ref) -> Session | None:
        """The live :class:`Session` homing remote ``ref``, or ``None`` for a
        local, stale, foreign-Host, or closed-session capability.

        The answer is deterministic (ADR-0034): the reply's own token carries
        which session it lives in, so :meth:`Session.send_redeeming` resolves
        the exact exporter session it should host its back-channel on. There is
        no capture window and no dependence on which dial finished first, so it
        is right with several redeems in flight, and it finds an exporter a
        prior redeem already dialed -- a cache hit that opens no new session.
        :meth:`Session.send_redeeming` suppresses its own sending session and
        surfaces only a different exporter. Binding-internal."""
        c_ref = _ref_to_c(ref)
        if self._driver_loop is not None:
            out_value = self._driver_loop.claim_reference_exporter(c_ref)
        else:
            out = ctypes.c_void_p()
            _check_host(_host.glowcap_host_reference_exporter(self.raw, ctypes.byref(c_ref), ctypes.byref(out)))
            out_value = out.value
        # The handle is host-owned and lives with the exporter session, so the
        # registry lookup is the whole answer: a pointer with no live row is a
        # session this binding does not hold, which reads as no route.
        found = self._sessions.get(out_value) if out_value else None
        if found is None and out_value and self._driver_loop is not None:
            # A loop-owned Host redeems inside its own steps (ADR-0024), so
            # the exporter session it dialed exists with no wrapper yet. Wrap
            # it lazily, the constructor registers it, so a repeat lookup
            # returns this same object, and the loop stays its release
            # authority through the transport's back-reference.
            from .._loop import DriverLoop

            assert isinstance(self._driver_loop, DriverLoop)
            found = self._driver_loop.adopt_session(out_value)
        return found
