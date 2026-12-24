"""Finalizers that run on a thread already inside the lock they take."""

from __future__ import annotations

import threading
from collections import deque

import glowcap._driver.finalizer as _driver_finalizer
import glowcap._host.finalizer as _host_finalizer
from glowcap import FailureLayer
from glowcap._deferred_releases import _DeferredReleases
from glowcap._failure import _RuntimeFailureQueue
from glowcap._gc import HostGc


class _QuietGcHandle:
    """A bound Host whose loop never drains, so parked releases stay readable."""

    released = False
    host_raw = None

    def kick(self) -> None:
        pass

    def schedule_drain(self, run) -> None:
        pass

    def abandon_vow(self, vow: int) -> None:
        pass


def run() -> None:
    """The collector runs a finalizer on whichever thread allocates, including
    one that holds the lock the finalizer takes."""
    host_gc = HostGc()
    host_gc.bind(_QuietGcHandle())
    journal = _RuntimeFailureQueue(4)
    host_state = _host_finalizer._HostFinalizerState(1, {}, [], {}, None, 0)
    driver_state = _driver_finalizer._DriverFinalizerState(1)

    def finalize_under_each_lock() -> None:
        with host_gc._lock:
            host_gc._on_capability_dropped(7)
            host_gc.park_vow(3)
        with journal._lock:
            journal.record(FailureLayer.BINDING, "held", RuntimeError("held"))
        with _host_finalizer._deferred_finalizer_states._lock:
            _host_finalizer._defer_finalizer_state(host_state)
        with _driver_finalizer._deferred_driver_finalizers._lock:
            _driver_finalizer._defer_live_driver_release(driver_state, "test.release", lambda error: None)

    worker = threading.Thread(target=finalize_under_each_lock, daemon=True)
    worker.start()
    worker.join(2)
    assert not worker.is_alive(), "a finalizer waited on a lock its own thread holds"
    assert host_gc.pending == [7] and host_gc.pending_vows == [3], (host_gc.pending, host_gc.pending_vows)
    assert [event.operation for event in journal.claim()] == ["held"]
    assert _host_finalizer._pending_finalizer_retry_count() == 1
    assert _driver_finalizer._pending_driver_finalizer_retry_count() == 1
    # Neither state holds a real handle, so clearing them makes the drain a queue removal.
    host_state.raw = None
    driver_state.handle = None
    _host_finalizer._drain_deferred_finalizer_states()
    assert _host_finalizer._pending_finalizer_retry_count() == 0
    assert _driver_finalizer._pending_driver_finalizer_retry_count() == 0

    # A failure recorded while the journal is being claimed belongs to the next claim.
    claimed = _RuntimeFailureQueue(1)
    claimed.record(FailureLayer.BINDING, "kept", RuntimeError("kept"))
    late = iter(["late"])

    class FinalizingEvents(deque):
        def __iter__(self):
            for operation in late:
                claimed.record(FailureLayer.BINDING, operation, RuntimeError(operation))
            return super().__iter__()

    claimed._events = FinalizingEvents(claimed._events, maxlen=1)
    assert [event.operation for event in claimed.claim()] == ["kept"]
    (after,) = claimed.claim()
    assert (after.operation, after.sequence, after.dropped_before) == ("late", 2, 0), after

    # A failure recorded while another is being admitted queues behind it.
    one_slot = _RuntimeFailureQueue(1)
    one_slot.record(FailureLayer.BINDING, "evicted", RuntimeError("evicted"))
    admit = one_slot._admit
    nested = iter(["nested"])

    def admit_then_finalize(*arrival) -> None:
        for operation in nested:
            one_slot.record(FailureLayer.BINDING, operation, RuntimeError(operation))
        admit(*arrival)

    one_slot._admit = admit_then_finalize
    one_slot.record(FailureLayer.BINDING, "outer", RuntimeError("outer"))
    (last,) = one_slot.claim()
    assert (last.operation, last.sequence, last.dropped_before) == ("nested", 3, 2), last

    # An interrupt between two retried releases leaves the rest held, and a
    # state refused again waits for the next drain.
    held: _DeferredReleases[str] = _DeferredReleases()
    for name in ("first", "second", "third"):
        held.add(name)

    def interrupted(name: str) -> None:
        if name == "second":
            raise KeyboardInterrupt

    try:
        held.drain(interrupted)
    except KeyboardInterrupt:
        pass
    assert len(held) == 1

    retried = []

    def refused_again(name: str) -> None:
        retried.append(name)
        held.add(name)

    held.drain(refused_again)
    assert (retried, len(held)) == (["third"], 1), retried
