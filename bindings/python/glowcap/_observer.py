"""Observation tickets and freshness over the shared Host ABI."""

import ctypes
from enum import IntEnum
from threading import Lock

from . import _constants_gen as abi
from ._ffi_host import _host


class ObservationState(IntEnum):
    WAITING = abi.OBSERVER_WAITING
    CURRENT = abi.OBSERVER_CURRENT
    STALE = abi.OBSERVER_STALE
    UNAVAILABLE = abi.OBSERVER_UNAVAILABLE
    CLOSED = abi.OBSERVER_CLOSED


def _u64(value: int) -> int:
    if type(value) is not int or not 0 <= value < 1 << 64:
        raise ValueError("expected an unsigned 64-bit integer")
    return value


class Observer:
    """Start before reading and finish with evidence from that source.
    Use the same monotonic units for begin and state.
    """

    def __init__(self) -> None:
        self._bytes = ctypes.create_string_buffer(abi.OBSERVER_SIZE)
        self._lock = Lock()  # ctypes releases the GIL during a call.

    def begin(self, now: int) -> int | None:
        with self._lock:
            return int(_host.glowcap_host_observer_begin(self._bytes, _u64(now))) or None

    def finish(self, ticket: int, *, available: bool, changed: bool, resync: bool) -> ObservationState:
        if not all(type(value) is bool for value in (available, changed, resync)):
            raise TypeError("expected boolean observation evidence")
        with self._lock:
            return ObservationState(
                _host.glowcap_host_observer_finish(self._bytes, _u64(ticket), available, changed, resync)
            )

    def invalidate(self) -> None:
        with self._lock:
            _host.glowcap_host_observer_invalidate(self._bytes)

    def close(self) -> None:
        with self._lock:
            _host.glowcap_host_observer_close(self._bytes)

    def state(self, now: int, max_age: int) -> ObservationState:
        with self._lock:
            return ObservationState(_host.glowcap_host_observer_state(self._bytes, _u64(now), _u64(max_age)))
