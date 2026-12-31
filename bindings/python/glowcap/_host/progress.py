"""Internal Host action-drain progress."""

from __future__ import annotations

import asyncio
import ctypes
import functools
from collections.abc import Callable, Coroutine
from typing import TYPE_CHECKING, Any

from .. import _constants as _abi
from .._action import _Handlers, _park_actions, _run_action
from .._errors import GlowcapError, _check_host
from .._ffi_host import _host
from .._lifecycle import _monotonic_ms
from .._trampoline import _inside_callback, _inside_turn
from .finalizer import _drain_deferred_finalizer_states, _parked_releases
from .state import HostMixinBase, MemoryTimer

if TYPE_CHECKING:
    from .._session import Session
    from .state import RetiringSession


async def _next_loop_turn() -> None:
    loop = asyncio.get_running_loop()
    resumed = loop.create_future()

    def resume() -> None:
        if not resumed.done():
            resumed.set_result(None)

    loop.call_soon(resume)
    await resumed


class _ProgressMixin(HostMixinBase):
    def _init_progress(self) -> None:
        # The scheduled drain that has not started, which later kicks share.
        self._waiting_drain: asyncio.Task[None] | None = None
        # The Host's own deadline is independent of the retry tick. A FLUSH
        # can wake one writer without resuming a failed drain.
        self._drain_failing = False
        self._drain_paused = False
        self._memory_timer: MemoryTimer | None = None
        self._memory_wait_ms = ctypes.c_int64()
        self._retry_timer: asyncio.TimerHandle | None = None
        self._retry_ticks = 0
        self._waiting_writers: set[asyncio.Future[None]] = set()

    @functools.cached_property
    def action_handlers(self) -> _Handlers:
        """The one executor for this Host's popped actions."""
        return _Handlers(self)

    def vow_minted(self, vow: int, *, track_gc: bool = False) -> None:
        """Record a freshly minted vow so the drain can route its completion.
        Runs in the same synchronous block as the minting FFI call, so no drain
        can pop the completion first. Binding-internal."""
        self._vows.minted(vow, track_gc=track_gc)

    def await_vow(self, vow: int) -> asyncio.Future:
        """A future for the vow's eventual outcome: the fulfilled wire value,
        or an exception: :class:`VowBroken` for a partner break, the typed
        ``ERR_CLOSED`` :class:`GlowcapError` when the settle was the
        disconnect's own break. Settles immediately from the recorded state
        when the outcome already landed. Binding-internal."""
        return self._vows.await_vow(vow)

    def settle_vow(self, vow: int, ok: bool, payload) -> None:
        self._vows.settle(vow, ok, payload)

    def abandon_vow(self, vow: int) -> None:
        """Retire completion state for a public vow no Python handle owns."""
        self._vows.abandon(vow)

    def get_session(self, ptr: int) -> Session | None:
        """Look up a live session by session address. Binding-internal: the
        action drain's FLUSH/CLOSE arms route through it."""
        return self._sessions.get(ptr)

    def park_release(self, release: Callable[[], None]) -> None:
        """Park a C release the host refuses inside a callback. The
        next drain, the head of :meth:`kick_actions`, or the feed's unwind,
        runs it where it is legal. The parked list is thread-local (see
        ``_parked_releases``), so independent Host threads cannot drain one
        another's callback-time releases. Binding-internal."""
        _parked_releases().append(release)

    def drain_parked_releases(self) -> None:
        """Run every parked release, always outside a callback frame where the
        C tier accepts them. Called at the head of :meth:`kick_actions` and
        right after a feed returns. Binding-internal."""
        if _inside_callback():
            return
        releases = _parked_releases()
        ran_any = bool(releases)
        while releases:
            releases.popleft()()
        _drain_deferred_finalizer_states()
        # A parked release retires an FFI session or Host handle, which is
        # close-relevant state; wake any parked close driver to re-check.
        if ran_any:
            self.signal_close_activity()

    def schedule_kick(self) -> None:
        """Kick the action drain from a synchronous verb: schedule it as its
        own task, retained until done. A drain that has not started yet covers
        every kick before it, so a burst shares one. Binding-internal. On a
        loop-adopted host the driver loop is the one drain, so the kick becomes
        a scheduled loop step."""
        if self._driver_loop is not None:
            self._driver_loop.schedule_step()
            return
        if _inside_turn() or not self._raw:
            return
        if self._schedule_cleanup(self.schedule_kick):
            return
        self._assert_owner()
        waiting = self._waiting_drain
        if waiting is not None and not waiting.done():
            return
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            # No running loop (a sync teardown path); the next verb drains.
            return
        self._waiting_drain = loop.create_task(self._run_waiting_drain())
        self._own_action_drain(self._waiting_drain)

    async def _run_waiting_drain(self) -> None:
        # Work queued once this drain runs may land behind its last look at
        # the queue, so a kick from here on schedules another.
        self._waiting_drain = None
        await self.kick_actions()

    def _own_action_drain(self, task: asyncio.Task) -> None:
        """Retain a detached action drain and consume its terminal result."""
        self._action_drains.add(task)

        def done(finished: asyncio.Task) -> None:
            self._action_drains.discard(finished)
            if finished.cancelled():
                return
            error = finished.exception()
            if error is not None:
                self._record_callerless_failure("host.action", error)
                self.signal_close_activity()

        task.add_done_callback(done)

    def _own_session_writer(self, task: asyncio.Task) -> None:
        """Keep a session's running writer under Host release."""
        self._session_writers.add(task)

        def done(finished: asyncio.Task) -> None:
            self._session_writers.discard(finished)
            if finished.cancelled():
                return
            error = finished.exception()
            if error is not None:
                self._record_terminal_failure(error)
                self.signal_close_activity()

        task.add_done_callback(done)

    async def _join_session_writers(self) -> None:
        # Writers finish the CLOSE passes Host release queued, and each frame
        # they take schedules a drain, so join both until neither has work.
        while True:
            pending = tuple(self._session_writers)
            if not pending:
                return
            await asyncio.gather(*pending, return_exceptions=True)
            self._session_writers.difference_update(pending)
            await self._join_action_drains()

    def _own_session_retirement(self, session: RetiringSession) -> None:
        """Retain physical retirement after the native routing entry is gone."""
        self._session_retirements.add(session)
        try:
            asyncio.get_running_loop()
        except RuntimeError:
            # Synchronous release still registers the barrier. A later Host
            # close on the owner loop starts and joins its async coordinator.
            return
        task = session._start_terminal_coordinator()

        def done(finished: asyncio.Task[None]) -> None:
            if not finished.cancelled():
                finished.exception()
            self._session_retired(session)

        task.add_done_callback(done)

    def _session_retired(self, session: RetiringSession) -> None:
        """Give a retired session's failures their owner once. No caller holds a
        session the Host dialed for itself, so the first is its DIAL action's."""
        if session not in self._session_retirements:
            return
        self._session_retirements.discard(session)
        failures = session.terminal_failures
        if session.host_dialed:
            if failures:
                self._record_callerless_failure("host.action", failures[0])
            return
        for error in failures:
            self._track_session_retirement_failure(session, error)

    async def _join_session_retirements(self) -> None:
        """Join each Session's shared outcome without cancelling its effects."""
        while self._session_retirements:
            pending = tuple(self._session_retirements)
            await asyncio.gather(*(session._await_terminal() for session in pending), return_exceptions=True)
            for session in pending:
                self._session_retired(session)

    async def _join_action_drains(self) -> None:
        current = asyncio.current_task()
        while True:
            pending = tuple(task for task in self._action_drains if task is not current)
            if not pending:
                return
            await asyncio.gather(*pending, return_exceptions=True)
            # A completed task's add_done_callback is only scheduled. Retire
            # the snapshot synchronously here so this loop cannot immediately
            # gather the same done tasks again and starve those callbacks.
            self._action_drains.difference_update(pending)

    def start_dial_task(self, ticket: int, route_index: int, run: Callable[[], Coroutine[Any, Any, None]]) -> None:
        """Retain a popped DIAL independently of the drain that discovered it."""
        if not self._raw:
            return
        self._assert_owner()
        task = asyncio.get_running_loop().create_task(run())
        key = (ticket, route_index)
        self._dial_tasks[key] = task

        def done(finished: asyncio.Task) -> None:
            if self._dial_tasks.get(key) is finished:
                self._dial_tasks.pop(key, None)
            # A connector's failure is the route's, and its report carries it. An
            # Exception gets here only when the Host refused that report.
            error = None if finished.cancelled() else finished.exception()
            if isinstance(error, Exception):
                self._record_callerless_failure("host.action", error)
            if self._raw:
                self.schedule_kick()

        task.add_done_callback(done)

    def dial_cancel_requested(self, ticket: int, route_index: int) -> bool:
        return (ticket, route_index) in self._cancelling_dials

    def start_dial_cancellation(self, ticket: int, route_index: int) -> None:
        """Join cancellation outside the handshake drain that discovered it."""
        task = asyncio.get_running_loop().create_task(self.cancel_dial_task(ticket, route_index))
        self._own_action_drain(task)

    async def cancel_dial_task(self, ticket: int, route_index: int) -> None:
        """Interrupt and join one core-selected DIAL, then acknowledge retirement."""
        key = (ticket, route_index)
        self._cancelling_dials.add(key)
        try:
            task = self._dial_tasks.get(key)
            if task is not None:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
            if self._raw:
                _check_host(_host.glowcap_host_dial_cancelled(self._raw, ticket, route_index))
                # Retiring a pending dial is close-relevant pending work.
                self.signal_close_activity()
        finally:
            self._cancelling_dials.discard(key)

    @property
    def drain_failing(self) -> bool:
        """Whether the last action drain failed. Binding-internal."""
        return self._drain_failing

    def _drain_ended(self, failure: GlowcapError | None) -> None:
        """Apply the retry rule ``glowcap_host_next_action`` states. A failed
        drain is the Host's failure and loses no action, so the Host records a
        run of failures once and makes one try every ``HOST_MEMORY_RETRY_MS``
        while it lives. Every other kick waits for that try. Only a failed drain
        comes here, never a refused release."""
        if failure is None:
            if self._drain_failing:
                self._drain_failing = False
                self.signal_close_activity()
            return
        if not self._drain_failing:
            self._drain_failing = True
            self._record_callerless_failure("host.drain", failure)
        self._drain_paused = self._arm_retry_timer()
        if self._drain_paused:
            for session in tuple(self._sessions.values()):
                session.bound_failed_drain()

    def _cancel_memory_timer(self) -> None:
        if self._memory_timer is not None:
            self._memory_timer.handle.cancel()
            self._memory_timer = None

    def _memory_due(self) -> None:
        self._memory_timer = None
        self._measure_memory_wait()

    def _measure_memory_wait(self, *, draining: bool = False) -> None:
        """After a drain or a refused buffer give the Host its clock. The
        deadline can require a drain before the next I/O retry, without
        waking any caller waiting for that retry."""
        loop = self._loop
        if not self._raw or self._driver_loop is not None or loop is None:
            return
        # This synchronous call cannot suspend. Copy out the delay before
        # scheduling any other work on the Host.
        now = _monotonic_ms()
        try:
            _check_host(_host.glowcap_host_memory_progress(self._raw, now, self._memory_wait_ms))
            wait_ms = self._memory_wait_ms.value
        except GlowcapError as error:
            self._record_callerless_failure("host.memory", error)
            return
        if wait_ms <= 0:
            self._cancel_memory_timer()
            if wait_ms == 0 and not draining and not self._drain_paused:
                self.schedule_kick()
            return
        due = now + wait_ms
        if self._memory_timer is not None and self._memory_timer.due_ms == due:
            return
        self._cancel_memory_timer()
        delay = max(0, due - _monotonic_ms())
        timer = loop.call_later(delay / 1000, self._memory_due)
        self._memory_timer = MemoryTimer(due, timer)

    def _arm_retry_timer(self) -> bool:
        """Start the one timer for whatever waits on memory or room, unless it
        runs. False without a running loop, where the next verb or loop step
        tries again."""
        if self._retry_timer is None:
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                return False
            self._retry_timer = loop.call_later(_abi.HOST_MEMORY_RETRY_MS / 1000, self._retry_waiting)
        return True

    def _retry_waiting(self) -> None:
        """Try whatever the Host had no memory or room for again. No part waits
        for another."""
        self._retry_timer = None
        self._drain_paused = False
        self._wake_retries()
        self.drain_gc()
        if self._drain_failing:
            self.schedule_kick()

    def _wake_retries(self) -> None:
        self._retry_ticks += 1
        self._drain_progress.set()
        for wake in self._waiting_writers:
            if not wake.done():
                wake.set_result(None)

    async def wait_for_take(self, wake: asyncio.Future[None]) -> None:
        """The writer may also settle its own wait on FLUSH, CLOSE or stop."""
        self._arm_retry_timer()
        self._waiting_writers.add(wake)
        try:
            # An eager drain can deliver FLUSH inside the clock call.
            # Both the writer and the retry timer must already be armed.
            self._measure_memory_wait()
            await wake
        finally:
            self._waiting_writers.discard(wake)

    async def wait_for_retry(self, over: Callable[[], bool]) -> None:
        """Wait for the one timer's next tick, or until ``over``, which a release
        or a delivered CLOSE can change. Binding-internal."""
        self._arm_retry_timer()
        ticks = self._retry_ticks
        while self._retry_ticks == ticks and not over():
            self._drain_progress.clear()
            await self._drain_progress.wait()

    def drain_gc(self) -> None:
        """Make the releases that finalizers parked, ahead of a verb or a loop
        step. A refusal is never the caller's failure, and one that clears with
        time holds nothing else back. The Host refuses a vow's release inside a
        callback, so there they wait. Binding-internal."""
        if not _inside_callback() and self._gc.drain_gc():
            self._arm_retry_timer()

    def _retire_retry_timer(self) -> None:
        """End the retries with the Host. Binding-internal."""
        self._cancel_memory_timer()
        if self._retry_timer is not None:
            self._retry_timer.cancel()
            self._retry_timer = None
        self._drain_failing = self._drain_paused = False
        self._wake_retries()

    async def drain_for(self, session: Session) -> None:
        """Drain until no action waits, for a session that cannot go on before
        that. A failing drain holds it until a retry succeeds or the session is
        released, which its close deadline bounds once it is ending.
        Binding-internal."""
        while True:
            await self.kick_actions()
            if not self._drain_failing or session.released:
                return
            self._drain_progress.clear()
            await self._drain_progress.wait()

    async def kick_actions(self) -> None:
        """Run the shared C action drain, then honor each parked arm. Reentrant
        by necessity: the DIAL arm's dial executor establishes a whole new
        connection *inside* an action, and that establish must itself drain
        (its start-session FLUSH): a single-flighted drain would await its own
        completion there. Arms are parked under ``glowcap_host_pump_drain``
        (sync hooks only) and awaited after the C loop returns, so overlapping
        kickers never await inside the C callback. Re-parks until empty: a
        NEED_GIFT_ID's ``provide_gift_id`` can queue FLUSH legs after the C
        drain returns (same as Racket's ``drain-host-actions!``). A no-op
        inside a hosted turn: the host refuses the driving verbs there, and
        everything the turn enqueued pumps when the enclosing feed unwinds
        into this same drain. A failed drain raises nothing here: see
        :meth:`_drain_ended`. Binding-internal."""
        task = asyncio.current_task()
        admitted_task = task if task is not None and task not in self._action_drains else None
        if admitted_task is not None:
            self._action_drains.add(admitted_task)
        try:
            if self._driver_loop is not None:
                # The driver loop is the drain; one step flushes what a verb
                # queued.
                self._driver_loop.step_now()
                return
            if _inside_turn():
                return
            self._assert_owner()
            # Parked closes run first: before the raw-handle check, because a
            # mid-turn Host.close cleared `_raw` while parking the actual free.
            self.drain_parked_releases()
            if not self._raw:
                return
            while True:
                if not self._raw:
                    return
                if self._drain_paused:
                    self._measure_memory_wait()
                    return
                self.drain_gc()
                # The FFI drain resumes queued Host work before its first
                # external action and may synchronously invoke a behavior.
                parked, yielded, drain_failure = _park_actions(self)
                self._drain_ended(drain_failure)
                if not parked and not yielded:
                    self._measure_memory_wait()
                    return
                for action in parked:
                    # One failing action must not strand the rest of the drain:
                    # work behind it can belong to another live session.
                    try:
                        await _run_action(self, action)
                    except Exception as error:
                        self._record_callerless_failure("host.action", error)
                # A drained batch may have advanced close-relevant state
                # (FLUSH, CLOSE, SETTLE, dial retirement); wake any parked
                # close driver. Signaling only when work ran keeps a close
                # driver's own no-op kicks from waking the waiter it just
                # armed.
                if parked:
                    self.signal_close_activity()
                if yielded:
                    # Start the writer interval even if the next batch is full.
                    self._measure_memory_wait(draining=True)
                    await _next_loop_turn()
        finally:
            if admitted_task is not None:
                self._action_drains.discard(admitted_task)
