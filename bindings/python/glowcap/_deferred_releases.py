"""Refused releases held for a later retry."""

from __future__ import annotations

import threading
from typing import Generic, TypeVar

_State = TypeVar("_State")


class _DeferredReleases(Generic[_State]):
    """Release states the library refused, each held once, in arrival order.

    The lock is reentrant because the collector can run a finalizer on the
    thread that already holds it. A finalizer only adds, so ``take`` removes
    the states it copied and leaves any that arrived meanwhile.
    """

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._states: dict[_State, None] = {}

    def add(self, state: _State) -> None:
        with self._lock:
            self._states.setdefault(state)

    def take(self) -> list[_State]:
        with self._lock:
            states = list(self._states)
            for state in states:
                del self._states[state]
        return states

    def __len__(self) -> int:
        with self._lock:
            return len(self._states)
