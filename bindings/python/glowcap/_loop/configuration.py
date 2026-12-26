"""Driver-loop FFI option validation and C projection."""

import ctypes

from .. import _constants as _c
from .._abi_value import _c_uint
from .._ffi_driver import _DriverOptions


def _driver_options(
    wire_buffer_bytes: int,
    max_pending_opens: int,
    handshake_ms: int,
    listener_setup_ms: int,
    settle_ms: int,
    busy_poll_ns: int,
) -> _DriverOptions:
    fields = (
        ("wire_buffer_bytes", wire_buffer_bytes, ctypes.c_size_t),
        ("max_pending_opens", max_pending_opens, ctypes.c_size_t),
        ("handshake_ms", handshake_ms, ctypes.c_uint32),
        ("listener_setup_ms", listener_setup_ms, ctypes.c_uint32),
        ("settle_ms", settle_ms, ctypes.c_uint32),
        ("busy_poll_ns", busy_poll_ns, ctypes.c_uint64),
    )
    for name, value, ctype in fields:
        _c_uint(name, value, ctype)
    return _DriverOptions(
        _c.DRIVER_OPTIONS_ABI_VERSION,
        ctypes.sizeof(_DriverOptions),
        wire_buffer_bytes,
        max_pending_opens,
        handshake_ms,
        listener_setup_ms,
        settle_ms,
        busy_poll_ns,
    )
