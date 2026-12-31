"""Session defaults, ingress bounds and the Host's memory budget."""

from __future__ import annotations

import ctypes
from typing import NamedTuple

from .._abi_value import _c_uint
from .._constants_gen import SESSION_LIMIT_OPTIONS_ABI_VERSION
from .._errors import _check_host
from .._ffi_host import _host, _SessionLimitOptions
from .state import HostMixinBase


def machine_memory_share(percent: int) -> int:
    """The bytes that ``percent`` hundredths of this machine's memory is.

    On Linux a control group limit smaller than the machine counts in its
    place, so a container reads its own limit. Pass the result to
    ``Host.set_memory_limit`` once, when the Host starts. A store's record
    cache and what the application allocates are outside a Host's count, so
    choose a share that leaves them room.
    """
    out = ctypes.c_uint64()
    share = _c_uint("percent", percent, ctypes.c_uint32, minimum=1)
    _check_host(_host.glowcap_host_machine_memory_share(share, ctypes.byref(out)))
    return out.value


class MemoryStanding(NamedTuple):
    """Where a Host stands against its memory limit (``Host.memory_standing``)."""

    refusing: bool
    """The Host holds calls that start new work and refuses new sessions."""
    sessions_held: int
    """Sessions that wait for memory now, with input to read or output to send."""
    sessions_refused: int
    """Sessions refused as they opened, since the Host began."""
    sessions_ended: int
    """Sessions ended to give memory back, since the Host began."""


class _LimitsMixin(HostMixinBase):
    def set_session_limits(
        self,
        *,
        max_frame_bytes: int = 0,
        queue_cap: int = 0,
        outbound_high_water_bytes: int = 0,
        max_retained_sent_answer_bytes: int = 0,
        max_sessions: int = 0,
    ) -> None:
        """Apply selective limits to peers minted after this call.

        Zero leaves that field unchanged. The durable sent-answer budget is
        separate from transient outbound flow pressure. ``max_sessions`` is
        the Host-wide cap on live sessions.
        """
        values = [
            _c_uint(name, value, ctypes.c_size_t)
            for name, value in (
                ("max_frame_bytes", max_frame_bytes),
                ("queue_cap", queue_cap),
                ("outbound_high_water_bytes", outbound_high_water_bytes),
                ("max_retained_sent_answer_bytes", max_retained_sent_answer_bytes),
                ("max_sessions", max_sessions),
            )
        ]
        options = _SessionLimitOptions(SESSION_LIMIT_OPTIONS_ABI_VERSION, ctypes.sizeof(_SessionLimitOptions), *values)
        _check_host(_host.glowcap_host_set_session_limits(self.raw, ctypes.byref(options)))

    def set_ingress_limits(self, *, max_pending_turns: int, max_pending_bytes: int, max_chunk_bytes: int) -> None:
        """Configure queue bounds before any session or eventual send.

        Byte bounds include message spines and queue rows. Configuration
        allocates no payload storage.
        """
        values = [
            _c_uint(name, value, ctypes.c_uint32, minimum=1)
            for name, value in (
                ("max_pending_turns", max_pending_turns),
                ("max_pending_bytes", max_pending_bytes),
                ("max_chunk_bytes", max_chunk_bytes),
            )
        ]
        _check_host(_host.glowcap_host_set_ingress_limits(self.raw, *values))

    def set_memory_limit(self, limit_bytes: int | None) -> None:
        """Limit the memory this Host allocates, or remove the limit with ``None``.

        The limit must cover current use and leave room to process releases.
        Near the limit, new calls wait while earlier releases and answers get
        through. If a read or sealed write still needs memory after the wait,
        the Host can close one session. It weighs memory held, stalled
        output and the work a close would interrupt.
        """
        limit = 0 if limit_bytes is None else _c_uint("limit_bytes", limit_bytes, ctypes.c_uint64, minimum=1)
        _check_host(_host.glowcap_host_set_memory_limit(self.raw, limit))
        # Room is progress for input the Host held, and no caller waits on it.
        self.schedule_kick()

    def set_memory_patience(self, patience_ms: int) -> None:
        """Set how long a partner's input may stay refused for memory before
        the Host can close a session, in milliseconds.

        The default is five seconds. A long wait keeps every session and
        serves calls late. A short one ends a session sooner, so the others
        are served sooner. Zero is refused. A change applies to input that
        already waits.
        """
        patience = _c_uint("patience_ms", patience_ms, ctypes.c_uint32, minimum=1)
        _check_host(_host.glowcap_host_set_memory_patience(self.raw, patience))
        if self._driver_loop is not None:
            self._driver_loop.schedule_step()
        elif self._memory_timer is not None:
            self._measure_memory_wait()

    def set_memory_session_floor(self, floor_bytes: int) -> None:
        """Set how many bytes a session may hold and still have its new calls
        read while the Host refuses new work for memory.

        Such a call is read when it and a reply as large as a frame fit below
        the room the Host keeps for work that frees memory, so one session
        that fills the Host does not make a quiet one wait. Input a session
        has waiting does not count. The default of zero gives no session
        that room.
        """
        floor = _c_uint("floor_bytes", floor_bytes, ctypes.c_uint32)
        _check_host(_host.glowcap_host_set_memory_session_floor(self.raw, floor))
        # A higher floor is progress for input the Host held, and no caller waits on it.
        self.schedule_kick()

    def memory_allocated(self) -> int:
        """The bytes this Host and its sessions hold now."""
        return self._memory()[0]

    def memory_limit(self) -> int | None:
        """This Host's memory limit in bytes, or ``None`` when it has none."""
        return self._memory()[1] or None

    def least_memory_limit(self) -> int:
        """The least limit ``set_memory_limit`` takes now: what the Host has
        allocated, and no less than the room its largest frame needs."""
        return self._memory()[2]

    def memory_standing(self) -> MemoryStanding:
        """Where this Host stands against its memory limit. glowcap logs none
        of it, so an application reads it to show or record."""
        refusing, held = ctypes.c_uint32(), ctypes.c_uint32()
        refused, ended = ctypes.c_uint64(), ctypes.c_uint64()
        _check_host(
            _host.glowcap_host_memory_standing(
                self.raw, ctypes.byref(refusing), ctypes.byref(held), ctypes.byref(refused), ctypes.byref(ended)
            )
        )
        return MemoryStanding(bool(refusing.value), held.value, refused.value, ended.value)

    def _memory(self) -> tuple[int, int, int]:
        allocated, limit, least = ctypes.c_uint64(), ctypes.c_uint64(), ctypes.c_uint64()
        _check_host(
            _host.glowcap_host_memory(self.raw, ctypes.byref(allocated), ctypes.byref(limit), ctypes.byref(least))
        )
        return allocated.value, limit.value, least.value
