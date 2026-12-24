"""Refused releases held for a later retry."""

from __future__ import annotations

import threading
from collections.abc import Callable
from typing import Generic, TypeVar

_State = TypeVar("_State")


class _DeferredReleases(Generic[_State]):
    """Release states the library refused, each held once, in arrival order.

    The lock is reentrant because the collector can run a finalizer on the
    thread that already holds it. ``drain`` takes one state at a time, so an
    interrupt between releases leaves the rest held for the next drain. The
    state in hand at an interrupt is not put back: its release may already have
    consumed the handle, and a second release would free it twice.
    """

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._states: dict[_State, None] = {}

    def add(self, state: _State) -> None:
        with self._lock:
            self._states.setdefault(state)

    def drain(self, release: Callable[[_State], object]) -> None:
        """Retry each state held now, once. A state refused again is added
        back by ``release`` and waits for the next drain."""
        for _ in range(len(self)):
            with self._lock:
                state = next(iter(self._states), None)
                if state is None:
                    return
                del self._states[state]
            release(state)

    def __len__(self) -> int:
        with self._lock:
            return len(self._states)
