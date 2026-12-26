"""Internal: distributed GC (ADR-0025), opt-in and off by default. Owns the
Host-wide :class:`HostGc` state, recursive application-value tracking / verb-head
``drain_gc`` choreography, and ``glowcap_host_ref_release``. Session keeps
``with_gc`` as a thin opt-in. Public vow lifetime uses the same Host-owned
finalizer scheduler but is mandatory.
"""

from __future__ import annotations

import ctypes
import threading
import weakref
from collections import deque
from collections.abc import Callable
from functools import partial
from typing import Protocol, TypeVar

from . import _constants as _abi
from ._abi_value import _arg_from_c, _ref_to_c
from ._errors import GlowcapError, _host_error, _release_failure, _retain_cleanup_failure
from ._ffi_host import _host
from ._ffi_ocapn import _byte_buf, _Reference
from ._value import Argument, Ref, Struct, Tagged, _ref_from_id, _Release

_Item = TypeVar("_Item")


class GcHandle(Protocol):
    """Host callbacks HostGc needs without importing Host."""

    @property
    def released(self) -> bool: ...

    @property
    def host_raw(self): ...

    def kick(self) -> None: ...

    def schedule_drain(self) -> None: ...

    def abandon_vow(self, vow: int) -> None: ...

    def release_dropped(self, error: GlowcapError) -> None: ...


class _HostGcHandle:
    """GcHandle over Host binding-internal seams."""

    __slots__ = ("_s", "_scheduled")

    def __init__(self, host) -> None:
        self._s = weakref.ref(host)
        self._scheduled = False

    @property
    def released(self) -> bool:
        host = self._s()
        return host is None or host.released

    @property
    def host_raw(self):
        host = self._s()
        return None if host is None else host.raw_or_none

    def kick(self) -> None:
        host = self._s()
        if host is not None:
            host.signal_close_activity()
            host.schedule_kick()

    def schedule_drain(self) -> None:
        host = self._s()
        if host is None:
            return
        # Finalizers can run on any thread, including inside the enqueue.
        # One loop callback covers every arrival until it starts draining.
        with host.gc._lock:
            if self._scheduled:
                return
            self._scheduled = True
            try:
                self._scheduled = host.schedule_on_loop(partial(self._drain, host))
            except BaseException:
                self._scheduled = False
                raise

    def _drain(self, host) -> None:
        with host.gc._lock:
            self._scheduled = False
        host.drain_gc()

    def abandon_vow(self, vow: int) -> None:
        host = self._s()
        if host is not None:
            host.abandon_vow(vow)

    def release_dropped(self, error: GlowcapError) -> None:
        host = self._s()
        if host is not None:
            host._record_callerless_failure("host.release", error)


def bind_host(gc: HostGc, host) -> None:
    """Bind HostGc to its Host through the narrow finalizer-safe seam."""
    gc.bind(_HostGcHandle(host))


class VowRelease:
    """The public wrapper's finalizer owns its vow and any unread successful reply."""

    __slots__ = ("gc", "vow", "unread")

    def __init__(self, gc: HostGc, vow: int):
        self.gc = gc
        self.vow = vow
        self.unread: Argument = None

    def discard(self) -> None:
        value, self.unread = self.unread, None
        if value is not None:
            self.gc.discard_argument(value)

    def __call__(self) -> None:
        try:
            self.discard()
        finally:
            self.gc.park_vow(self.vow)


class HostGc:
    """Host-wide finalizer registry and release queue.

    A projected reference may be homed on a sibling session and may outlive the
    session through which it arrived, so this state follows Host authority.

    The lock is reentrant because the collector can run a ``Ref`` or vow
    finalizer on the thread that already holds it, at any allocation inside
    it. A finalizer only appends, so every holder takes the queue's head and
    leaves the tail.
    """

    def __init__(self) -> None:
        self.pending: deque[int] = deque()
        self.pending_vows: deque[int] = deque()
        self._pending_vow_ids: set[int] = set()
        # The deferred answers to break, each with its reason.
        self.pending_answers: deque[tuple[int, bytes]] = deque()
        self._h: GcHandle | None = None
        self._lock = threading.RLock()
        self._draining = False

    def bind(self, h: GcHandle) -> None:
        """Bind the live Host once so track/drain can schedule progress."""
        with self._lock:
            self._h = h

    def retire(self) -> None:
        """Retire queues whose FFI Host owner has been consumed."""
        with self._lock:
            self._h = None
            self.pending.clear()
            self.pending_vows.clear()
            self._pending_vow_ids.clear()
            self.pending_answers.clear()

    def adopt_ref(self, token: int) -> Ref:
        """Own an explicit retain regardless of the Session GC setting."""
        ref = None
        try:
            ref = _ref_from_id(token)
            return self.track_ref(ref)
        except BaseException as failure:
            if ref is not None:
                self.disarm(ref)
            try:
                self._on_capability_dropped(token)
            except BaseException as cleanup:
                _retain_cleanup_failure(failure, cleanup)
            raise

    def track_ref(self, ref: Ref) -> Ref:
        """Register a fresh occurrence on the owner thread. Only the finalizer
        crosses threads. It checks retirement under the queue lock."""
        if self._h is None or ref._release is not _Release.MANUAL:
            return ref
        finalizer = weakref.finalize(ref, HostGc._on_capability_dropped, self, ref.id)
        try:
            object.__setattr__(ref, "_release", finalizer)
        except BaseException:
            finalizer.detach()
            raise
        return ref

    def read_turn_arguments(self, ptr, count: int) -> list[Argument]:
        """C transfers every leaf at once. Finish reading after a registration
        failure so discard can disarm the prefix and return the entire batch."""
        failure: BaseException | None = None

        def project(token: int) -> Ref:
            nonlocal failure
            ref = _ref_from_id(token)
            if failure is None:
                try:
                    self.track_ref(ref)
                except BaseException as error:
                    failure = error
            return ref

        args = [_arg_from_c(ptr[i], project) for i in range(count)]
        if failure is not None:
            self.discard_after_failure(args, failure)
            raise failure
        return args

    def track_argument(self, value: Argument) -> Argument:
        """Track every capability occurrence in an FFI-projected value.

        Containers stay intact. Only ``Ref`` leaves receive finalizers. FFI
        projection minted one Host retain per occurrence, so equal ids in two
        leaves receive two independent finalizers.
        """
        self._visit_refs(value, self.track_ref)
        return value

    def discard_argument(self, value: Argument) -> None:
        """Retire every native retain in a reply the application never received."""
        self._visit_refs(value, self._park_discarded_ref)
        with self._lock:
            h = self._h if self.pending else None
        if h is not None:
            h.schedule_drain()

    def discard_after_failure(self, value: Argument, failure: BaseException) -> None:
        """Keep a refused observation authoritative if queuing its cleanup also fails."""
        try:
            self.discard_argument(value)
        except BaseException as cleanup:
            _retain_cleanup_failure(failure, cleanup)

    def _park_discarded_ref(self, ref: Ref) -> None:
        with self._lock:
            if self._h is None:
                return
            self.pending.append(ref.id)
        self.disarm(ref)

    def _visit_refs(self, value: Argument, visit: Callable[[Ref], object]) -> None:
        if isinstance(value, Ref):
            visit(value)
        elif isinstance(value, list):
            for item in value:
                self._visit_refs(item, visit)
        elif isinstance(value, Tagged):
            for item in value.value:
                self._visit_refs(item, visit)
        elif isinstance(value, Struct):
            for _, item in value.entries:
                self._visit_refs(item, visit)

    def release_ref(self, host_raw, ref: Ref) -> None:
        """Reserve the occurrence across callbacks, restoring it on refusal."""
        c_ref = _ref_to_c(ref)
        ptr = ctypes.byref(c_ref)
        prior = ref._reserve_release()
        rc = _host.glowcap_host_ref_release(host_raw, ptr, 1)
        if not _abi.release_result_consumed(rc):
            object.__setattr__(ref, "_release", prior)
            raise _host_error(_abi.release_result_code(rc))
        if isinstance(prior, weakref.finalize):
            prior.detach()
        failure = _release_failure(rc)
        if self._h is not None:
            self._h.kick()
        if failure is not None:
            raise failure

    def disarm(self, ref: Ref) -> None:
        """Transfer cleanup of a discarded projection to the Host queue."""
        if isinstance(ref._release, weakref.finalize):
            ref._release.detach()
            object.__setattr__(ref, "_release", _Release.MANUAL)

    def _on_capability_dropped(self, token: int) -> None:
        # Runs when the last `Ref` is collected, possibly off the loop thread:
        # park the id and hop to the loop to drain it: ref_release never
        # runs from a finalizer thread.
        with self._lock:
            h = self._h
            if h is None:
                return
            self.pending.append(token)
        h.schedule_drain()

    def track_vow(self, handle, vow: int) -> VowRelease:
        release = VowRelease(self, vow)
        weakref.finalize(handle, release)
        return release

    def park_vow(self, vow: int) -> None:
        """Transfer one callerless vow release to the Host owner loop."""
        with self._lock:
            h = self._h
            if h is None:
                return
            if vow not in self._pending_vow_ids:
                self._pending_vow_ids.add(vow)
                self.pending_vows.append(vow)
        h.schedule_drain()

    def park_answer(self, resolver: int, reason: bytes) -> None:
        """Keep a deferred answer to break until the Host takes it."""
        with self._lock:
            if self._h is not None:
                self.pending_answers.append((resolver, reason))

    def drain_gc(self) -> bool:
        """Make the parked releases on the loop thread, then kick so what they
        queued leaves. Return whether the Host refused any that a later pass can
        make, which stay parked. Breaking a deferred answer releases it.

        ``glowcap_host_ref_release`` states what each refusal means. Bound the
        pass to the releases present at entry, because a finalizer may append
        while it runs."""
        with self._lock:
            if self._draining or not (self.pending or self.pending_vows or self.pending_answers):
                return False
            h = self._h
            if h is None or h.released:
                return False
            refs, vows, answers = len(self.pending), len(self.pending_vows), len(self.pending_answers)

        kept = released = False

        def drain(
            queue: deque[_Item], count: int, release: Callable[[GcHandle, _Item], int], ids: set[_Item] | None = None
        ) -> None:
            # Only the loop consumes heads. A finalizer can append even
            # during the C call. Remove each committed occurrence immediately:
            # deleting a list prefix can allocate and fail after commitment.
            nonlocal kept, released
            for _ in range(count):
                if self._h is not h:
                    return
                item = queue[0]
                rc = release(h, item)
                if self._h is not h:
                    return
                if rc == _abi.ERR_INTERNAL or rc == _abi.WOULD_BLOCK:
                    queue.rotate(-1)
                    kept = True
                    continue
                queue.popleft()
                released = True
                if ids is not None:
                    with self._lock:
                        ids.discard(item)
                if rc != _abi.OK:
                    h.release_dropped(_host_error(_abi.release_result_code(rc)))

        self._draining = True
        try:
            if refs:
                # A parked token already owns a retain. The C call borrows
                # its address only until return, so one slot serves the pass.
                slot = _Reference()
                ptr = ctypes.byref(slot)

                def release_token(owner: GcHandle, token: int) -> int:
                    slot.id = token
                    return _host.glowcap_host_ref_release(owner.host_raw, ptr, 1)

                drain(self.pending, refs, release_token)
            if vows:
                drain(self.pending_vows, vows, _release_vow, self._pending_vow_ids)
            if answers:
                drain(self.pending_answers, answers, _break_answer)
        finally:
            self._draining = False
            if released and self._h is h:
                h.kick()
        return kept


def _release_vow(h: GcHandle, vow: int) -> int:
    h.abandon_vow(vow)
    return _host.glowcap_host_vow_release(h.host_raw, vow)


def _break_answer(h: GcHandle, answer: tuple[int, bytes]) -> int:
    resolver, data = answer
    _buf, reason = _byte_buf(data)
    return _host.glowcap_host_resolver_abandon(h.host_raw, resolver, reason, len(data))
