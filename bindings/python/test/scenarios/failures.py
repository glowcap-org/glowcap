"""FFI failure observability: stale archives refuse before use, release
refusals stay owned, async close and settlement failures reach their Host
seam, finalizer and allocator-callback exceptions stay nonfatal."""

from __future__ import annotations

import asyncio
import ctypes
import gc
import threading
from contextvars import ContextVar

import glowcap
import glowcap._action as _action_module
import glowcap._driver.finalizer as _driver_finalizer
import glowcap._host as _host_module
from glowcap import FailureLayer, GlowcapError, Host, Runtime, tcp
from glowcap._action import _answer_gift_id, _Handlers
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
    ERR_CLOSED,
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
from glowcap._ffi import FfiHandle, _ChildRetiringNetlayer, _TransportChild
from glowcap._ffi_driver import _DriverFailure
from glowcap._host_action_gen import NeedGiftId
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


async def _integers_too_wide_for_their_c_field_are_refused() -> None:
    from glowcap.tcp import Keepalive, StreamOptions, TcpNetlayer

    def refused(make) -> None:
        try:
            make()
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("an integer its C field cannot hold was accepted")

    # Without the check each of these wraps: -1 becomes the widest limit and
    # port 65536 + n becomes port n.
    refused(lambda: Host(local_turn_budget=-1))
    refused(lambda: Host(frame_cap=-1))
    refused(lambda: Host(frame_cap=True))
    with TcpNetlayer() as netlayer:
        refused(lambda: netlayer.listen("127.0.0.1", 65536 + 9))
        refused(lambda: netlayer.connect("127.0.0.1", -1))
        refused(lambda: netlayer.connect("127.0.0.1", 9, max_frame_bytes=-1))
        keepalive = StreamOptions(Keepalive(idle_seconds=-1, interval_seconds=1, count=1))
        refused(lambda: netlayer.connect("127.0.0.1", 9, options=keepalive))
    async with Host() as host:
        refused(lambda: host.set_session_limits(max_sessions=1 << 64))
        refused(lambda: host.set_ingress_limits(max_pending_turns=0, max_pending_bytes=1, max_chunk_bytes=1))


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


async def _a_released_host_refuses_a_gift_id() -> None:
    host = Host()
    await host.close()
    try:
        await _Handlers(host).need_gift_id(NeedGiftId(ticket=1))
    except GlowcapError as refusal:
        assert refusal.code == ERR_CLOSED, refusal
    else:
        raise AssertionError("a released Host accepted a gift id")
    assert host.take_failures() == ()


async def _a_gift_id_that_cannot_be_drawn_is_journaled() -> None:
    """A tell that hands one partner's capability to another has no answer to
    break, so the C Host journals a gift id the binding could not draw."""

    class NoEntropy:
        @staticmethod
        def token_bytes(_size: int) -> bytes:
            raise OSError("entropy unavailable")

    async def accept_all(server) -> None:
        async for session in server:
            session.serve()

    exporter = await tcp.listen("127.0.0.1", 0)
    recipient = await tcp.listen("127.0.0.1", 0)
    accepting = [asyncio.ensure_future(accept_all(server)) for server in (exporter, recipient)]
    # A byte-fed Host draws its own gift ids. A driver would draw them in C.
    host = Host()
    runtime = await Runtime.open(adopt_host=host, connectors=[tcp.connector()], handshake_timeout_ms=10_000)
    drawn = _action_module.secrets
    try:
        held = []
        for server in (exporter, recipient):
            server.host.publish("cap", lambda _verb, _args: None)
            session = await runtime.connect(tcp.locator("127.0.0.1", server.port))
            session.serve()
            held.append((session, await session.fetch("cap")))
        (_, gift), (to_recipient, target) = held
        _action_module.secrets = NoEntropy
        await to_recipient.tell(target, "keep", [gift])
        failures = ()
        async with asyncio.timeout(10):
            while not failures:
                await asyncio.sleep(0.01)
                failures = host.take_failures()
        assert [failure.operation for failure in failures] == ["handoff.gift"], failures
        assert failures[0].layer is FailureLayer.CORE, failures
        assert failures[0].primary_name == "EntropyUnavailable", failures
    finally:
        _action_module.secrets = drawn
        await runtime.close()
        for task in accepting:
            task.cancel()
        await recipient.close()
        await exporter.close()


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


def _interrupt_during_lease_join_still_releases_once() -> None:
    events = []
    interrupt = KeyboardInterrupt()
    handle = FfiHandle(object(), lambda _: events.append("release"), lambda _: events.append("shutdown"))
    lease = handle.lease()

    class InterruptedWait(threading.Condition):
        def wait(self, timeout=None):
            # The last user returned its lease, but the closer wakes on a signal.
            events.append("return lease")
            lease.__exit__(None, None, None)
            raise interrupt

    handle._condition = InterruptedWait()
    lease.__enter__()
    for _ in range(2):
        try:
            handle.close()
        except KeyboardInterrupt as error:
            assert error is interrupt
        else:
            raise AssertionError("close lost the interrupt")
        assert events == ["shutdown", "return lease", "release"], events


def _netlayer_joins_children_after_failure() -> None:
    events = []
    failure = RuntimeError("child shutdown")
    parent = _ChildRetiringNetlayer()
    parent._ffi = FfiHandle(object(), lambda _: events.append("parent"))
    parent._init_children()

    def shutdown(_) -> None:
        raise failure

    children = [_TransportChild(), _TransportChild()]
    for child in children:
        child._ffi = FfiHandle(object(), lambda _: events.append("child"), shutdown)
        child._attach(parent)
    for _ in range(2):
        try:
            parent.release()
        except RuntimeError as error:
            assert error is failure
        else:
            raise AssertionError("the parent lost its child failure")
        assert events == ["child", "child", "parent"], events


def _parent_release_waits_for_a_collected_child() -> None:
    order: list[str] = []
    releasing = threading.Event()
    finish = threading.Event()

    def release_child(_raw) -> None:
        releasing.set()
        assert finish.wait(5)
        order.append("child")

    parent = FfiHandle(object(), lambda _raw: order.append("parent"), label="parent")
    child = FfiHandle(object(), release_child, label="child", parent=parent)
    # A collected child runs this finalizer on whichever thread dropped it,
    # after its owner can no longer find it.
    finalizer = threading.Thread(target=child._finalizer)
    finalizer.start()
    assert releasing.wait(5)
    closer = threading.Thread(target=parent.close)
    closer.start()
    closer.join(0.2)
    assert order == [], f"the parent was released under its child: {order}"
    finish.set()
    finalizer.join(5)
    closer.join(5)
    assert order == ["child", "parent"], order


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
