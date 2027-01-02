"""Thin projection of the driver's versioned deterministic failure record."""

from __future__ import annotations

import ctypes
from collections.abc import Callable
from dataclasses import dataclass

from . import _constants as _c
from ._carrier_failure import CarrierFailure
from ._carrier_failure import _decode as _decode_carrier
from ._driver_event import LoopEvent
from ._errors import GlowcapError
from ._ffi_driver import _driver, _DriverEvent, _DriverFailure


@dataclass(frozen=True)
class _Failure:
    primary_result: int
    primary_name: str
    secondary_result: int
    secondary_count: int
    secondary_name: str
    carrier_failure: CarrierFailure | None


@dataclass(frozen=True)
class _Outcome:
    code: int
    failure: _Failure | None
    error: GlowcapError | None


def _text(pointer: int | None, length: int, field: str) -> str:
    if length == 0:
        return ""
    if not pointer:
        raise GlowcapError(_c.ERR_INTERNAL, f"driver returned null {field} with nonzero length")
    try:
        return ctypes.string_at(pointer, length).decode("utf-8", "strict")
    except UnicodeDecodeError as cause:
        raise GlowcapError(_c.ERR_INTERNAL, f"driver returned non-UTF-8 {field}") from cause


def _driver_failure_error(failure: _Failure | LoopEvent, operation: str) -> GlowcapError:
    detail = f"{operation} failed: {failure.primary_name}" if failure.primary_name else f"{operation} failed"
    error = GlowcapError(failure.primary_result, detail)
    error.carrier_failure = failure.carrier_failure
    error.secondary_count = failure.secondary_count
    if failure.secondary_count:
        error.secondary = (GlowcapError(failure.secondary_result, failure.secondary_name),)
    return error


def _decode(code: int, raw: _DriverFailure, operation: str, *, listener_stop: bool = False) -> _Outcome:
    # A committed pending stop has an empty record. Preserve the actual status.
    expected = _c.OK if listener_stop and code == _c.WOULD_BLOCK else code
    failure = _failure_record(raw, expected, operation)
    return _Outcome(code, failure, _driver_failure_error(failure, operation) if failure else None)


def _failure_record(raw: _DriverFailure | _DriverEvent, expected: int, operation: str) -> _Failure | None:
    carrier = _decode_carrier(
        raw.carrier_phase,
        raw.carrier_detail_flags,
        raw.carrier_verification_flags,
        raw.carrier_peer_alert,
        raw.carrier_engine_code,
    )
    primary = raw.primary_result
    secondary = raw.secondary_result
    count = raw.secondary_count
    primary_len = raw.primary_name_len
    secondary_len = raw.secondary_name_len
    problem = _c.driver_failure_problem(
        expected, primary, primary_len != 0, secondary, count, secondary_len != 0, carrier is not None
    )
    if problem:
        raise GlowcapError(_c.ERR_INTERNAL, f"{operation} {problem}")
    if expected == _c.OK:
        return None
    return _Failure(
        primary,
        _text(raw.primary_name, primary_len, "primary failure name"),
        secondary,
        count,
        _text(raw.secondary_name, secondary_len, "secondary failure name"),
        carrier,
    )


def _call_driver(operation: str, call: Callable[[object], int], *, listener_stop: bool = False) -> _Outcome:
    raw = _DriverFailure()
    raw.abi_version = _c.DRIVER_FAILURE_ABI_VERSION
    raw.struct_size = ctypes.sizeof(_DriverFailure)
    code = call(ctypes.byref(raw))
    try:
        return _decode(code, raw, operation, listener_stop=listener_stop)
    except GlowcapError as error:
        return _Outcome(code, None, error)


@dataclass(frozen=True)
class _ReleaseOutcome(_Outcome):
    consumed: bool


def _release(driver, handle, operation: str) -> _ReleaseOutcome:
    result = _c.OK

    def invoke(out) -> int:
        nonlocal result
        result = driver.glowcap_driver_release(handle, out)
        return _c.release_result_code(result)

    outcome = _call_driver(operation, invoke)
    return _ReleaseOutcome(outcome.code, outcome.failure, outcome.error, _c.release_result_consumed(result))


def _add_provider(driver, handle, package) -> None:
    outcome = _call_driver(
        "driver add_provider", lambda out: driver.glowcap_driver_add_provider(handle, ctypes.byref(package), out)
    )
    if outcome.error is not None:
        raise outcome.error


def _close_listener(handle, listener: int) -> bool:
    outcome = _call_driver(
        "driver listener_close",
        lambda out: _driver.glowcap_driver_listener_close(handle, listener, out),
        listener_stop=True,
    )
    if outcome.error is not None:
        raise outcome.error
    return outcome.code != _c.WOULD_BLOCK


def _report_fields(outcome: _Outcome, operation: str) -> dict[str, object]:
    """Project one failed outcome into the shared Context report vocabulary."""
    assert outcome.error is not None
    failure = outcome.failure
    return {
        "operation": operation,
        "primary_name": failure.primary_name if failure else type(outcome.error).__name__,
        "primary_result": outcome.error.code,
        "primary_message": str(outcome.error),
        "secondary_name": failure.secondary_name if failure else "",
        "secondary_result": failure.secondary_result if failure else 0,
        "secondary_count": failure.secondary_count if failure else 0,
    }
