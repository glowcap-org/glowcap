"""Internal driver-loop lifecycle owner."""

from __future__ import annotations

import asyncio
import ctypes
from typing import TYPE_CHECKING, TypeVar

from .. import _constants as _c
from .._errors import GlowcapError
from .._ffi_driver import _driver
from .._lifecycle import PendingWork, _close_options, _lifecycle_closed
from .errors import _check, _driver_error
from .listeners import _ACCEPTS_CLOSED
from .state import DriverLoopMixinBase

if TYPE_CHECKING:
    from .._ffi_host import _CloseOptions


_T = TypeVar("_T")


def _reject_waiters(waiters: dict[int, asyncio.Future[_T]], failure: GlowcapError) -> None:
    for future in waiters.values():
        if not future.done():
            future.set_exception(failure)
    waiters.clear()


class _LifecycleMixin(DriverLoopMixinBase):
    _closing: bool
    _close_task: asyncio.Task[None] | None
    _close_error: BaseException | None
    _progress_timer: asyncio.TimerHandle | None

    def _record_terminal_failure(self, error: BaseException) -> None:
        self._failure_ledger.record(error)

    def _retire_wrapper(self) -> None:
        """Retire the adopted Host and claim its session cleanup outcomes."""
        wrapper = self._wrapper
        if wrapper is None:
            return
        wrapper._driver_did_release()
        for error in wrapper.terminal_failures:
            self._record_terminal_failure(error)

    def _release_ffi(self, operation: str):
        """The loop's one consuming release. It frees every session handle
        the wrappers still hold, so each one keeps its partner abort first."""
        self._release_attempted = True
        if self._wrapper is not None:
            self._wrapper._retain_partner_aborts()
        outcome = self._release_owner.release(operation, self._retire_ffi_release)
        # A refusal has already transferred the live handle to the retry queue.
        self._finalizer.detach()
        return outcome

    def _retire_ffi_release(self, release_error: BaseException | None) -> None:
        """Commit wrapper ownership after a consuming driver release."""
        self._released = True
        if release_error is not None:
            self._record_terminal_failure(release_error)
        try:
            self._retire_wrapper()
        except BaseException as wrapper_error:
            self._record_terminal_failure(wrapper_error)

    @property
    def terminal_failures(self) -> tuple[BaseException, ...]:
        """Loop-owned terminal failures in observation order."""
        return self._failure_ledger.snapshot()

    @property
    def terminal_failure_count(self) -> int:
        """Observed terminal failures, including unretained overflow."""
        return self._failure_ledger.count

    def _discard_session(self, handle: int) -> None:
        """Release a session handle, once. A release that fails is one record on
        the Host's failure list and nobody's exception. A handle the driver kept
        stays in the unclaimed set, and the loop's own release frees it."""
        if self._released:
            return
        rc = _driver.glowcap_driver_session_release(self._h, ctypes.c_void_p(handle))
        failure = None if rc == _c.OK else _driver_error(_c.release_result_code(rc))
        if _c.release_result_consumed(rc):
            self._unclaimed_sessions.pop(handle, None)
            pending = self._session_closes.pop(handle, None)
            if pending is not None and not pending.done():
                pending.set_exception(GlowcapError(_c.ERR_CLOSED, "session released during close"))
        else:
            self._unclaimed_sessions.setdefault(handle, (False, None))
        if failure is not None:
            self.wrapper_host()._record_callerless_failure("host.release", failure)
        # The final application-owned release is what lets a retiring loop
        # reach CLOSED; wake any parked close driver to re-read progress.
        self._signal_loop_activity()

    def request_close(self) -> None:
        """Retire this loop after its application-owned sessions close.

        The driver seals admission and owns the final-session transition.
        This binding only starts the task that drives the FFI barrier.
        """
        if self._released or self._closing:
            return
        self._park_on_running_loop()
        _check(_driver.glowcap_driver_retire(self._h))
        # Retire changes what a step can conclude while a close driver may
        # already be parked; wake it so it re-reads progress.
        self._signal_loop_activity()
        self._closing = True
        self._start_close_driver()

    def close(self, options: _CloseOptions | None = None) -> None:
        """Begin or escalate the core-owned FFI close barrier."""
        if self._released:
            return
        if options is None:
            options = _close_options(PendingWork.CANCEL)
        if not self._closing:
            self._park_on_running_loop()
        _check(_driver.glowcap_driver_close(self._h, ctypes.byref(options)))
        # The close call escalates pending-work policy and may install a new
        # finite deadline while a close driver is already parked without a
        # timer; wake it so it re-reads the wait budget.
        self._signal_loop_activity()
        self._closing = True
        self._start_close_driver()

    def _start_close_driver(self) -> None:
        if self._close_task is not None and not self._close_task.done():
            return
        if self._aio is None:
            # No event loop runs on this thread, so the close driver may park
            # inside the FFI step.
            asyncio.run(self._drive_close())
            return
        self._close_task = self._aio.create_task(self._drive_close())

    def _park_on_running_loop(self) -> None:
        """Arm readiness on the caller's event loop before a close verb.

        A close driver started from a coroutine runs on that event loop. A
        loop that never called ``start()`` would park it inside the FFI step
        and hold the event loop for the whole wait. The driver refuses the
        readiness descriptor once closing begins, so this runs first.
        """
        if self._aio is not None:
            return
        try:
            asyncio.get_running_loop()
        except RuntimeError:
            return
        self.start()

    def _arm_loop_activity(self) -> None:
        """Arm the shared loop-activity waiter. A close driver arms before it
        steps (the lost-wakeup discipline): progress landing after the arm
        sets the event and wakes :meth:`_wait_step_wake`, and progress landing
        before it is visible to the lifecycle read that follows."""
        self._loop_activity.clear()

    def _signal_loop_activity(self) -> None:
        """Wake every parked close driver. Called after any path that steps
        the loop or drains its events ran work, and after a close verb that
        may install a new deadline. Over-signaling is harmless because the
        drivers re-check progress. A missed source is a hang."""
        self._loop_activity.set()

    def _step_wait_ms(self) -> int:
        """The longest a close driver may park before stepping again:
        milliseconds until the nearest pending-work deadline, clamped at zero,
        or -1 when no finite deadline is pending and readiness alone advances
        the loop."""
        if self._released:
            return 0
        out = self._step_wait_out
        _check(_driver.glowcap_driver_step_wait_ms(self._h, ctypes.byref(out)))
        return out.value

    async def _wait_step_wake(self) -> None:
        """Park a close driver until loop activity or the nearest pending-work
        deadline. A grace expiry takes effect only inside a step, so the
        deadline half of this wait is what turns an expired grace into the
        escalating step. The caller armed the activity event before its
        progress read."""
        wait_ms = self._step_wait_ms()
        if self._aio is None:
            # No readiness reader is armed, so this driver is the loop's only
            # pump: park inside the FFI step, which itself wakes on
            # readiness and honors the deadline bound.
            self.step(wait_ms)
            return
        if wait_ms < 0:
            # With no finite deadline pending, readiness wakes the armed
            # reader, whose step signals activity.
            await self._loop_activity.wait()
            return
        try:
            await asyncio.wait_for(self._loop_activity.wait(), wait_ms / 1_000)
        except TimeoutError:
            pass

    async def _drive_close(self) -> None:
        try:
            state = ctypes.c_uint32()
            while not self._released and (self._closing or self._session_closes):
                # Arm before stepping. Every close on this loop shares one
                # readiness source and one nearest deadline.
                self._arm_loop_activity()
                self.step_now()
                if self._closing:
                    self._dispatch_events()
                # SESSION_CLOSED can retire handles inside the step. Snapshot
                # only survivors, since completing a waiter removes its entry.
                for session in tuple(self._session_closes):
                    self._finish_session_close(session)
                if self._closing:
                    rc = _driver.glowcap_driver_lifecycle_state(self._h, ctypes.byref(state))
                    if rc not in (_c.OK, _c.ERR_TIMEOUT):
                        _check(rc)
                    if _lifecycle_closed(state.value):
                        self._finish_close(rc)
                        return
                elif not self._session_closes:
                    return
                await self._wait_step_wake()
        except BaseException as error:
            self._fail_background(error)
        finally:
            self._close_task = None

    def _stop_progress(self) -> None:
        if self._aio is not None and self._fd is not None:
            self._aio.remove_reader(self._fd)
        if self._progress_timer is not None:
            self._progress_timer.cancel()
            self._progress_timer = None

    def _finish_waiters(self, failure: GlowcapError | None = None) -> None:
        # A normal loop close completes pending listener stops. No other
        # outstanding operation can receive another event after retirement.
        closed = failure if failure is not None else GlowcapError(_c.ERR_CLOSED, "the driver loop is closed")
        _reject_waiters(self._pending_dials, closed)
        _reject_waiters(self._listener_waiters, closed)
        _reject_waiters(self._completions, closed)
        _reject_waiters(self._session_closes, closed)
        if failure is None:
            for future in self._listener_close_waiters.values():
                if not future.done():
                    future.set_result(None)
            self._listener_close_waiters.clear()
        else:
            _reject_waiters(self._listener_close_waiters, failure)
        self._closing_listeners.clear()
        for owner in self._listeners.values():
            if failure is None:
                owner._closed = True
            else:
                owner._mark_failed(failure)
        for accepts in self._accepts.values():
            accepts.put_nowait(_ACCEPTS_CLOSED if failure is None else failure)
        self._listeners.clear()
        self._accepts.clear()
        self._unclaimed_sessions.clear()

    def _finish_close(self, close_code: int) -> None:
        self._stop_progress()
        try:
            release_attempt = self._release_ffi("driver-loop.close.release")
            self._finish_waiters()
            # FFI release is the transfer's terminal boundary. Retire
            # wrapper-owned callbacks and its Context borrow only after every
            # FFI allocation has reached that allocator's free, then claim
            # physical session cleanup at this loop's close barrier.
            if release_attempt.error is not None:
                error = release_attempt.error
                if not release_attempt.consumed:
                    self._record_terminal_failure(error)
                self._close_error = error
        finally:
            if close_code == _c.ERR_TIMEOUT:
                # The grace expired first, so it leads and the release's own
                # failure follows it as the cause.
                timed_out = GlowcapError(_c.ERR_TIMEOUT, "finish close exhausted its grace period")
                timed_out.__cause__ = self._close_error
                self._close_error = timed_out
            self._closed_event.set()

    async def wait_closed(self) -> None:
        """Wait until driver loop and resident ownership have been released."""
        await self._closed_event.wait()
        wrapper = self._wrapper
        if wrapper is not None:
            await wrapper._join_session_retirements()
            for error in wrapper.terminal_failures:
                self._record_terminal_failure(error)
        if self._close_error is not None:
            raise self._close_error
        self._failure_ledger.raise_first()
