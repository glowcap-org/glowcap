"""Finalizers that run on a thread already inside the lock they take."""

from __future__ import annotations

import threading
from collections import deque
from unittest.mock import patch

import glowcap._driver.finalizer as _driver_finalizer
import glowcap._host.finalizer as _host_finalizer
from glowcap import FailureLayer, _gc
from glowcap import _constants as abi
from glowcap._deferred_releases import _DeferredReleases
from glowcap._failure import _RuntimeFailureQueue
from glowcap._gc import HostGc


class _QuietGcHandle:
    """A bound Host whose loop never drains, so parked releases stay readable."""

    released = False
    host_raw = None

    def kick(self) -> None:
        pass

    def schedule_drain(self) -> None:
        pass

    def abandon_vow(self, vow: int) -> None:
        pass


def run() -> None:
    """The collector runs a finalizer on whichever thread allocates, including
    one that holds the lock the finalizer takes."""
    _release_batch()
    _wake_once_per_batch()
    host_gc = HostGc()
    host_gc.bind(_QuietGcHandle())
    journal = _RuntimeFailureQueue(4)
    host_state = _host_finalizer._HostFinalizerState(1, None, 0)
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
    assert list(host_gc.pending) == [7] and list(host_gc.pending_vows) == [3], (host_gc.pending, host_gc.pending_vows)
    assert [event.operation for event in journal.claim()] == ["held"]
    # Neither state holds a real handle, so the test takes both in place of their release.
    held: list[object] = []
    _host_finalizer._deferred_finalizer_states.drain(held.append)
    _driver_finalizer._deferred_driver_finalizers.drain(held.append)
    assert held == [host_state, driver_state], held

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


def _release_batch() -> None:
    """A nested drain cannot claim an occurrence already in the outer pass."""
    gc = HostGc()
    gc.bind(_QuietGcHandle())
    gc.pending.extend([7, 7, 11])
    tried = []

    def release(_raw, ref, delta):
        tried.append((ref._obj.id, delta))
        if len(tried) == 1:
            gc._on_capability_dropped(13)
            gc.drain_gc()
            return abi.WOULD_BLOCK
        return abi.OK

    with patch.object(_gc._host, "glowcap_host_ref_release", release):
        assert gc.drain_gc()
        assert tried == [(7, 1), (7, 1), (11, 1)], tried
        assert list(gc.pending) == [13, 7], gc.pending
        assert not gc.drain_gc()
        assert tried[3:] == [(13, 1), (7, 1)], tried
        assert not gc.pending


def _wake_once_per_batch() -> None:
    callbacks = deque()

    class LoopHost:
        def __init__(self):
            self.gc = HostGc()
            _gc.bind_host(self.gc, self)
            self.ready = False

        def schedule_on_loop(self, run):
            if not self.ready:
                return False
            callbacks.append(run)
            return True

        def drain_gc(self):
            self.gc.pending.clear()
            self.gc._on_capability_dropped(42)

    host = LoopHost()
    host.gc._on_capability_dropped(1)
    assert not callbacks
    host.ready = True
    for token in range(2, 102):
        host.gc._on_capability_dropped(token)
    assert len(callbacks) == 1 and len(host.gc.pending) == 101
    callbacks.popleft()()
    assert len(callbacks) == 1 and list(host.gc.pending) == [42]
