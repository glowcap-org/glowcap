"""FFI failure observability: stale archives refuse before use, release
refusals stay owned, async close and settlement failures reach their Host
seam, finalizer and allocator-callback exceptions stay nonfatal."""

from __future__ import annotations

import asyncio
import ctypes
import gc
from contextvars import ContextVar

import glowcap
import glowcap._driver.finalizer as _driver_finalizer
import glowcap._host as _host_module
from glowcap import FailureLayer, GlowcapError, Host, Runtime
from glowcap._action import _answer_gift_id
from glowcap._archive_contract import require_archive_fingerprint
from glowcap._constants import (
    BREAK_CONTEXT_FETCH,
    BREAK_CONTEXT_RESTORATION,
    BREAK_CONTEXT_WITHDRAWAL,
    CARRIER_DETAIL_ENGINE_CODE,
    CARRIER_DETAIL_PEER_ALERT,
    CARRIER_PHASE_SECURE_HANDSHAKE,
    DEFAULT_FAILURE_PAYLOAD_CAP,
    ERR_BROKEN,
    ERR_INTERNAL,
    ERR_INVALID_ARGUMENT,
    ERR_IO,
    FAILURE_TRUNCATED_OPERATION,
    UNKNOWN_SWISSNUM_MESSAGE,
    BreakCause,
    BreakOrigin,
    BreakReason,
    RouteFailure,
)
from glowcap._driver_failure import _decode as _decode_driver_failure
from glowcap._errors import TerminalFailures, _retain_cleanup_failure
from glowcap._failure import _RuntimeFailureQueue
from glowcap._ffi import FfiHandle
from glowcap._ffi_driver import _DriverFailure
from glowcap._ws import _WebSocketTransport

_scenario_runtimes: ContextVar[list[Runtime] | None] = ContextVar("scenario_runtimes", default=None)


def _publication_miss_query_respects_provenance() -> None:
    for origin in (BreakOrigin.UNSPECIFIED, BreakOrigin.LOCAL, BreakOrigin.PARTNER):
        for reason in (BreakReason.UNSPECIFIED, BreakReason.APPLICATION, BreakReason.PUBLICATION_ABSENT):
            for context in range(8):
                cause = BreakCause(origin, reason, context)
                for message in (UNKNOWN_SWISSNUM_MESSAGE, "unknown swissnum: forged", "", None):
                    expected = context == BREAK_CONTEXT_FETCH and (
                        (origin == BreakOrigin.LOCAL and reason == BreakReason.PUBLICATION_ABSENT)
                        or (
                            origin == BreakOrigin.PARTNER
                            and reason == BreakReason.APPLICATION
                            and message == UNKNOWN_SWISSNUM_MESSAGE
                        )
                    )
                    assert cause.is_publication_not_found(message) == expected
                    assert GlowcapError(ERR_BROKEN, message, cause=cause).is_publication_not_found() == expected
                    assert not GlowcapError(ERR_IO, message, cause=cause).is_publication_not_found()


def _dial_reports_require_fresh_local_causes() -> None:
    for route in RouteFailure:
        cause = route.cause()
        assert RouteFailure.from_cause(cause) == route
        for context in (BREAK_CONTEXT_FETCH, BREAK_CONTEXT_RESTORATION, BREAK_CONTEXT_WITHDRAWAL):
            assert RouteFailure.from_cause(BreakCause(cause.origin, cause.reason, context)) is None
    assert RouteFailure.from_cause(BreakCause()) is None
    assert RouteFailure.from_cause(BreakCause(BreakOrigin.PARTNER, BreakReason.APPLICATION)) is None
    assert (
        RouteFailure.from_cause(GlowcapError.transport_unavailable("no connector").cause)
        == RouteFailure.TRANSPORT_UNAVAILABLE
    )


def _gift_id_completion_preserves_ffi_refusal() -> None:
    entropy_failure = RuntimeError("entropy unavailable")
    failed = 0

    def mark_failed() -> None:
        nonlocal failed
        failed += 1

    def refuse_entropy() -> bytes:
        raise entropy_failure

    def unexpected_provide(_gift_id: bytes) -> None:
        raise AssertionError("entropy failure reached provide")

    _answer_gift_id(refuse_entropy, unexpected_provide, mark_failed)
    assert failed == 1, failed

    refusal = RuntimeError("ticket refused")

    def refuse_provide(_gift_id: bytes) -> None:
        raise refusal

    try:
        _answer_gift_id(lambda: bytes(32), refuse_provide, mark_failed)
    except RuntimeError as observed:
        assert observed is refusal
    else:
        raise AssertionError("provide refusal disappeared")
    assert failed == 1, "provide refusal was misreported as entropy failure"


def _stale_archive_is_refused_before_use() -> None:
    class _ReadFingerprint:
        def __init__(self, value: int) -> None:
            self.value = value
            self.argtypes = None
            self.restype = None

        def __call__(self) -> int:
            return self.value

    class _Archive:
        glowcap_test_archive_fingerprint = _ReadFingerprint(0x5678)

    try:
        require_archive_fingerprint(lambda: _Archive.glowcap_test_archive_fingerprint, "test", 0x1234)
    except RuntimeError as error:
        assert "callable surface does not match" in str(error), error
        assert "rebuild the FFI libraries" in str(error), error
    else:
        raise AssertionError("stale FFI archive was admitted")

    class _MissingArchive:
        pass

    try:
        require_archive_fingerprint(lambda: _MissingArchive.glowcap_test_archive_fingerprint, "test", 0x1234)
    except RuntimeError as error:
        assert "missing archive fingerprint" in str(error), error
        assert "from this checkout" in str(error), error
    else:
        raise AssertionError("archive without a fingerprint was admitted")


def _driver_failure_preserves_carrier_detail() -> None:
    primary = ctypes.create_string_buffer(b"ProviderConfigurationConflict")
    secondary = ctypes.create_string_buffer(b"PackageReleaseFailed")
    raw = _DriverFailure()
    raw.primary_result = ERR_INVALID_ARGUMENT
    raw.primary_name = ctypes.addressof(primary)
    raw.primary_name_len = len(primary.value)
    raw.secondary_result = ERR_IO
    raw.secondary_count = 3
    raw.secondary_name = ctypes.addressof(secondary)
    raw.secondary_name_len = len(secondary.value)
    raw.carrier_phase = CARRIER_PHASE_SECURE_HANDSHAKE
    raw.carrier_detail_flags = CARRIER_DETAIL_PEER_ALERT | CARRIER_DETAIL_ENGINE_CODE
    raw.carrier_verification_flags = 0x21
    raw.carrier_peer_alert = 42
    raw.carrier_engine_code = -0x2700
    outcome = _decode_driver_failure(raw.primary_result, raw, "install")
    assert outcome.error is not None
    assert outcome.error.secondary_count == 3
    carrier = outcome.error.carrier_failure
    assert carrier is not None
    assert carrier.phase.value == "secure_handshake"
    assert carrier.verification_flags == 0x21
    assert carrier.peer_alert == 42
    assert carrier.engine_code == -0x2700


async def _websocket_close_failure_is_observable() -> None:
    failure = RuntimeError("WebSocket close handshake failed")

    class RefusingWebSocket:
        async def close(self) -> None:
            raise failure

    transport = _WebSocketTransport(RefusingWebSocket())
    transport.close()
    try:
        await transport.wait_closed()
    except RuntimeError as observed:
        assert observed is failure
    else:
        raise AssertionError("WebSocket close failure disappeared")


async def _host_owns_async_behavior_settlement_failure() -> None:
    """An admitted behavior settlement belongs to Host shutdown even after
    its originating callback frame has returned."""
    failure = RuntimeError("deferred resolver settlement failed")

    async def fail_settlement() -> None:
        raise failure

    async def remain_pending() -> None:
        await asyncio.Future()

    host = Host.__new__(Host)
    host._behavior_tasks = set()
    host._failure_ledger = TerminalFailures()
    host._close_activity = asyncio.Event()
    failed = asyncio.create_task(fail_settlement())
    host._own_behavior_task(failed)
    await asyncio.gather(failed, return_exceptions=True)
    consequence = RuntimeError("second settlement failure from the same operation")
    host._record_terminal_failure(consequence)
    try:
        host._raise_terminal_failure()
    except BaseException as observed:
        assert observed is failure, "Host replaced its async settlement failure"
    else:
        raise AssertionError("Host discarded its async settlement failure")
    assert host.terminal_failures == (failure, consequence)
    assert host.terminal_failure_count == 2

    pending = asyncio.create_task(remain_pending())
    host._own_behavior_task(pending)
    await host._join_behavior_tasks()
    assert pending.cancelled(), "Host shutdown left an admitted settlement task alive"
    assert not host._behavior_tasks, "Host shutdown retained completed settlement tasks"
    try:
        host._raise_terminal_failure()
    except BaseException as observed:
        assert observed is failure, "task cancellation replaced the earlier failure"
    else:
        raise AssertionError("Host shutdown lost its retained settlement failure")

    drain_failure = RuntimeError("scheduled action drain failed")

    async def fail_drain() -> None:
        raise drain_failure

    host._action_drains = set()
    drain = asyncio.create_task(fail_drain())
    host._own_action_drain(drain)
    await asyncio.gather(drain, return_exceptions=True)
    assert host.terminal_failures == (failure, consequence, drain_failure), host.terminal_failures
    try:
        host._raise_terminal_failure()
    except BaseException as observed:
        assert observed is failure, "a later drain failure replaced the first cause"
    else:
        raise AssertionError("Host shutdown lost its ordered terminal failures")

    from glowcap._transport import _rollback_failed_provider, _rollback_failed_transport

    rollback_failure = RuntimeError("connector rollback failed")

    class FailedTransport:
        closed = False

        def close(self) -> None:
            self.closed = True

        async def wait_closed(self) -> None:
            raise rollback_failure

    transport = FailedTransport()
    connector_primary = GlowcapError(ERR_INTERNAL, "connector establishment failed")
    await _rollback_failed_transport(connector_primary, transport)
    assert transport.closed, "connector rollback did not start transport close"
    assert connector_primary.secondary == (rollback_failure,)
    assert connector_primary.secondary_count == 1
    assert host.terminal_failures == (failure, consequence, drain_failure), host.terminal_failures

    provider_failure = RuntimeError("provider rollback failed")
    provider_primary = GlowcapError(ERR_INTERNAL, "provider install failed")

    def fail_provider_rollback() -> None:
        raise provider_failure

    _rollback_failed_provider(provider_primary, fail_provider_rollback)
    assert provider_primary.secondary == (provider_failure,)
    assert provider_primary.secondary_count == 1
    assert host.terminal_failures == (failure, consequence, drain_failure), host.terminal_failures


async def _iroh_readiness_failure_settles_waiters_exactly() -> None:
    from glowcap.iroh import _IrohLoop

    failure = RuntimeError("iroh readiness drain failed")

    class Netlayer:
        def drain_ready(self, _buffer, _cap):
            raise failure

        def cancel_connect(self, _request_id):
            return None

    class Connection:
        def key(self):
            return 7

        def close(self):
            return None

    loop = _IrohLoop(Netlayer())
    connection = Connection()
    loop.register(connection)
    readable = loop.wait_readable(connection)
    writable = loop.wait_writable(connection)
    dial = asyncio.get_running_loop().create_future()
    loop._dials[11] = dial
    loop._on_ready()
    assert loop.failure is failure, "iroh loop replaced its readiness failure"
    for waiter in (readable, writable, dial):
        try:
            await waiter
        except BaseException as observed:
            assert observed is failure, "iroh waiter replaced its readiness failure"
        else:
            raise AssertionError("iroh readiness failure became a clean close")

    future = loop.wait_readable(connection)
    try:
        await future
    except BaseException as observed:
        assert observed is failure, "future iroh waiter lost the terminal failure"
    else:
        raise AssertionError("future iroh waiter observed a clean close")


async def _iroh_cancel_failure_never_skips_cleanup() -> None:
    from glowcap.iroh import _IrohLoop

    refusal = RuntimeError("iroh cancel_connect refused")

    class Netlayer:
        def __init__(self):
            self.cancelled = []

        def start_connect(self, _request_id, _node_id, _hints):
            return None

        def cancel_connect(self, request_id):
            self.cancelled.append(request_id)
            raise refusal

    class Connection:
        closed = False

        def key(self):
            return 7

        def close(self):
            self.closed = True

    # Closing: every dial is still cancelled and settled, every connection is
    # still released, and the first failed cancel becomes the loop's failure.
    netlayer = Netlayer()
    loop = _IrohLoop(netlayer)
    connection = Connection()
    loop.register(connection)
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    loop.close()
    assert connection.closed, "a failed cancel skipped releasing a connection"
    assert netlayer.cancelled == [11, 12], netlayer.cancelled
    assert not loop._dials, "a failed cancel left a dial registered"
    for dial in (first, second):
        assert isinstance(dial.exception(), GlowcapError), "a failed cancel left a dial unsettled"
    assert loop.failure is refusal, "the failed cancel did not become the loop failure"

    # Cancelling a dial through its only caller: the failed cancel replaces the
    # cancellation, because the caller has no other way to see it, and the
    # netlayer is still closed.
    import os

    from glowcap import _iroh_async

    read_end, write_end = os.pipe()

    class DialNetlayer(Netlayer):
        closed = False

        last = None

        @classmethod
        async def open(cls, _config):
            cls.last = cls()
            return cls.last

        def readiness_fd(self):
            return read_end

        async def close(self):
            self.closed = True

    original = _iroh_async.IrohNetlayer
    _iroh_async.IrohNetlayer = DialNetlayer
    try:
        task = asyncio.ensure_future(_iroh_async._open_byte_channel("node", "", 0))
        await asyncio.sleep(0.01)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            raise AssertionError("a failed cancel was lost behind the dial's cancellation") from None
        except RuntimeError as observed:
            assert observed is refusal, "the dial raised something other than the cancel's failure"
    finally:
        _iroh_async.IrohNetlayer = original
        os.close(read_end)
        os.close(write_end)
    # The owner's close() cancels the still-registered dial once more; it cannot raise.
    assert set(DialNetlayer.last.cancelled) == {1}, DialNetlayer.last.cancelled
    assert DialNetlayer.last.closed, "a failed cancel left the netlayer open"


async def _iroh_interrupted_close_settles_every_dial() -> None:
    from glowcap.iroh import _IrohLoop

    class Netlayer:
        def __init__(self):
            self.cancelled = []

        def cancel_connect(self, request_id):
            self.cancelled.append(request_id)
            if len(self.cancelled) == 1:
                raise KeyboardInterrupt

    netlayer = Netlayer()
    loop = _IrohLoop(netlayer)
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    try:
        loop.close()
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("the interrupt did not reach the caller of close()")
    assert first.done() and second.done(), "an interrupted close left a dial unsettled"
    assert not loop._dials, "an interrupted close left a dial registered"
    first.exception()
    second.exception()


async def _iroh_interrupt_in_a_connection_close_settles_every_dial() -> None:
    from glowcap.iroh import _IrohLoop

    class Netlayer:
        def cancel_connect(self, _request_id):
            return None

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise KeyboardInterrupt

    loop = _IrohLoop(Netlayer())
    loop.register(Connection())
    first = asyncio.get_running_loop().create_future()
    second = asyncio.get_running_loop().create_future()
    loop._dials[11] = first
    loop._dials[12] = second
    try:
        loop.close()
    except KeyboardInterrupt:
        pass
    else:
        raise AssertionError("the interrupt did not reach the caller of close()")
    assert first.done() and second.done(), "an interrupt in a connection close left a dial unsettled"
    assert not loop._dials, "an interrupt in a connection close left a dial registered"
    first.exception()
    second.exception()


async def _iroh_transport_close_releases_the_netlayer_after_a_failure() -> None:
    from glowcap._iroh_async import _IrohLoop, _IrohTransport

    first_failure = RuntimeError("connection close refused")
    second_failure = RuntimeError("loop close refused")

    class Netlayer:
        released = 0

        def _start_close_task(self):
            self.released += 1

    class Connection:
        def key(self):
            return 7

        def close(self):
            raise first_failure

    class Loop(_IrohLoop):
        closed_calls = 0

        def close(self, failure=None):
            self.closed_calls += 1
            raise second_failure

    netlayer = Netlayer()
    loop = Loop(object())
    transport = _IrohTransport(Connection(), loop, netlayer, owns_loop=True)
    try:
        transport.close()
    except RuntimeError as observed:
        assert observed is first_failure, "close raised something other than its first failure"
    else:
        raise AssertionError("a failed close was swallowed")
    assert loop.closed_calls == 1, "a failed connection close skipped closing the loop"
    assert netlayer.released == 1, "a failed close left the netlayer unreleased"


async def _local_tell_failure_belongs_to_host() -> None:
    from glowcap._trampoline import _BehaviorEntry, _tell_local

    failure = RuntimeError("local tell behavior failed")

    def fail(_verb, _args):
        raise failure

    host = Host()
    session = type("LocalTellSession", (), {"host": host})()
    ctx = host._register_behavior(_BehaviorEntry(run=fail, resolve_local=None))
    try:
        await _tell_local(session, ctx, "notify", [])
        failures = host.take_failures()
        assert len(failures) == 1, failures
        retained = failures[0]
        assert retained.operation == "tell.behavior", retained
        assert retained.scope_id > 0, retained
        assert retained.primary_name == "RuntimeError", retained
        assert retained.primary_message == str(failure), retained
    finally:
        host._unregister_behavior(ctx)
        await host.close()


def _ffi_finalizer_failure_is_nonfatal_and_observable() -> None:
    one_slot = _RuntimeFailureQueue(1)
    one_slot.record(FailureLayer.BINDING, "x" * 600, RuntimeError("first"))
    one_slot.record(FailureLayer.BINDING, "second", RuntimeError("second"))
    bounded = one_slot.claim()
    assert len(bounded) == 1 and bounded[0].dropped_before == 1, bounded
    assert bounded[0].truncated_fields == 0, bounded

    text_queue = _RuntimeFailureQueue(1)
    text_queue.record(FailureLayer.BINDING, "x" * 600, RuntimeError("unretained"))
    truncated = text_queue.claim()[0]
    assert len(truncated.operation.encode()) <= DEFAULT_FAILURE_PAYLOAD_CAP, truncated
    assert truncated.truncated_fields & FAILURE_TRUNCATED_OPERATION, truncated

    unicode_queue = _RuntimeFailureQueue(1)
    unicode_queue.record(FailureLayer.BINDING, "☃" * 600, RuntimeError("unretained"))
    unicode_truncated = unicode_queue.claim()[0]
    assert len(unicode_truncated.operation.encode()) <= DEFAULT_FAILURE_PAYLOAD_CAP, unicode_truncated
    assert "�" not in unicode_truncated.operation, unicode_truncated

    typed_queue = _RuntimeFailureQueue(1)
    typed_primary = GlowcapError(ERR_IO, "primary")
    typed_secondary = GlowcapError(ERR_INTERNAL, "cleanup")
    _retain_cleanup_failure(typed_primary, typed_secondary)
    typed_queue.record(FailureLayer.TRANSPORT, "listener.close", typed_primary)
    typed = typed_queue.claim()[0]
    assert typed.primary_result == ERR_IO, typed
    assert typed.secondary_result == ERR_INTERNAL, typed
    assert typed.secondary_count == 1, typed
    assert typed.secondary_name == "GlowcapError", typed
    assert typed.secondary_message == str(typed_secondary), typed

    malformed_queue = _RuntimeFailureQueue(1)

    class MalformedError(RuntimeError):
        secondary_count = 3
        secondary = ()

    malformed = MalformedError("foreign exception with contradictory metadata")
    malformed_queue.record(FailureLayer.APPLICATION_OBSERVER, "observer", malformed)
    normalized = malformed_queue.claim()[0]
    assert normalized.secondary_count == 0, normalized
    assert normalized.secondary_result == 0, normalized
    assert normalized.secondary_name == "", normalized

    glowcap.take_runtime_failures()
    explicit_failure = RuntimeError("explicit FFI release failed")
    release_failure = RuntimeError("explicit FFI release cleanup failed")

    def fail_shutdown(_raw) -> None:
        raise explicit_failure

    def fail_release(_raw) -> None:
        raise release_failure

    explicit = FfiHandle(object(), fail_release, fail_shutdown, label="explicit-test")
    try:
        explicit.close()
    except BaseException as observed:
        assert observed is explicit_failure, "explicit release replaced its failure"
    else:
        raise AssertionError("explicit FFI release failure disappeared")
    assert explicit.terminal_failures == (explicit_failure, release_failure), explicit.terminal_failures
    try:
        explicit.close()
    except BaseException as observed:
        assert observed is explicit_failure, "repeated close replaced its first failure"
    else:
        raise AssertionError("repeated explicit close forgot its failure")
    assert not glowcap.take_runtime_failures(), "explicit close leaked into finalizer diagnostics"

    finalizer_failure = RuntimeError("finalizer FFI release failed")

    def fail_finalizer(_raw) -> None:
        raise finalizer_failure

    abandoned = FfiHandle(object(), fail_finalizer, label="finalizer-test")
    del abandoned
    gc.collect()
    diagnostics = glowcap.take_runtime_failures()
    assert len(diagnostics) == 1, diagnostics
    assert diagnostics[0].operation == "finalizer-test.finalize", diagnostics
    assert diagnostics[0].primary_name == "RuntimeError", diagnostics
    assert diagnostics[0].primary_message == str(finalizer_failure), diagnostics

    reports = []

    class FinalizerContext:
        def _report_failure(self, **report) -> None:
            reports.append(report)

        def _release_handle(self) -> None:
            pass

    refused_state = _driver_finalizer._DriverFinalizerState(123, FinalizerContext())
    original_release = _driver_finalizer._driver.glowcap_driver_release
    attempts = 0
    refused_name = ctypes.create_string_buffer(b"RefusedDriverRelease")
    cleanup_name = ctypes.create_string_buffer(b"ReleaseRollbackFailed")

    def refuse_once(_handle, out) -> int:
        nonlocal attempts
        attempts += 1
        if attempts != 1:
            return 0
        failure = ctypes.cast(out, ctypes.POINTER(_DriverFailure)).contents
        failure.primary_result = ERR_INVALID_ARGUMENT
        failure.primary_name = ctypes.addressof(refused_name)
        failure.primary_name_len = len(refused_name.value)
        failure.secondary_result = ERR_IO
        failure.secondary_count = 2
        failure.secondary_name = ctypes.addressof(cleanup_name)
        failure.secondary_name_len = len(cleanup_name.value)
        return ERR_INVALID_ARGUMENT

    _driver_finalizer._driver.glowcap_driver_release = refuse_once
    try:
        _driver_finalizer._release_driver_finalizer_state(refused_state)
        assert refused_state.handle is not None, "refused final release lost its FFI lease"
        assert len(reports) == 1, reports
        assert reports[0]["operation"] == "driver-loop.finalize.release", reports
        assert reports[0]["primary_result"] == ERR_INVALID_ARGUMENT, reports
        assert reports[0]["primary_name"] == "RefusedDriverRelease", reports
        assert reports[0]["secondary_name"] == "ReleaseRollbackFailed", reports
        assert reports[0]["secondary_count"] == 2, reports
        # A public Host construction is an ordinary safe runtime boundary; it
        # drains the claimed driver-finalizer batch without a private retry.
        boundary = Host()
        asyncio.run(boundary.close())
        assert refused_state.handle is None, "successful retry retained the FFI lease"
        assert len(reports) == 1, "release retry duplicated its diagnostic"
    finally:
        _driver_finalizer._driver.glowcap_driver_release = original_release
        with _driver_finalizer._deferred_driver_finalizers_lock:
            if refused_state in _driver_finalizer._deferred_driver_finalizers:
                _driver_finalizer._deferred_driver_finalizers.remove(refused_state)

    consumed_state = _driver_finalizer._DriverFinalizerState(456, FinalizerContext())
    consumed_name = ctypes.create_string_buffer(b"ConsumedDriverRelease")

    def consumed_failure(_handle, out) -> int:
        failure = ctypes.cast(out, ctypes.POINTER(_DriverFailure)).contents
        failure.primary_result = ERR_IO
        failure.primary_name = ctypes.addressof(consumed_name)
        failure.primary_name_len = len(consumed_name.value)
        return -ERR_IO

    _driver_finalizer._driver.glowcap_driver_release = consumed_failure
    try:
        _driver_finalizer._release_driver_finalizer_state(consumed_state)
        assert consumed_state.handle is None, "consumed release failure retained a dangling lease"
        assert len(reports) == 2, reports
        assert reports[1]["primary_result"] == ERR_IO, reports
        with _driver_finalizer._deferred_driver_finalizers_lock:
            assert consumed_state not in _driver_finalizer._deferred_driver_finalizers
    finally:
        _driver_finalizer._driver.glowcap_driver_release = original_release

    glowcap.take_runtime_failures()
    original = RuntimeError("observer failed")
    recorder = RuntimeError("Context recorder failed")

    class BrokenContext:
        def _report_failure(self, **_kwargs) -> None:
            raise recorder

    owner = type("BrokenDiagnosticOwner", (), {"_context": BrokenContext(), "_diagnostic_id": 17})()
    _host_module.Host._record_callerless_failure(owner, "trace.sink", original)
    fallback = glowcap.take_runtime_failures()
    assert len(fallback) == 2, fallback
    assert fallback[0].operation == "trace.sink", fallback
    assert fallback[0].layer is FailureLayer.APPLICATION_OBSERVER, fallback
    assert fallback[0].primary_message == str(original), fallback
    assert fallback[1].operation == "trace.sink.diagnostic", fallback
    assert fallback[1].layer is FailureLayer.BINDING, fallback
    assert fallback[1].primary_message == str(recorder), fallback
