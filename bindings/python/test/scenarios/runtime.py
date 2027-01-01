"""The managed-runtime harness the scenarios run inside, and the driver's
connector installation, dial cancellation and completion failures."""

from __future__ import annotations

import asyncio
from contextvars import ContextVar

from glowcap import BreakCause, BreakOrigin, BreakReason, GlowcapError, Host, Locator, Runtime, tcp
from glowcap._constants import BREAK_CONTEXT_FETCH, TRANSPORT_CLEAR_KEYED_TCP, TRANSPORT_NOISE_TCP, TRANSPORT_TCP
from glowcap._transport import Connector

_scenario_runtimes: ContextVar[list[Runtime] | None] = ContextVar("scenario_runtimes", default=None)


def run_managed(awaitable):
    """Run one async scenario and cross every Runtime teardown barrier."""

    async def scoped():
        runtimes: list[Runtime] = []
        token = _scenario_runtimes.set(runtimes)
        try:
            return await awaitable
        finally:
            try:
                await asyncio.gather(*(runtime.close() for runtime in reversed(runtimes)))
            finally:
                _scenario_runtimes.reset(token)

    return asyncio.run(scoped())


# The profile each test locator's transport needs.
_PROFILE_FOR_TRANSPORT = {
    TRANSPORT_TCP: tcp.plain,
    TRANSPORT_CLEAR_KEYED_TCP: tcp.clear_keyed,
    TRANSPORT_NOISE_TCP: tcp.noise,
}


async def tcp_connect(partner, **kwargs):
    """Open one managed TCP runtime for this scenario."""
    host = kwargs.pop("host", None)
    # An adopted Host already has its codec, and Runtime refuses a second one.
    codec = kwargs.pop("codec", "syrup" if host is None else None)
    timeout = kwargs.pop("handshake_timeout_ms", None)
    runtime = await Runtime.open(
        providers=[tcp.provider(tcp.Config(profiles=(_PROFILE_FOR_TRANSPORT[partner.transport],)))],
        adopt_host=host,
        codec=codec,
        handshake_timeout_ms=timeout if timeout is not None else 10_000,
    )
    try:
        session = await runtime.connect(partner)
    except BaseException:
        await runtime.close()
        raise
    runtimes = _scenario_runtimes.get()
    if runtimes is None:
        await runtime.close()
        raise RuntimeError("tcp_connect must run inside run_managed")
    runtimes.append(runtime)
    return session


async def _connector_install_is_transactional() -> None:
    """A conflicting later symbol cannot publish an earlier connector."""
    host = Host()

    def never(_host, _locator, _timeout, _introducer, _pending_dial):
        return None

    first = Connector((TRANSPORT_TCP, TRANSPORT_CLEAR_KEYED_TCP), never)
    second = Connector((TRANSPORT_NOISE_TCP, TRANSPORT_TCP), never)
    try:
        try:
            host.install_connectors((first, second))
        except GlowcapError:
            pass
        else:
            raise AssertionError("conflicting connector set was accepted")
        assert host._connector_for(TRANSPORT_TCP) is None
        assert host._connector_for(TRANSPORT_CLEAR_KEYED_TCP) is None
        assert host._connector_for(TRANSPORT_NOISE_TCP) is None
    finally:
        await host.close()


async def _cancelled_dial_does_not_report_failure() -> None:
    """Core-selected cancellation is acknowledged only by the CANCEL_DIAL arm."""
    import glowcap._dial as dial_module

    started = asyncio.Event()
    failures = 0

    class HostStub:
        released = False
        raw = 1

        def dial_cancel_requested(self, _ticket, _route_index) -> bool:
            return True

    class OwnedLocatorStub:
        def __enter__(self):
            return self

        def __exit__(self, *_exc) -> None:
            pass

        def value(self):
            return Locator("cancel-test", "peer", {})

    def pending_dial(*_args) -> int:
        return 0

    def no_introducer(*_args) -> int:
        return 0

    def dial_failed(*_args) -> int:
        nonlocal failures
        failures += 1
        return 0

    async def blocked_dial(*_args):
        started.set()
        await asyncio.Event().wait()

    original_pending = dial_module._host.glowcap_host_pending_dial
    original_introducer = dial_module._host.glowcap_host_pending_dial_introducer
    original_failed = dial_module._host.glowcap_host_dial_failed
    original_clone = dial_module._OwnedLocator.__dict__["clone_view"]
    original_dial = dial_module.dial_exporter
    dial_module._host.glowcap_host_pending_dial = pending_dial
    dial_module._host.glowcap_host_pending_dial_introducer = no_introducer
    dial_module._host.glowcap_host_dial_failed = dial_failed
    setattr(dial_module._OwnedLocator, "clone_view", classmethod(lambda _cls, _view: OwnedLocatorStub()))
    dial_module.dial_exporter = blocked_dial
    try:
        task = asyncio.create_task(dial_module.run_dial_ticket(HostStub(), 7, 0))
        await asyncio.wait_for(started.wait(), 1)
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass
        else:
            raise AssertionError("dial cancellation did not propagate")
        assert failures == 0, "cancelled dial reported dial_failed"
    finally:
        dial_module._host.glowcap_host_pending_dial = original_pending
        dial_module._host.glowcap_host_pending_dial_introducer = original_introducer
        dial_module._host.glowcap_host_dial_failed = original_failed
        setattr(dial_module._OwnedLocator, "clone_view", original_clone)
        dial_module.dial_exporter = original_dial


async def _cancelled_connector_dependency_settles_its_dial(cancel_worker: bool = False) -> None:
    host = Host()
    locator = Locator(TRANSPORT_TCP, "127.0.0.1:9012", {})
    started = asyncio.Event()
    transport = asyncio.get_running_loop().create_future()
    executor = asyncio.get_running_loop().create_future()

    async def connect(_host, _locator, _budget, _introducer, _attempt):
        executor.set_result(asyncio.current_task())
        started.set()
        return await transport

    host.install_connectors((Connector((TRANSPORT_TCP,), connect),))
    try:
        async with asyncio.timeout(2):
            first = asyncio.create_task(host.fetch_at(locator, "first"))
            await started.wait()
            second = asyncio.create_task(host.fetch_at(locator, "second"))
            cancelled = await executor if cancel_worker else transport
            asyncio.get_running_loop().call_soon(cancelled.cancel, "unreadable path: \udcfe")
            failures = await asyncio.gather(first, second, return_exceptions=True)
            for failure in failures:
                assert isinstance(failure, GlowcapError), failure
                assert failure.is_exporter_unreachable(), failure
    finally:
        await host.close()


async def _unrenderable_connector_failure_settles_its_dial() -> None:
    from glowcap import _dial as dial_module

    class Refusal(Exception):
        def __str__(self) -> str:
            raise asyncio.CancelledError

    async def connect(*_args):
        raise Refusal

    host = Host()
    host.install_connectors((Connector((TRANSPORT_TCP,), connect),))
    original_report = dial_module._host.glowcap_host_dial_failed
    reports = 0

    def report(*args):
        nonlocal reports
        reports += 1
        if reports == 1:
            asyncio.get_running_loop().call_soon(asyncio.current_task().cancel)
            return dial_module._abi.ERR_INTERNAL
        return original_report(*args)

    dial_module._host.glowcap_host_dial_failed = report
    try:
        async with asyncio.timeout(2):
            try:
                await host.fetch_at(Locator(TRANSPORT_TCP, "127.0.0.1:9012", {}), "wanted")
            except GlowcapError as error:
                assert error.is_exporter_unreachable(), error
            else:
                raise AssertionError("the connector refusal resolved")
        assert reports == 2, "the refused report must be submitted again"
    finally:
        dial_module._host.glowcap_host_dial_failed = original_report
        await host.close()


async def _driver_completion_preserves_failure_category() -> None:
    from glowcap import _constants
    from glowcap._host_action_gen import Fail
    from glowcap._loop import DriverLoop, LoopEvent

    loop = DriverLoop.__new__(DriverLoop)
    loop._wrapper = None
    failure = asyncio.get_running_loop().create_future()
    loop._completions = {9: failure}
    loop._dispatch(
        LoopEvent(
            _constants.DRIVER_EVENT_COMPLETION,
            _constants.ERR_CLOSED,
            0,
            0,
            0,
            0,
            None,
            primary_name="closed by owner",
            settled_ok=False,
            decoded=Fail(9, _constants.ERR_CLOSED, (0, 0, 0), "closed by owner"),
        )
    )
    try:
        await failure
    except GlowcapError as error:
        assert error.code == _constants.ERR_CLOSED, error
    else:
        raise AssertionError("failed driver completion resolved successfully")


async def _missing_connector_retains_cause() -> None:
    host = Host()
    try:
        try:
            await host.enliven("ocapn://127.0.0.1%3A1.tcp/s/c3Zj")
        except GlowcapError as error:
            assert error.cause == BreakCause(
                BreakOrigin.LOCAL, BreakReason.TRANSPORT_UNAVAILABLE, BREAK_CONTEXT_FETCH
            ), error
            assert error.is_exporter_unreachable(), error
            assert str(error).count("ExporterUnreachable") == 1, error
        else:
            raise AssertionError("missing connector did not break the enliven")
    finally:
        await host.close()
