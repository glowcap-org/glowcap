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

from . import _constants as _abi
from ._errors import GlowcapError, _check_host, _vow_failure
from ._ffi_host import _host, _HostPumpArmFn, _HostPumpHooks
from ._ffi_ocapn import _byte_buf
from ._host_action_gen import (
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

_OK = _abi.OK


def _answer_gift_id(draw, provide, failed) -> None:
    """Complete entropy failure separately from FFI ticket refusal."""
    try:
        gift_id = draw()
    except Exception:
        failed()
        return
    provide(gift_id)


def _park_actions(host) -> tuple[list[HostAction], bool]:
    """Run ``glowcap_host_pump_drain`` with park-only arms. Return decoded
    actions in queue order. Views are copied inside ``decode`` before the
    next pop frees them."""
    parked: list[HostAction] = []
    callback_failure: BaseException | None = None

    @_HostPumpArmFn
    def park(_ctx, _host_ptr, action, out_progressed) -> int:
        nonlocal callback_failure
        try:
            parked.append(decode(action.contents))
        except BaseException as error:
            callback_failure = error
            return _abi.ERR_INTERNAL
        if out_progressed:
            out_progressed[0] = 1
        return _OK

    # Keep the callback + hooks alive for the duration of the C call via
    # locals (do not stash on Host private fields).
    hooks = _HostPumpHooks(None, park, park, park, park, park)
    acted = ctypes.c_uint32(0)
    yielded = ctypes.c_uint32(0)
    rc = _host.glowcap_host_pump_drain(host.raw, ctypes.byref(hooks), ctypes.byref(acted), ctypes.byref(yielded))
    if callback_failure is not None:
        raise GlowcapError(
            _abi.ERR_INTERNAL, f"glowcap ABI returned an invalid host action: {callback_failure}"
        ) from callback_failure
    _check_host(rc)
    return parked, yielded.value != 0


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

    async def flush(self, a: Flush) -> None:
        # The session's writer owns the write, so this drain, and the serve
        # loop running it, keeps reading while the partner is slow to. A write
        # failure retires only that session, never this Host drain.
        session = self._host.get_session(a.session_ptr)
        if session is not None:
            session.request_flush()

    async def close(self, a: Close) -> None:
        # The writer drains what the core queued ahead of this CLOSE, then
        # retires the session and settles an explicit close.
        session = self._host.get_session(a.session_ptr)
        if session is not None:
            session.close_after_flush(a.result)

    async def need_gift_id(self, a: NeedGiftId) -> None:
        def provide(gift_id: bytes) -> None:
            buf, ptr = _byte_buf(gift_id)
            try:
                _check_host(_host.glowcap_host_provide_gift_id(self._host.raw, a.ticket, ptr, 32))
            except GlowcapError as error:
                # The library breaks the answer of a handoff it could not
                # send. A refusal here is the cause of a send that had no
                # answer, so it belongs to that send and not to whichever
                # call happens to run this drain.
                self._host._record_callerless_failure("handoff.gift", error, layer=_abi.FAILURE_LAYER_BINDING)

        _answer_gift_id(
            lambda: secrets.token_bytes(32),
            provide,
            lambda: _check_host(_host.glowcap_host_gift_id_failed(self._host.raw, a.ticket)),
        )

    async def settle(self, a: Settle) -> None:
        self._host.settle_vow(a.ticket, True, a.value)

    async def fail(self, a: Fail) -> None:
        self._host.settle_vow(a.ticket, False, _vow_failure(a.result, a.message, a.cause))

    async def resume(self, a: Resume) -> None:
        # The shared C pump reports this as `yielded` before dispatch; keep
        # the exhaustive generated handler complete for direct callers.
        _ = a


async def _run_action(host, action: HostAction) -> None:
    await dispatch(action, host.action_handlers)
