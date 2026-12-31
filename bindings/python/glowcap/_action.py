"""Internal: host-action execute: the embedder-contract switch the CapTP
host drain runs.

:class:`~glowcap._host.Host` owns park/kick/vows and the Session registry.
Decode/types come from the generated ``_host_action_gen`` module
(``zig build gen-binding-host-action``). This module owns the shared C drain
(``glowcap_host_pump_drain``) with sync park-only hooks, then runs each parked
arm (dial, flush, close, gift-id entropy, settle, fail) after the C loop
returns: so async I/O never runs inside the C callback.
"""

from __future__ import annotations

import ctypes
import secrets
from dataclasses import dataclass
from typing import TYPE_CHECKING, NamedTuple

from . import _constants as _abi
from ._errors import GlowcapError, _check_host, _host_error, _retain_cleanup_failure, _vow_failure
from ._ffi_host import _host, _HostPumpArmFn, _HostPumpHooks
from ._ffi_ocapn import _byte_buf
from ._host_action_gen import (
    HOST_ACTION_FAIL,
    HOST_ACTION_SETTLE,
    CancelDial,
    Close,
    Dial,
    Fail,
    Flush,
    HostAction,
    NeedGiftId,
    Resume,
    Settle,
    decode,
    dispatch,
)

if TYPE_CHECKING:
    from ._session import Session

_OK = _abi.OK


def _answer_gift_id(draw, provide, failed, record) -> None:
    """Answer with a drawn gift id, or say that none could be. The Host is not
    told why a draw failed, so that is recorded first. The two refusals that
    leave the ticket open settle it as failed before they reach the caller."""
    try:
        gift_id = draw()
    except Exception as undrawn:
        record(undrawn)
        failed()
        return
    try:
        provide(gift_id)
    except GlowcapError as refusal:
        if refusal.code in (_abi.ERR_INVALID_ARGUMENT, _abi.ERR_NULL_POINTER):
            try:
                failed()
            except GlowcapError as second:
                _retain_cleanup_failure(refusal, second)
        raise


class _Unread(NamedTuple):
    """An action this binding could not read, and the vow it would have settled."""

    ticket: int | None
    error: GlowcapError


@dataclass(frozen=True, slots=True)
class _ParkedFlush(Flush):
    target: Session | None


@dataclass(frozen=True, slots=True)
class _ParkedClose(Close):
    target: Session | None


def _unread(action, cause: BaseException) -> _Unread:
    error = GlowcapError(_abi.ERR_INTERNAL, f"glowcap ABI returned an invalid host action: {cause}")
    error.__cause__ = cause
    return _Unread(action.ticket if action.kind in (HOST_ACTION_SETTLE, HOST_ACTION_FAIL) else None, error)


def _park_actions(host) -> tuple[list[HostAction | _Unread], bool, GlowcapError | None]:
    """Run ``glowcap_host_pump_drain`` with park-only arms. Return decoded
    actions in queue order, whether the Host yielded, and the failure that
    ended the drain early. The actions parked before a failure are already
    popped, so the caller runs them whatever the failure. Views are copied inside
    ``decode`` before the next pop frees them. An action that cannot be read is
    accepted too, because the Host offers a refused one again ahead of all the
    others. Bind FLUSH and CLOSE to the original wrapper before another action
    can run a task that retires it and reuses its address."""
    parked: list[HostAction | _Unread] = []

    @_HostPumpArmFn
    def park(_ctx, _host_ptr, action, out_progressed) -> int:
        try:
            decoded = decode(action.contents)
            if isinstance(decoded, Flush):
                decoded = _ParkedFlush(decoded.session_ptr, host.get_session(decoded.session_ptr))
            elif isinstance(decoded, Close):
                decoded = _ParkedClose(decoded.session_ptr, decoded.result, host.get_session(decoded.session_ptr))
            parked.append(decoded)
        except BaseException as error:
            parked.append(_unread(action.contents, error))
        if out_progressed:
            out_progressed[0] = 1
        return _OK

    # Keep the callback + hooks alive for the duration of the C call via
    # locals (do not stash on Host private fields).
    hooks = _HostPumpHooks(None, park, park, park, park, park)
    acted = ctypes.c_uint32(0)
    yielded = ctypes.c_uint32(0)
    rc = _host.glowcap_host_pump_drain(host.raw, ctypes.byref(hooks), ctypes.byref(acted), ctypes.byref(yielded))
    return parked, yielded.value != 0, None if rc == _OK else _host_error(rc)


class _Handlers:
    """The executor for popped host actions. Dumb by construction: every decision
    was already made in the core. Each arm is pure I/O or marshalling. The
    kind inventory lives in generated ``dispatch``, so a new kind fails
    generate/check. One instance per Host: building this table per action
    cost more than the action it dispatched."""

    __slots__ = ("_host",)

    def __init__(self, host) -> None:
        self._host = host

    async def dial(self, a: Dial) -> None:
        # A popped DIAL is not owned by the FFI action queue. Hand
        # it to the Host before returning so teardown can cancel and join it
        # without serializing this drain behind network establishment.
        from ._dial import run_dial_ticket

        self._host.start_dial_task(
            a.ticket, a.route_index, lambda: run_dial_ticket(self._host, a.ticket, a.route_index)
        )

    async def cancel_dial(self, a: CancelDial) -> None:
        self._host.start_dial_cancellation(a.ticket, a.route_index)

    async def flush(self, a: _ParkedFlush) -> None:
        # The session's writer owns the write, so this drain, and the serve
        # loop running it, keeps reading while the partner is slow to. A write
        # failure retires only that session, never this Host drain.
        session = a.target
        if session is not None and not session.released:
            session.request_flush()

    async def close(self, a: _ParkedClose) -> None:
        # The writer drains what the core queued ahead of this CLOSE, then
        # retires the session and settles an explicit close.
        session = a.target
        if session is not None and not session.released:
            session.close_after_flush(a.result)

    async def need_gift_id(self, a: NeedGiftId) -> None:
        def provide(gift_id: bytes) -> None:
            buf, ptr = _byte_buf(gift_id)
            _check_host(_host.glowcap_host_provide_gift_id(self._host.raw, a.ticket, ptr, 32))

        _answer_gift_id(
            lambda: secrets.token_bytes(32),
            provide,
            lambda: _check_host(_host.glowcap_host_gift_id_failed(self._host.raw, a.ticket)),
            lambda undrawn: self._host._record_callerless_failure("host.action", undrawn),
        )

    async def settle(self, a: Settle) -> None:
        self._host.settle_vow(a.ticket, True, a.value)

    async def fail(self, a: Fail) -> None:
        self._host.settle_vow(a.ticket, False, _vow_failure(a.result, a.message, a.cause))

    async def resume(self, a: Resume) -> None:
        # The shared C pump reports this as `yielded` before dispatch; keep
        # the exhaustive generated handler complete for direct callers.
        _ = a


async def _run_action(host, action: HostAction | _Unread) -> None:
    if isinstance(action, _Unread):
        if action.ticket is not None:
            host.settle_vow(action.ticket, False, action.error)
        raise action.error
    await dispatch(action, host.action_handlers)
