"""Runtime setup, ownership transfer and cancellation at admission."""

from __future__ import annotations

import asyncio

import glowcap._loop as _loop_module
from glowcap import GlowcapError, Host, Locator, PendingWork, Runtime, tcp
from glowcap._constants import ERR_CLOSED, ERR_INTERNAL, ERR_INVALID_ARGUMENT, ERR_IO, TRANSPORT_TCP
from glowcap._errors import _retain_cleanup_failure, _retain_terminal_failure
from glowcap._lifecycle import _close_options
from glowcap._server import _rollback_listener_construction
from glowcap._transport import Connector, Provider


async def is_transactional() -> None:
    """Failed Runtime setup releases only resources it already owns."""

    original_take_host = _loop_module._driver.glowcap_driver_take_host
    original_host_release = _loop_module._host.glowcap_host_release
    release_calls = 0

    def refuse_take_host(_host, _options, _out) -> int:
        return ERR_INVALID_ARGUMENT

    def release_then_report_failure(raw) -> int:
        nonlocal release_calls
        release_calls += 1
        assert original_host_release(raw) == 0
        return -ERR_IO

    _loop_module._driver.glowcap_driver_take_host = refuse_take_host
    _loop_module._host.glowcap_host_release = release_then_report_failure
    try:
        try:
            _loop_module.DriverLoop.open()
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
            assert error.secondary_count == 1, error.secondary
            assert len(error.secondary) == 1, error.secondary
            assert isinstance(error.secondary[0], GlowcapError), error.secondary
            assert error.secondary[0].code == ERR_IO, error.secondary
        else:
            raise AssertionError("failed driver adoption opened a loop")
        assert release_calls == 1, release_calls
    finally:
        _loop_module._driver.glowcap_driver_take_host = original_take_host
        _loop_module._host.glowcap_host_release = original_host_release

    async with Host() as managed_host:
        assert not managed_host.released
    assert managed_host.released, "Host async context did not cross its close barrier"

    async def never(_host, _locator, _timeout, _introducer, _pending_dial):
        raise AssertionError("the failed connector must never be dialed")

    connector = Connector(("runtime-test",), never)

    retryable = await Runtime.open(connectors=[connector])
    try:
        await retryable.close(grace_ms=1)
    except GlowcapError as error:
        assert error.code == ERR_INVALID_ARGUMENT, error
    else:
        raise AssertionError("Runtime accepted grace for cancel close")
    await retryable
    await retryable.close()
    for operation in (lambda: retryable, lambda: retryable.connect(Locator("runtime-test", "peer", {}))):
        try:
            await operation()
        except GlowcapError as error:
            assert error.code == ERR_CLOSED, error
        else:
            raise AssertionError("closed Runtime admitted another operation")

    grace_host = Host()
    try:
        maximum = _close_options(PendingWork.FINISH, 0xFFFF_FFFF)
        assert maximum.grace_ms == 0xFFFF_FFFF
        for refused in (lambda: _close_options(PendingWork.FINISH), lambda: _close_options(PendingWork.FINISH, 0.02)):
            try:
                refused()
            except GlowcapError as error:
                assert error.code == ERR_INVALID_ARGUMENT, error
            else:
                raise AssertionError("FINISH close accepted a missing or non-integer grace_ms")
        try:
            await grace_host.close(pending=PendingWork.FINISH, grace_ms=10**10_000)
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("Host accepted a grace value outside the C range")
        assert not grace_host.released, "invalid grace closed the Host"
    finally:
        await grace_host.close()

    original_install = Host.install_connectors
    original_close = Host.close
    created: list[Host] = []
    adopted_host = None
    setup_failure = GlowcapError(ERR_INVALID_ARGUMENT, "synthetic connector install failure")
    cleanup_failure = RuntimeError("synthetic failed-open cleanup failure")

    retained_primary = GlowcapError(ERR_INVALID_ARGUMENT, "synthetic primary")
    retained_cleanup = GlowcapError(ERR_IO, "synthetic cleanup")
    assert _retain_cleanup_failure(retained_primary, retained_cleanup) is retained_primary
    assert retained_primary.secondary == (retained_cleanup,)
    assert retained_primary.secondary_count == 1

    rollback_primary = GlowcapError(ERR_INVALID_ARGUMENT, "listener setup failed")
    listener_cleanup = GlowcapError(ERR_IO, "listener cleanup failed")
    loop_cleanup = GlowcapError(ERR_INTERNAL, "loop cleanup failed")
    cleanup_order: list[str] = []

    class FailedListener:
        def close(self) -> None:
            cleanup_order.append("listener")
            raise listener_cleanup

    class FailedLoop:
        def close(self) -> None:
            cleanup_order.append("loop")
            raise loop_cleanup

    assert _rollback_listener_construction(rollback_primary, FailedLoop(), FailedListener(), True) is rollback_primary
    assert cleanup_order == ["listener", "loop"]
    assert rollback_primary.secondary == (listener_cleanup, loop_cleanup)
    assert rollback_primary.secondary_count == 2

    retained_occurrences: list[BaseException] = []
    occurrence_count = 0
    for index in range(65):
        occurrence_count = _retain_terminal_failure(
            retained_occurrences, occurrence_count, RuntimeError(f"occurrence {index}")
        )
    assert len(retained_occurrences) == 64
    assert occurrence_count == 65
    assert _retain_terminal_failure(retained_occurrences, occurrence_count, retained_occurrences[0]) == 65
    overflow = RuntimeError("unretained overflow")
    occurrence_count = _retain_terminal_failure(retained_occurrences, occurrence_count, overflow)
    occurrence_count = _retain_terminal_failure(retained_occurrences, occurrence_count, overflow)
    assert occurrence_count == 67
    assert len(retained_occurrences) == 64
    saturated = (1 << 32) - 1
    assert _retain_terminal_failure(retained_occurrences, saturated, overflow) == saturated

    def fail_install(host, _connectors) -> None:
        created.append(host)
        raise setup_failure

    async def fail_after_close(host, *args, **kwargs) -> None:
        await original_close(host, *args, **kwargs)
        raise cleanup_failure

    setattr(Host, "install_connectors", fail_install)
    try:
        runtime = Runtime.open(connectors=[connector])
        setattr(Host, "close", fail_after_close)
        try:
            await runtime
        except GlowcapError as error:
            assert error is setup_failure, "Runtime replaced its setup failure"
        else:
            raise AssertionError("failed connector installation opened a Runtime")
        finally:
            setattr(Host, "close", original_close)
        assert len(created) == 1
        assert created[0].released, "a newly created Host survived failed open"
        assert runtime._host is None, "failed open published a Host before commit"
        assert runtime.terminal_failures == (setup_failure, cleanup_failure), runtime.terminal_failures

        adopted_host = Host()
        adopted = Runtime.open(adopt_host=adopted_host, connectors=[connector])
        try:
            await adopted
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("failed adopted connector installation opened a Runtime")
        assert not adopted_host.released, "failed open released an adopted Host before transfer"
        assert adopted._host is None, "failed adopted open published a Host before commit"
    finally:
        setattr(Host, "install_connectors", original_install)
        setattr(Host, "close", original_close)
        if adopted_host is not None and not adopted_host.released:
            await adopted_host.close()

    async def fail_provider(_loop) -> None:
        raise GlowcapError(ERR_INVALID_ARGUMENT, "synthetic provider install failure")

    created_provider_loop = None

    async def fail_created_provider(loop) -> None:
        nonlocal created_provider_loop
        created_provider_loop = loop
        raise GlowcapError(ERR_INVALID_ARGUMENT, "synthetic provider install failure")

    created_runtime = Runtime.open(providers=[Provider(fail_created_provider)])
    try:
        await created_runtime
    except GlowcapError as error:
        assert error.code == ERR_INVALID_ARGUMENT, error
    else:
        raise AssertionError("failed provider installation opened a Runtime")
    assert created_provider_loop is not None
    assert created_provider_loop._released, "failed provider setup returned before its created loop released"
    for _ in range(2):
        try:
            await created_runtime.close()
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("failed Runtime close forgot its opening failure")

    supplied = Host()
    runtime = Runtime.open(adopt_host=supplied, providers=[Provider(fail_provider)])
    try:
        try:
            await runtime
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("failed provider installation opened a Runtime")
        assert not supplied.released, "failed provider setup released the caller-owned Host"
        assert supplied.driver_loop is not None, "failed provider setup discarded the adopted loop"
        assert runtime._host is None, "failed provider setup published a Host"
        retry = Runtime.open(adopt_host=supplied, providers=[tcp.provider()])
        await retry
        await retry.close()
    finally:
        if not supplied.released:
            await supplied.close()

    from glowcap._loop import DriverLoop

    installer_called = False

    async def fail_existing_install(_loop) -> None:
        nonlocal installer_called
        installer_called = True
        raise GlowcapError(ERR_INVALID_ARGUMENT, "synthetic existing-loop install failure")

    existing_host = Host()
    existing_loop = DriverLoop.take_host(existing_host)
    runtime = Runtime.open(adopt_host=existing_host, providers=[Provider(fail_existing_install)])
    try:
        try:
            await runtime
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("failed existing-loop provider installation opened a Runtime")
        assert installer_called, "Runtime bypassed provider installation for an existing driver loop"
        assert not existing_host.released, "failed open released a caller-owned driver loop"
    finally:
        existing_loop.close()


async def options_reach_the_host() -> None:
    """Host options pass through Runtime.open, ``adopt_host`` refuses each one
    by name, and the removed singular keywords are not accepted."""

    def never(_host, _locator, _timeout, _introducer, _pending_dial):
        return None

    connectors = [Connector((TRANSPORT_TCP,), never)]

    runtime = await Runtime.open(connectors=connectors, codec="capnp")
    try:
        assert runtime.host.codec == "capnp", runtime.host.codec
    finally:
        await runtime.close()

    adopted = Host()
    try:
        for option, value in (
            ("seed", bytes(32)),
            ("profile", "glowcap"),
            ("codec", "capnp"),
            ("captp_version", "1.0"),
            ("features", ()),
            ("frame_cap", 1024),
            ("local_turn_budget", 8),
        ):
            try:
                Runtime.open(connectors=connectors, adopt_host=adopted, **{option: value})
            except GlowcapError as error:
                assert error.code == ERR_INVALID_ARGUMENT, error
                assert option in str(error), (option, str(error))
            else:
                raise AssertionError(f"adopt_host accepted the Host option {option}")
    finally:
        await adopted.close()

    for singular in ("provider", "connector"):
        try:
            Runtime.open(**{singular: object()})  # type: ignore[call-overload]
        except TypeError:
            pass
        else:
            raise AssertionError(f"Runtime.open accepted the removed keyword {singular}")


async def frame_cap_zero_is_refused() -> None:
    """``frame_cap`` is a Host option, so the Host's own refusal of a zero cap
    surfaces from the Runtime open, and close reports that same failure."""

    def never(_host, _locator, _timeout, _introducer, _pending_dial):
        return None

    runtime = Runtime.open(connectors=[Connector((TRANSPORT_TCP,), never)], frame_cap=0)
    try:
        await runtime
    except GlowcapError as error:
        assert error.code == ERR_INVALID_ARGUMENT, error
        assert "frame_cap" in str(error), str(error)
    else:
        raise AssertionError("a zero frame_cap opened a Runtime")
    try:
        await runtime.close()
    except GlowcapError as error:
        assert error.code == ERR_INVALID_ARGUMENT, error
    else:
        raise AssertionError("close hid the failed open")


async def cancelled_entry_and_close() -> None:
    """Cancelling either waiter must retire the loop after installation finishes."""
    install_started = asyncio.Event()
    finish_install = asyncio.Event()
    slow_loop = None

    async def slow_install(loop) -> None:
        nonlocal slow_loop
        slow_loop = loop
        install_started.set()
        await finish_install.wait()
        await tcp.provider().install(loop)

    async def cancel_close(*, at_completion: bool) -> None:
        nonlocal slow_loop
        install_started.clear()
        finish_install.clear()
        slow_loop = None
        runtime = Runtime.open(providers=[Provider(slow_install)])
        opening = asyncio.create_task(runtime._ensure_open())
        await install_started.wait()
        closing = asyncio.create_task(runtime.close())
        await asyncio.sleep(0)
        if at_completion:
            # Setup finishes before the cancelled waiter resumes from its shield.
            assert runtime._opening is not None
            runtime._opening.add_done_callback(lambda _: closing.cancel())
        else:
            closing.cancel()
        finish_install.set()
        try:
            await closing
        except asyncio.CancelledError:
            pass
        else:
            raise AssertionError("cancelled Runtime close hid its cancellation")
        await opening
        assert runtime._closed, "cancelled close left its Runtime live"
        assert slow_loop is not None and slow_loop._released, "cancelled close leaked its installed loop"

    # A refused reader registration must leave close free to retry.
    loop = _loop_module.DriverLoop.take_host(Host())
    aio = asyncio.get_running_loop()
    register = aio.add_reader

    supplied = Host()
    refused_loops = []

    def refuse_reader(_fd, callback):
        refused_loops.append(callback.__self__)
        raise OSError("reader unavailable")

    aio.add_reader = refuse_reader
    try:
        try:
            loop.close()
        except OSError as error:
            assert str(error) == "reader unavailable"
        else:
            raise AssertionError("close ignored a refused readiness reader")
        assert loop._aio is None and loop._fd is None, "failed registration published a readiness reader"

        # Installation owns the fresh loop. A supplied Host instead keeps its
        # unarmed loop so a later Runtime can retry the same registration.
        for owner in (supplied, None):
            try:
                await Runtime.open(adopt_host=owner, providers=[tcp.provider()])
            except OSError as error:
                assert str(error) == "reader unavailable"
            else:
                raise AssertionError("setup ignored a refused readiness reader")
    finally:
        aio.add_reader = register
        loop.close()
        await loop.wait_closed()

    manual, adopted, fresh = refused_loops
    assert manual is loop
    async with Runtime.open(adopt_host=supplied, providers=[tcp.provider()]) as retry:
        assert retry.host is supplied
        assert supplied.driver_loop is adopted
        assert adopted._aio is aio, "retry skipped the refused registration"
    assert fresh._released, "failed setup left an unowned driver loop"

    await cancel_close(at_completion=False)
    await cancel_close(at_completion=True)

    # Two callers can await one installation. Cancelling either must leave
    # the other a live Runtime, even if setup finishes in the same turn.
    install_started.clear()
    finish_install.clear()
    shared = Runtime.open(providers=[Provider(slow_install)])
    survivor = asyncio.ensure_future(shared)
    await install_started.wait()
    leaving = asyncio.create_task(shared.__aenter__())
    await asyncio.sleep(0)
    leaving.cancel()
    finish_install.set()
    try:
        await leaving
    except asyncio.CancelledError:
        pass
    else:
        raise AssertionError("the cancelled waiter entered the Runtime")
    try:
        assert await survivor is shared
        assert not shared.host.released, "one cancelled waiter retired the other caller's Host"
    finally:
        await shared.close()

    # A cancelled opener cannot cancel an independent close. A provider
    # already installed on a supplied Host can be reused on retry.
    install_started.clear()
    finish_install.clear()
    supplied = Host()
    adopted_runtime = Runtime.open(adopt_host=supplied, providers=[tcp.provider(), Provider(slow_install)])
    entering_adopted = asyncio.ensure_future(adopted_runtime)
    await install_started.wait()
    closing_adopted = asyncio.create_task(adopted_runtime.close())
    await asyncio.sleep(0)
    entering_adopted.cancel()
    try:
        await entering_adopted
    except asyncio.CancelledError:
        pass
    else:
        raise AssertionError("opener swallowed cancellation")
    await closing_adopted
    assert not supplied.released
    async with Runtime.open(adopt_host=supplied, providers=[tcp.provider()]) as retry:
        assert retry.host is supplied

    # The last waiter interrupts a stalled installer, then joins rollback.
    # Never release finish_install on this path.
    for enter in (lambda runtime: runtime.__aenter__(), lambda runtime: runtime):
        install_started.clear()
        finish_install.clear()
        slow_loop = None
        entered_runtime = Runtime.open(providers=[Provider(slow_install)])
        entering = asyncio.ensure_future(enter(entered_runtime))
        await install_started.wait()
        # Cancel again from inside the Host's release task. At this point
        # setup is over and the entry is the last owner of the close barrier.
        assert slow_loop is not None
        wait_closed = slow_loop.wait_closed
        joined = False

        async def interrupt_release() -> None:
            nonlocal joined
            entering.cancel()
            await wait_closed()
            await asyncio.sleep(0)
            joined = True

        slow_loop.wait_closed = interrupt_release
        # Further cancellations while the entry is retiring change nothing.
        for _ in range(3):
            entering.cancel()
            await asyncio.sleep(0)
        try:
            done, _ = await asyncio.wait((entering,), timeout=5)
            assert done, "last waiter left installation running"
            await entering
        except asyncio.CancelledError:
            pass
        else:
            raise AssertionError("cancelled Runtime entry hid its cancellation")
        finally:
            slow_loop.wait_closed = wait_closed
        assert joined, "cancelled entry returned before its Host finished release"
        assert not entered_runtime.terminal_failures, "waiter cancellation became a terminal failure"
        assert entered_runtime._closed, "cancelled entry left its Runtime live"
        assert slow_loop is not None and slow_loop._released, "cancelled entry leaked its installed loop"

    # A native release can finish before the Host joins its behavior tasks.
    # Cancelling a close waiter in that gap must leave the join observable.
    runtime = await Runtime.open(providers=[tcp.provider()])
    host = runtime.host
    join = host._join_behavior_tasks
    finish = asyncio.Event()
    joined = False

    async def late_join() -> None:
        nonlocal joined
        assert host.released
        closing.cancel()
        await finish.wait()
        await join()
        joined = True

    host._join_behavior_tasks = late_join
    closing = asyncio.create_task(runtime.close())
    try:
        await closing
    except asyncio.CancelledError:
        try:
            await runtime
        except GlowcapError as error:
            assert error.code == ERR_CLOSED, error
        else:
            raise AssertionError("cancelled close reopened a released Host")
    else:
        raise AssertionError("cancelled Runtime close hid its cancellation")
    finally:
        host._join_behavior_tasks = join
        finish.set()
    await runtime.close()
    assert joined, "Runtime.close skipped the retained Host barrier"
    assert not runtime.terminal_failures
