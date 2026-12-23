"""Lifetime primitives for blocking FFI handles.

``ctypes.CDLL`` releases the GIL around foreign calls.  A wrapper therefore
cannot free an FFI handle merely because Python assigned ``None`` to its
pointer: another thread may still be using that storage.  ``FfiHandle``
implements the C archives' shutdown, join, release contract once for every
blocking transport binding.
"""

from __future__ import annotations

import threading
import weakref
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from functools import partial
from typing import Generic, Self, TypeVar

from ._failure import FailureLayer, _record_runtime_failure


def _release_finalized(label: str, release_once: Callable[[], None]) -> None:
    try:
        release_once()
    except BaseException as error:
        _record_runtime_failure(FailureLayer.BINDING, f"{label}.finalize", error)


def _release_dependent(release: Callable[[object], None], parent: FfiHandle, raw: object) -> None:
    """Release a raw handle that borrows ``parent``, then let the parent go."""
    try:
        release(raw)
    finally:
        parent._dependent_released()


class FfiHandle:
    """Own one FFI handle across calls that may release the GIL.

    Closing first interrupts blocking operations, waits for every operation
    lease to return, and only then frees the handle.  The synchronous wait
    ensures ``close`` does not return while foreign code can still touch
    the storage it owns.

    A handle created with ``parent`` borrows the parent's storage. It keeps
    the parent alive, and the parent's release waits until this handle has
    been released, whether by ``close`` or by its finalizer. A wrapper that
    was collected on another thread can be between leaving its owner's weak
    set and running that finalizer, so the owner cannot find it to retire it.
    """

    def __init__(
        self,
        raw: object,
        release: Callable[[object], None],
        shutdown: Callable[[object], None] | None = None,
        *,
        label: str = "ffi",
        parent: FfiHandle | None = None,
    ) -> None:
        self._raw = raw
        if parent is not None:
            parent._dependent_opened()
            release = partial(_release_dependent, release, parent)
        self._release = release
        self._shutdown = shutdown
        self._label = label
        self._active = 0
        self._dependents = 0
        self._closing = False
        self._released = False
        self._terminal_failures: list[BaseException] = []
        self._condition = threading.Condition()
        self._finalizer = weakref.finalize(self, _release_finalized, label, partial(release, raw))

    def _dependent_opened(self) -> None:
        with self._condition:
            self._dependents += 1

    def _dependent_released(self) -> None:
        with self._condition:
            self._dependents -= 1
            if self._dependents == 0:
                self._condition.notify_all()

    @contextmanager
    def lease(self) -> Iterator[object]:
        with self._condition:
            if self._closing or not self._raw:
                raise RuntimeError(f"{self._label} handle is closed")
            raw = self._raw
            self._active += 1
        try:
            yield raw
        finally:
            with self._condition:
                self._active -= 1
                if self._active == 0:
                    self._condition.notify_all()

    @property
    def closed(self) -> bool:
        with self._condition:
            return self._closing

    def close(self) -> None:
        """Shut the resource down, then drop this handle's reference."""
        if failures := self._retire(shutdown=True):
            raise failures[0]

    def drop_reference(self) -> None:
        """Drop this handle's reference without shutting the resource down.

        This is the ownership-transfer operation for an FFI object whose
        new owner has already retained an independent reference.
        """
        if failures := self._retire(shutdown=False):
            raise failures[0]

    @property
    def terminal_failures(self) -> tuple[BaseException, ...]:
        """Explicit retirement failures in operation order."""
        with self._condition:
            return tuple(self._terminal_failures)

    def _retire(self, *, shutdown: bool, prior: tuple[BaseException, ...] = ()) -> tuple[BaseException, ...]:
        with self._condition:
            if self._closing:
                while not self._released:
                    self._condition.wait()
                return tuple(self._terminal_failures)
            self._closing = True
            raw = self._raw

        failures = list(prior)
        if shutdown and raw and self._shutdown is not None:
            try:
                self._shutdown(raw)
            except BaseException as error:
                failures.append(error)

        with self._condition:
            # This closer alone can release the handle and wake other closers.
            # Report an interrupted wait only after the last lease returns and
            # the last handle borrowing this one is released.
            while self._active != 0 or self._dependents != 0:
                try:
                    self._condition.wait()
                except BaseException as error:
                    failures.append(error)
            claimed = self._raw
            if claimed:
                self._finalizer.detach()
                self._raw = None

        try:
            if claimed:
                self._release(claimed)
        except BaseException as error:
            if not any(retained is error for retained in failures):
                failures.append(error)
        finally:
            with self._condition:
                self._terminal_failures.extend(failures)
                self._released = True
                self._condition.notify_all()

        return tuple(failures)


class _FfiHandleOwner:
    """Shared diagnostics projection for wrappers owning ``self._ffi``."""

    _ffi: FfiHandle

    @property
    def terminal_failures(self) -> tuple[BaseException, ...]:
        return self._ffi.terminal_failures


class _ChildRetiringNetlayer(_FfiHandleOwner):
    """A netlayer whose connections and listeners borrow its backend.

    A child registers through :meth:`_adopt` and leaves through :meth:`_forget`.
    A weak set lets each child retain the owner without an ownership cycle, and
    :meth:`release` retires every live child before the backend. Once release is
    requested no child is adopted, so a dial that races the release fails closed
    instead of outliving its backend. The subclass calls :meth:`_init_children`
    once ``self._ffi`` is set."""

    _children: weakref.WeakSet[_TransportChild]
    _children_lock: threading.Lock
    _release_lock: threading.Lock
    _release_requested: bool

    def _init_children(self) -> None:
        self._children = weakref.WeakSet()
        self._children_lock = threading.Lock()
        self._release_lock = threading.Lock()
        self._release_requested = False

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *exc) -> None:
        self.release()

    def release(self) -> None:
        with self._release_lock:
            with self._children_lock:
                self._release_requested = True
                children = list(self._children)
            # Each child returns its diagnostics only after joining all leases
            # and releasing its handle.
            prior = tuple(error for child in children for error in child._retire())
            if failures := self._ffi._retire(shutdown=True, prior=prior):
                raise failures[0]

    def _adopt(self, child: _TransportChild) -> bool:
        with self._children_lock:
            if self._release_requested:
                return False
            self._children.add(child)
            return True

    def _forget(self, child: _TransportChild) -> None:
        with self._children_lock:
            self._children.discard(child)

    def _relinquish_provider_reference(self) -> None:
        """Transfer runtime lifetime to an already-retained provider lease."""
        with self._release_lock:
            with self._children_lock:
                if self._release_requested or self._children:
                    raise RuntimeError(f"{self._ffi._label} is not transferable")
                self._release_requested = True
            self._ffi.drop_reference()


_Parent = TypeVar("_Parent", bound=_ChildRetiringNetlayer)


class _TransportChild(_FfiHandleOwner, Generic[_Parent]):
    """Register only a fully initialized listener or connection."""

    def _attach(self, netlayer: _Parent) -> None:
        self._netlayer = netlayer
        if not netlayer._adopt(self):
            self._ffi.close()
            raise RuntimeError(f"{netlayer._ffi._label} is released")

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def close(self) -> None:
        if failures := self._retire():
            raise failures[0]

    def _retire(self) -> tuple[BaseException, ...]:
        failures = self._ffi._retire(shutdown=True)
        self._netlayer._forget(self)
        return failures
