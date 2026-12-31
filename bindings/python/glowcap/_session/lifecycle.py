"""Session byte-pump and terminal-lifecycle ownership.

The public :class:`Session` owns the fields. This leaf owns every transition
from a live byte channel to one published terminal outcome. It has no
initializer or finalizer: construction belongs to the package root,
and explicit close remains the only release policy.
"""

from __future__ import annotations

import asyncio
import ctypes
from collections.abc import Awaitable
from typing import TYPE_CHECKING, Any, Self

from .. import _constants as _abi
from .. import _pump
from .._errors import (
    AbortDetail,
    GlowcapError,
    PartnerAbort,
    TerminalFailures,
    _check_host,
    _host_error,
    _retain_cleanup_failure,
)
from .._ffi_host import _host
from .._lifecycle import _UNSET, PendingWork, _close_options, _lifecycle_closed, _monotonic_ms
from .._trampoline import _inside_callback

if TYPE_CHECKING:
    from .._host import Host
    from .writer import Outbound


class _LifecycleMixin:
    """One close coordinator and the byte-pump operations it retires."""

    if TYPE_CHECKING:

        @property
        def raw(self) -> ctypes.c_void_p: ...

        host_dialed: bool
        _host: Host
        _transport: Any
        _ptr: ctypes.c_void_p | None
        _key: int
        _serve_task: asyncio.Task | None
        _closing: bool
        _released: bool
        _partner_abort: PartnerAbort | None
        _release_pending: bool
        _close_future: asyncio.Future[None] | None
        _wire_failure: BaseException | None
        _failure_ledger: TerminalFailures
        _terminal_task: asyncio.Task[None] | None
        _loop_close_tasks: set[asyncio.Task[None]]
        _close_request_signature: tuple[int, int, int] | None
        transport_reported: bool
        _transport_close_started: bool
        _close_deadline: asyncio.TimerHandle | None
        _close_expired: bool
        _close_join: asyncio.Timeout | None
        _close_task: asyncio.Task[None] | None
        _retirement: asyncio.Event
        _outbound: Outbound

    # ── The pump ────────────────────────────────────────────────────────────

    def serve(self) -> asyncio.Task:
        """Run the inbound loop as a background task, started once.

        A loop-backed session has no byte pump of its own: the driver loop
        reads, feeds, and drains, so its serve task only awaits closure. A
        session already released has nothing left to deliver, and its task
        reports how it closed.
        """
        self._host._assert_owner()
        if self._serve_task is None:
            transport = self._transport
            if getattr(transport, "_driver_loop", None) is not None:
                ptr = self._ptr
                if ptr is not None:
                    transport._driver_loop._serve_owned(ptr)
                self._serve_task = asyncio.get_running_loop().create_task(self._serve_driven())
            else:
                self._serve_task = asyncio.get_running_loop().create_task(_pump._serve_loop(self))
        return self._serve_task

    async def _serve_driven(self) -> None:
        await self._transport.wait_closed()
        self.raise_wire_failure()

    def _publish_retirement(self) -> None:
        retirement = getattr(self, "_retirement", None)
        if retirement is None:
            retirement = asyncio.Event()
            self._retirement = retirement
        retirement.set()
        self._host._own_session_retirement(self)

    async def closed(self) -> None:
        """Observe terminal session retirement without requesting close or
        starting inbound delivery.

        Independent and late observers share the terminal result. Cancelling
        an observer leaves the connection and its other observers live.
        ``serve`` remains the inbound loop.
        """
        self._host._assert_owner()
        if getattr(self, "_retirement", None) is None:
            self._retirement = asyncio.Event()
        await self._retirement.wait()
        # FFI retirement can arrive without an explicit close. Its transport
        # and worker outcome still belongs to the shared terminal coordinator.
        await self._await_terminal()

    def last_abort(self) -> AbortDetail | None:
        """The typed cause of the most recent local dispatch failure."""
        return _pump.last_abort(self)

    def partner_abort(self) -> PartnerAbort | None:
        """The partner's ``op:abort`` kind and diagnostic, or ``None`` when the
        partner sent none. It stays readable after the session closes."""
        ptr = self._ptr
        return self._partner_abort if ptr is None else _pump.read_partner_abort(ptr)

    async def flush_outbound(self) -> None:
        """Drain encoded frames to this session's transport, in order. The
        session's writer is the one caller. On a loop-backed session one loop
        step is the flush."""
        loop_ref = getattr(self._transport, "_driver_loop", None)
        try:
            if loop_ref is not None:
                loop_ref.step_now()
                return
            await _pump.flush_outbound(self)
        except BaseException as error:
            # The Host handed the frame over, and a failed or cancelled write
            # may have put only part of it on the stream. The session cannot
            # retry it, so its release settles every far vow.
            if not self._transport_close_started:
                if loop_ref is not None:
                    self.record_wire_failure(error)
                else:
                    _pump.report_transport_closed(self, _abi.TRANSPORT_WRITE_FAILED, error)
            self.close_transport()
            raise

    def record_wire_failure(self, error: BaseException) -> None:
        """Retain the exact first terminal failure. Pump-internal seam."""
        self._record_terminal_failure(error)
        if self._wire_failure is None:
            self._wire_failure = error

    def record_wire_consequence(self, error: BaseException) -> None:
        """Attach a teardown error to the failure that ended this session, or
        make it that failure when none came first. Pump-internal seam."""
        if self._wire_failure is None:
            self.record_wire_failure(error)
        else:
            _retain_cleanup_failure(self._wire_failure, error)

    def host_failure(self) -> BaseException:
        """The failure ``last_abort`` names, as an error. Pump-internal seam."""
        try:
            detail = self.last_abort()
        except BaseException as error:
            return error  # Not reading the Host's failure is one too.
        if detail is None:
            return GlowcapError(_abi.ERR_INTERNAL, "the Host named no failure for the session it ended")
        return GlowcapError(_abi.ERR_SESSION, f"{detail.error_name}: {detail.message}", detail)

    def _record_terminal_failure(self, error: BaseException) -> None:
        self._failure_ledger.record(error)
        self._host._track_session_retirement_failure(self, error)

    @property
    def terminal_failures(self) -> tuple[BaseException, ...]:
        """Terminal failures in observation order. The first is authoritative."""
        return self._failure_ledger.snapshot()

    @property
    def terminal_failure_count(self) -> int:
        """Observed terminal failures, including unretained overflow."""
        return self._failure_ledger.count

    def raise_wire_failure(self) -> None:
        if self._wire_failure is not None:
            raise self._wire_failure

    # ── One terminal coordinator ────────────────────────────────────────────

    async def _join_terminal_child(self, awaitable: Awaitable[None]) -> None:
        """Observe one coordinator-owned child without replacing the primary."""
        try:
            await awaitable
        except BaseException as error:
            self._record_terminal_failure(error)

    async def _join_before_deadline(self, awaitable: Awaitable[None]) -> None:
        """Observe one child that may wait on the partner, and cancel it once
        the close deadline has recorded its failure."""
        join = asyncio.timeout(0 if self._close_expired else None)
        self._close_join = join
        try:
            async with join:
                await awaitable
        except BaseException as error:
            if not (join.expired() and isinstance(error, TimeoutError)):
                self._record_terminal_failure(error)
        finally:
            self._close_join = None

    async def _drain_loop_close_requests(self) -> None:
        """Join every policy escalation admitted while close was in flight."""
        while self._loop_close_tasks:
            tasks = tuple(self._loop_close_tasks)
            self._loop_close_tasks.difference_update(tasks)
            for task in tasks:
                await self._join_terminal_child(task)

    async def _coordinate_terminal(self, result: Awaitable[None] | None = None) -> None:
        """Own FFI result, physical retirement, serve join, and publication.

        This task is retained by the Session. Callers shield this one task, so
        cancelling a waiter never abandons a transport coroutine or turns that
        caller cancellation into terminal evidence.
        """
        if self._wire_failure is not None:
            self._record_terminal_failure(self._wire_failure)
        if result is not None:
            await self._join_terminal_child(result)
        await self._drain_loop_close_requests()
        if not self._released and not self._release_pending:
            self.close_transport()
        wait_closed = getattr(self._transport, "wait_closed", None)
        if wait_closed is not None:
            await self._join_before_deadline(wait_closed())
        await self._join_before_deadline(self._outbound.exited())
        self._disarm_close_deadline()
        task = self._serve_task
        if task is not None and task is not asyncio.current_task():
            await asyncio.wait((task,))
            # Its cancellation is its canceller's, and no failure of the session.
            if not task.cancelled():
                await self._join_terminal_child(task)
        # A repeated loop-backed close may have escalated while the physical
        # transport or serve task was retiring. Join it before publication.
        await self._drain_loop_close_requests()
        if self._wire_failure is not None:
            self._record_terminal_failure(self._wire_failure)
        failures = self.terminal_failures
        if failures:
            raise failures[0]

    def _start_terminal_coordinator(self, result: Awaitable[None] | None = None) -> asyncio.Task[None]:
        task = self._terminal_task
        if task is None:
            task = asyncio.get_running_loop().create_task(self._coordinate_terminal(result))
            self._terminal_task = task
        elif result is not None:
            raise AssertionError("terminal result already has an owner")
        return task

    async def _await_terminal(self) -> None:
        task = self._terminal_task
        if task is None:
            task = self._start_terminal_coordinator()
        await asyncio.shield(task)

    def _request_loop_close(self, loop_ref, ptr, options) -> asyncio.Task[None]:
        """Start one loop request. The coordinator retains and observes it."""

        async def request() -> None:
            # The task runs after the turn that scheduled it, and the partner's
            # close can release the handle in between. A released handle is
            # freed, so it never reaches the FFI, and the coordinator joins
            # the outcome that release recorded. Nothing awaits between this
            # check and the call.
            if self._released or self._ptr is not ptr:
                return
            await loop_ref.close_session(ptr, options)

        task = asyncio.get_running_loop().create_task(request())
        if self._terminal_task is not None:
            self._loop_close_tasks.add(task)
        return task

    # ── Teardown ─────────────────────────────────────────────────────────────

    async def close(self, *, pending: PendingWork = PendingWork.CANCEL, grace_ms: object = _UNSET) -> None:
        """Close this session and join its one complete retirement outcome."""
        options = _close_options(pending, grace_ms)
        signature = (options.pending, options.grace_mode, options.grace_ms)
        self._host._assert_owner()
        terminal = self._terminal_task
        if terminal is not None:
            if (
                not terminal.done()
                and not self._released
                and not self._outbound.close_delivered
                and signature != getattr(self, "_close_request_signature", None)
            ):
                ptr = self.raw
                loop_ref = getattr(self._transport, "_driver_loop", None)
                if loop_ref is not None:
                    self._request_loop_close(loop_ref, ptr, options)
                    self._close_request_signature = signature
                else:
                    _check_host(_host.glowcap_host_session_close(ptr, ctypes.byref(options), _monotonic_ms()))
                    self._close_request_signature = signature
                    self._closing = True
                    self._host.signal_close_activity()
                    self._start_close_driver()
                    self._host.schedule_kick()
            await asyncio.shield(terminal)
            return

        # The core already ended this session, and its writer is closing the
        # transport after the final frames. Join that instead of asking the
        # core to close a session it retired.
        if self._outbound.close_delivered:
            await self._outbound.exited()
            self._start_terminal_coordinator()
            await self._await_terminal()
            return

        if self._released:
            self._start_terminal_coordinator()
            await self._await_terminal()
            return

        ptr = self.raw
        loop_ref = getattr(self._transport, "_driver_loop", None)
        if loop_ref is not None:
            result = self._request_loop_close(loop_ref, ptr, options)
            self._close_request_signature = signature
            self._start_terminal_coordinator(result)
        else:
            close_future = asyncio.get_running_loop().create_future()
            _check_host(_host.glowcap_host_session_close(ptr, ctypes.byref(options), _monotonic_ms()))
            self._closing = True
            self._host.signal_close_activity()
            self._close_future = close_future
            self._close_request_signature = signature
            self._start_close_driver()
            self._host.schedule_kick()
            self._start_terminal_coordinator(close_future)
        await self._await_terminal()

    def _start_close_driver(self) -> None:
        task = self._close_task
        if task is not None and not task.done():
            return
        task = asyncio.get_running_loop().create_task(self._drive_close())
        self._close_task = task

        def retire(finished: asyncio.Task[None]) -> None:
            if self._close_task is finished:
                self._close_task = None

        task.add_done_callback(retire)

    async def _drive_close(self) -> None:
        try:
            while not self._released:
                ptr = self._ptr
                if ptr is None:
                    break
                self._host.arm_close_activity()
                state = ctypes.c_uint32()
                rc = _host.glowcap_host_session_close_progress(ptr, _monotonic_ms(), ctypes.byref(state))
                if rc not in (_abi.OK, _abi.ERR_TIMEOUT):
                    _check_host(rc)
                _lifecycle_closed(state.value)
                await self._host.kick_actions()
                if not self._released:
                    await self._host.wait_close_wake()
        except BaseException as error:
            future = self._close_future
            if future is not None and not future.done():
                future.set_exception(error)
            # Output that a finish still owed is lost to this error, so the
            # error is recorded ahead of what the release reports.
            self.record_wire_failure(error)
            self.close_transport()

    def _finish_close(self, result: int) -> None:
        future = self._close_future
        if future is None or future.done():
            return
        if result == _abi.ERR_TIMEOUT:
            self.record_missed_grace()
        if self._wire_failure is not None:
            future.set_exception(self._wire_failure)
        elif result != _abi.OK:
            future.set_exception(GlowcapError(result, "session close failed"))
        else:
            future.set_result(None)

    def record_missed_grace(self) -> BaseException:
        """Make a finish that ran out of its grace the session's failure, unless
        one came first, and return the failure. Pump-internal seam."""
        if self._wire_failure is not None:
            return self._wire_failure
        missed = GlowcapError(_abi.ERR_TIMEOUT, "finish close exhausted its grace period")
        self.record_wire_failure(missed)
        return missed

    def _retain_partner_abort(self) -> None:
        """Keep the partner abort before a release frees the handle that holds
        it. A failed read fails no session and blocks no release, so the Host
        keeps it."""
        ptr = self._ptr
        if ptr is None:
            return
        try:
            self._partner_abort = _pump.read_partner_abort(ptr)
        except BaseException as error:
            self._host._record_callerless_failure("host.release", error)

    def _ffi_owner_did_release(self) -> None:
        """Commit wrapper retirement after the driver loop was released."""
        self._closing = True
        self._outbound.stop()
        self._released = True
        self._release_pending = False
        self._ptr = None
        self._publish_retirement()
        if not self._transport_close_started:
            self._transport_close_started = True
            try:
                self._transport.close()
            except BaseException as error:
                self.record_wire_failure(error)

    def arm_close_deadline(self) -> None:
        """Bound how long an ending session waits on its partner. Pump seam.

        The writer's last passes and the channel's own close both wait for the
        partner to read. A partner that stops reading would hold the session,
        its channel, and every close that joins them, so the wait ends at
        ``HOST_TRANSPORT_CLOSE_MS``. A loop-backed session has no
        byte channel here, and its driver keeps the same deadline."""
        if self._close_deadline is not None or getattr(self._transport, "_driver_loop", None) is not None:
            return
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            # A synchronous release runs no writer and joins no close here.
            return
        self._close_deadline = loop.call_later(_abi.HOST_TRANSPORT_CLOSE_MS / 1000, self._abort_unread_close)

    def bound_failed_drain(self) -> None:
        """A Host drain failed. A session the core ended cannot get its CLOSE
        until one succeeds, so its close deadline starts here. The end of the
        partner's stream already started it. Host seam."""
        if self._ptr is not None and _pump.core_ended(self):
            self.arm_close_deadline()

    def _disarm_close_deadline(self) -> None:
        deadline = self._close_deadline
        if deadline is not None:
            deadline.cancel()

    def _abort_unread_close(self) -> None:
        """The close passed its deadline, in the writer's last passes or in the
        channel's own close."""
        terminal = self._terminal_task
        if terminal is not None and terminal.done():
            return
        if self._transport_close_started:
            stalled = "the channel did not finish closing before its deadline"
        elif self._host.drain_failing:
            stalled = "the Host had no memory to run the session's last actions before its deadline"
        else:
            stalled = "the partner did not read the session's last frames before its deadline"
        expired = GlowcapError(_abi.ERR_TIMEOUT, stalled)
        if self._transport_close_started:
            self.record_wire_failure(expired)
        else:
            _pump.report_transport_closed(self, _abi.TRANSPORT_WRITE_FAILED, expired)
        abort = getattr(self._transport, "abort", None)
        if abort is not None:
            try:
                abort()
            except BaseException as error:
                self.record_wire_failure(error)
        self.close_transport()
        self._close_expired = True
        if self._close_join is not None:
            self._close_join.reschedule(asyncio.get_running_loop().time())
        self._outbound.cancel()

    def close_transport(self, *, after_flush: bool = False) -> None:
        """Retire this session's transport and FFI handle exactly once."""
        if self._host._schedule_cleanup(lambda: self.close_transport(after_flush=after_flush)):
            return
        self._host._assert_owner()
        self._closing = True
        self._outbound.stop()
        self.arm_close_deadline()
        if not self._transport_close_started:
            self._transport_close_started = True
            close = self._transport.close
            try:
                after_abort = getattr(self._transport, "_close_after_abort", None)
                if after_flush and after_abort is not None and self._ptr is not None and not self._released:
                    if _host.glowcap_host_session_pressure_abort_flushed(self._ptr) == 1:
                        close = after_abort
            except BaseException as error:
                self.record_wire_failure(error)
            try:
                close()
            except BaseException as error:
                self.record_wire_failure(error)
        if self._released or self._release_pending:
            return
        ptr = self._ptr
        loop_ref = getattr(self._transport, "_driver_loop", None)

        def commit_release(p=ptr):
            # A session's release fails only for good, so the wrapper retires
            # either way, and the failure is the Host's record.
            try:
                if loop_ref is None and not self.transport_reported:
                    _pump.report_transport_closed(self, _abi.TRANSPORT_ABANDONED)
                self._retain_partner_abort()
                if loop_ref is not None:
                    loop_ref._discard_session(p.value)
                else:
                    rc = _host.glowcap_host_session_release(p)
                    if rc != _abi.OK:
                        refusal = _host_error(_abi.release_result_code(rc))
                        self._host._record_callerless_failure("host.release", refusal)
            except BaseException as error:
                self._release_pending = False
                self.record_wire_failure(error)
                future = self._close_future
                if future is not None and not future.done():
                    future.set_exception(error)
                self._host.signal_close_activity()
                return
            self._released = True
            self._release_pending = False
            self._host.unregister_session(self._key)
            self._ptr = None
            self._publish_retirement()
            if not self._outbound.close_delivered:
                # No CLOSE can reach a released session, so a close still
                # waiting for one settles here, with the first failure if any.
                self._finish_close(_abi.ERR_CLOSED)
            self._host.signal_close_activity()
            self._host.schedule_kick()

        self._release_pending = True
        if _inside_callback():
            self._host.park_release(commit_release)
            # A turn's enclosing call drains after it. A trace observer can run
            # inside a call that does not, so this schedules a drain there.
            self._host.schedule_kick()
        else:
            commit_release()

    async def __aenter__(self) -> Self:
        return self

    async def __aexit__(self, *exc) -> None:
        await self.close()
