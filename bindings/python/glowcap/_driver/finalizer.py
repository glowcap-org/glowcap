"""One driver release owner for explicit close, finalization and deferred retries."""

from __future__ import annotations

import atexit
import ctypes
from collections.abc import Callable
from typing import TYPE_CHECKING

from .. import _constants as _c
from .._deferred_releases import _DeferredReleases
from .._driver_failure import _release, _ReleaseOutcome, _report_fields
from .._failure import FailureLayer, _record_runtime_failure
from .._ffi_driver import _driver

if TYPE_CHECKING:
    from .._host.finalizer import _HostFinalizerState


class _DriverFinalizerState:
    """Raw driver authority. Only a refused live release retains completion."""

    __slots__ = ("handle", "host_state", "context", "release_failure_reported", "operation", "completion")

    def __init__(self, handle: int, context=None) -> None:
        self.handle: ctypes.c_void_p | None = ctypes.c_void_p(handle)
        self.host_state: _HostFinalizerState | None = None
        self.context = context
        self.release_failure_reported = False
        self.operation = "driver-loop.finalize.release"
        self.completion: Callable[[BaseException | None], None] | None = None

    def adopt_host_state(self, state: _HostFinalizerState) -> None:
        if self.host_state is not None and self.host_state is not state:
            raise RuntimeError("driver release already owns a Host wrapper")
        self.host_state = state
        self.context = None

    def release(self, operation: str, completion: Callable[[BaseException | None], None]) -> _ReleaseOutcome:
        """The caller receives this outcome. Only a refusal retains its wrapper."""
        if not self.handle or self.completion is not None:
            raise RuntimeError("driver release authority was already consumed or transferred")
        outcome = _release(_driver, self.handle, operation)
        if outcome.consumed:
            self.finish(completion, outcome.error)
        else:
            _defer_live_driver_release(self, operation, completion)
        return outcome

    def finish(self, completion: Callable[[BaseException | None], None], error: BaseException | None) -> None:
        self.handle = None
        self.completion = None
        try:
            completion(error)
        finally:
            self.host_state = None
            self.context = None

    def reporting_context(self):
        """The Context a failure with no caller is reported to.

        A Host wrapper that adopted this driver took over the Context's
        release, so the Context is reached through that wrapper's state.
        """
        if self.context is not None:
            return self.context
        return None if self.host_state is None else self.host_state.context


_deferred_driver_finalizers: _DeferredReleases[_DriverFinalizerState] = _DeferredReleases()


def _release_driver_finalizer_state(state: _DriverFinalizerState) -> None:
    handle = state.handle
    if not handle:
        return
    outcome = _release(_driver, handle, state.operation)
    if outcome.error is not None:
        if not state.release_failure_reported:
            state.release_failure_reported = True
            error = outcome.error
            try:
                context = state.reporting_context()
                if context is None:
                    raise RuntimeError("driver finalizer has no surviving Context")
                context._report_failure(
                    layer=_c.FAILURE_LAYER_BINDING,
                    scope=_c.FAILURE_SCOPE_CONTEXT,
                    **_report_fields(outcome, state.operation),
                )
            except BaseException as recorder_error:
                _record_runtime_failure(FailureLayer.BINDING, state.operation, error)
                _record_runtime_failure(FailureLayer.BINDING, f"{state.operation}.diagnostic", recorder_error)
        if not outcome.consumed:
            _deferred_driver_finalizers.add(state)
            return
    if state.completion is not None:
        state.finish(state.completion, outcome.error)
        return
    state.handle = None
    if state.host_state is not None:
        from .._host.finalizer import _retire_finalizer_state

        _retire_finalizer_state(state.host_state)
        state.host_state = None
    elif state.context is not None:
        state.context._release_handle()
    state.context = None


def _defer_live_driver_release(
    state: _DriverFinalizerState, operation: str, completion: Callable[[BaseException | None], None]
) -> None:
    """Transfer a refused live-loop release to the process retry owner."""
    if not state.handle:
        raise RuntimeError("cannot defer a consumed driver release")
    if state.completion is not None:
        raise RuntimeError("driver release already has a completion owner")
    state.operation = operation
    state.completion = completion
    # The live loop retains the first refusal in its ordered terminal chain.
    # A later refusal is the same still-live lease, not a new occurrence.
    state.release_failure_reported = True
    _deferred_driver_finalizers.add(state)


def _drain_driver_finalizers() -> None:
    _deferred_driver_finalizers.drain(_release_driver_finalizer_state)


atexit.register(_drain_driver_finalizers)
