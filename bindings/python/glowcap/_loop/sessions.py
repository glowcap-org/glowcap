"""Internal driver-loop sessions owner."""

from __future__ import annotations

import asyncio
import ctypes
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .._session import Session

from .. import _constants as _c
from .._driver.transport import _LoopTransport
from .._errors import GlowcapError
from .._ffi_driver import _driver
from .._ffi_host import _CloseOptions
from .._lifecycle import _lifecycle_closed
from .._locator import Locator
from .errors import _check
from .state import DriverLoopMixinBase


class _SessionsMixin(DriverLoopMixinBase):
    async def connect_session(self, locator: Locator | str) -> Session:
        """Dial through the loop and wrap the opened session as the public
        :class:`glowcap.Session`, over the adopted wrapper Host: every session
        verb, promise, and trampoline works on it, with the driver loop as
        the transport and the drain."""
        ptr = await self.dial(locator)
        return self.adopt_session(ptr)

    def adopt_session(self, ptr: int) -> Session:
        """Transfer one event-delivered or claimed FFI handle into a Session
        wrapper, or return the wrapper that already owns it.

        A handle that is neither wrapped nor unclaimed has been released, and
        its pointer may name freed memory or a later session, so it is refused
        with ``ERR_CLOSED`` before any FFI call reads it.
        """
        from .._session import Session

        host = self.wrapper_host()
        existing = host.get_session(ptr)
        if existing is not None:
            return existing
        if ptr not in self._unclaimed_sessions:
            raise GlowcapError(_c.ERR_CLOSED, "the session handle was already released")
        closed, failure = self._unclaimed_sessions[ptr]
        transport = _LoopTransport(self)
        session = Session(ctypes.c_void_p(ptr), host, transport)
        self._unclaimed_sessions.pop(ptr, None)
        if closed:
            if failure is None:
                transport.mark_closed()
            else:
                transport.mark_failed(failure)
            session.close_transport()
        return session

    def session_release(self, session: int) -> None:
        """Release one loop-owned session handle: the loop spelling of
        ``glowcap_host_session_release``, which must not be called on
        sessions this loop minted.

        A handle a :class:`glowcap.Session` wraps (as :meth:`serve_session`
        leaves it) retires through that Session's own release, which keeps
        its partner abort and retires the wrapper with the handle. A release
        requested inside a hosted turn commits when the turn returns. A
        handle already released is refused with ``ERR_CLOSED``."""
        wrapped = self._wrapper.get_session(session) if self._wrapper is not None else None
        if wrapped is not None:
            wrapped.close_transport()
            return
        if session not in self._unclaimed_sessions:
            raise GlowcapError(_c.ERR_CLOSED, "the session handle was already released")
        self._discard_session(session)

    def claim_reference_exporter(self, reference) -> int | None:
        """Resolve and claim the exporter session named by one Host capability.
        A claimed handle no Session wraps yet joins the unclaimed set, so
        :meth:`adopt_session` can wrap it."""
        out = ctypes.c_void_p()
        _check(_driver.glowcap_driver_claim_reference_exporter(self._h, ctypes.byref(reference), ctypes.byref(out)))
        ptr = out.value
        if ptr and (self._wrapper is None or self._wrapper.get_session(ptr) is None):
            self._unclaimed_sessions.setdefault(ptr, (False, None))
        return ptr

    async def close_session(self, session: ctypes.c_void_p, options: _CloseOptions) -> None:
        """Close one loop-owned session through the FFI completion barrier."""
        aio = self._started_loop()
        key = session.value
        if key is None:
            return
        future = self._session_closes.get(key)
        created = future is None
        if future is None:
            future = aio.create_future()
            self._session_closes[key] = future
        try:
            _check(_driver.glowcap_driver_session_close(self._h, session, ctypes.byref(options)))
        except BaseException:
            if created:
                self._session_closes.pop(key, None)
                future.cancel()
            raise
        # A new deadline wakes the same driver that is already stepping
        # sibling closes. Cancelling a caller never cancels the shared work.
        self._signal_loop_activity()
        self._finish_session_close(key)
        if created and self._session_closes.get(key) is future:
            self._start_close_driver()
        await asyncio.shield(future)

    def _finish_session_close(self, session: int) -> None:
        future = self._session_closes.get(session)
        if future is None:
            return
        state = ctypes.c_uint32()
        rc = _driver.glowcap_driver_session_lifecycle_state(self._h, ctypes.c_void_p(session), ctypes.byref(state))
        try:
            if rc not in (_c.OK, _c.ERR_TIMEOUT):
                _check(rc)
            if not _lifecycle_closed(state.value):
                return
        except GlowcapError as failure:
            self._session_closes.pop(session, None)
            future.set_exception(failure)
            return
        self._session_closes.pop(session, None)
        if rc == _c.ERR_TIMEOUT:
            wrapped = self._wrapper.get_session(session) if self._wrapper is not None else None
            future.set_exception(
                GlowcapError(_c.ERR_TIMEOUT, "finish close exhausted its grace period")
                if wrapped is None
                else wrapped.record_missed_grace()
            )
        else:
            future.set_result(None)
