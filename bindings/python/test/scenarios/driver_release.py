"""Live driver release ownership, recurring safe-boundary retries, and
released session handles."""

from __future__ import annotations

import asyncio
import contextlib
import ctypes
from unittest.mock import patch

import glowcap
import glowcap._loop as _loop_module
from glowcap import GlowcapError, Host, Runtime, tcp
from glowcap._constants import (
    DRIVER_EVENT_COMPLETION,
    DRIVER_EVENT_OPEN_FAILED,
    DRIVER_EVENT_OPENED,
    DRIVER_EVENT_SESSION_CLOSED,
    ERR_CLOSED,
    ERR_INTERNAL,
    ERR_INVALID_ARGUMENT,
    ERR_IO,
    WOULD_BLOCK,
    release_result_consumed,
)
from glowcap._ffi_driver import _DriverEvent, _DriverFailure
from glowcap._loop import DriverLoop


def _write_failure(out, code: int, name) -> int:
    failure = ctypes.cast(out, ctypes.POINTER(_DriverFailure)).contents
    failure.primary_result = code
    failure.primary_name = ctypes.addressof(name)
    failure.primary_name_len = len(name.value)
    return code


async def _refused_live_release_retries_at_public_boundary() -> None:
    host = Host()
    loop = DriverLoop.take_host(host)
    original_release = _loop_module._driver.glowcap_driver_release
    refusal_name = ctypes.create_string_buffer(b"RefusedLiveDriverRelease")
    attempts = 0

    def refuse_once(_handle, out) -> int:
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            return _write_failure(out, ERR_INVALID_ARGUMENT, refusal_name)
        return original_release(_handle, out)

    _loop_module._driver.glowcap_driver_release = refuse_once
    try:
        try:
            await host.close()
        except GlowcapError as error:
            assert error.code == ERR_INVALID_ARGUMENT, error
        else:
            raise AssertionError("driver release refusal disappeared from Host.close")
        assert not loop._released, "refusal retired a still-live driver"
        assert not host.released, "refusal retired the adopted Host wrapper"
        assert attempts == 1

        # Host construction is a public outside-turn boundary. It claims one
        # finite retry batch; the successful retry completes the original Host
        # wrapper without waiting for either wrapper to become garbage.
        boundary = Host()
        await boundary.close()
        assert attempts == 2
        assert loop._released
        assert host.released
        assert [failure.code for failure in loop.terminal_failures] == [ERR_INVALID_ARGUMENT]

        another = Host()
        await another.close()
        assert attempts == 2, "completed release remained in the retry queue"
    finally:
        _loop_module._driver.glowcap_driver_release = original_release


async def _deferred_consuming_failure_retires_once_and_stays_ordered() -> None:
    glowcap.take_runtime_failures()
    host = Host()
    loop = DriverLoop.take_host(host)
    original_release = _loop_module._driver.glowcap_driver_release
    refusal_name = ctypes.create_string_buffer(b"RefusedLiveDriverRelease")
    consumed_name = ctypes.create_string_buffer(b"ConsumedLiveDriverRelease")
    attempts = 0

    def refuse_then_consume(_handle, out) -> int:
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            return _write_failure(out, ERR_INVALID_ARGUMENT, refusal_name)
        assert original_release(_handle, out) == 0
        return -_write_failure(out, ERR_IO, consumed_name)

    _loop_module._driver.glowcap_driver_release = refuse_then_consume
    try:
        loop._fail_background(RuntimeError("live driver failed"))
        boundary = Host()
        await boundary.close()
        assert attempts == 2
        assert loop._released and host.released
        assert [failure.code for failure in loop.terminal_failures] == [ERR_INTERNAL, ERR_INVALID_ARGUMENT, ERR_IO]
        assert not glowcap.take_runtime_failures(), "live terminal ownership leaked into process finalizer diagnostics"

        another = Host()
        await another.close()
        assert attempts == 2, "consumed release retried a dangling driver"
    finally:
        _loop_module._driver.glowcap_driver_release = original_release


async def _released_session_handle_never_reenters_the_loop() -> None:
    """A listener accepts a session whose dialer refused the handshake, so the
    session is already closed when the application takes it. Taking it
    releases its handle. Serving it afterwards, and closing the loop, must
    not touch that handle again: the loop once wrapped the freed pointer in a
    second Session that stayed registered, and the loop's close then read the
    partner abort through it."""
    honest = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=bytes([0x72]) * 32)
    designator = honest.designator
    await honest.close()
    squatter = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=bytes([0x73]) * 32)
    try:
        async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.clear_keyed,)))]) as runtime:
            try:
                await asyncio.wait_for(
                    runtime.connect(tcp.clear_keyed.locator(designator, "127.0.0.1", squatter.port)), timeout=10
                )
            except GlowcapError:
                pass
            else:
                raise AssertionError("a dial to the wrong key was accepted")
        accepted = await asyncio.wait_for(squatter.__anext__(), timeout=10)
        try:
            await asyncio.wait_for(accepted.closed(), timeout=10)
        except GlowcapError:
            pass  # tolerant: the refused dialer drops its socket, failing the session
        assert accepted.released, "a closed accepted session kept its handle"
        key = accepted._key
        loop = squatter._driver_loop
        try:
            await asyncio.wait_for(accepted.serve(), timeout=10)
        except GlowcapError as error:
            assert error.code != ERR_INVALID_ARGUMENT, error
        assert squatter.host.get_session(key) is None, "serve wrapped a released handle in a second Session"
        try:
            loop.adopt_session(key)
        except GlowcapError as error:
            assert error.code == ERR_CLOSED, error
        else:
            raise AssertionError("the loop adopted a released session handle")
        assert accepted.partner_abort() is None, "the dialer refused before sending an abort"
    finally:
        await asyncio.wait_for(squatter.close(), timeout=10)


async def _raw_release_of_a_wrapped_handle_retires_its_session() -> None:
    """``session_release`` by raw handle on a handle a Session wraps releases
    it through that Session, so the wrapper retires with its handle and a
    second release is refused before any FFI call reads the pointer."""
    listener = await tcp.clear_keyed.listen("127.0.0.1", 0, seed=bytes([0x74]) * 32)
    try:
        async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.clear_keyed,)))]) as runtime:
            dialed = await asyncio.wait_for(
                runtime.connect(tcp.clear_keyed.locator(listener.designator, "127.0.0.1", listener.port)), timeout=10
            )
            accepted = await asyncio.wait_for(listener.__anext__(), timeout=10)
            key = accepted._key
            loop = listener._driver_loop
            loop.session_release(key)
            assert accepted.released, "a raw release left its Session holding the handle"
            assert listener.host.get_session(key) is None, "a raw release left its Session registered"
            try:
                loop.session_release(key)
            except GlowcapError as error:
                assert error.code == ERR_CLOSED, error
            else:
                raise AssertionError("a second raw release reached the driver")
            await dialed.close()
    finally:
        await asyncio.wait_for(listener.close(), timeout=10)


async def _a_failed_session_release_is_recorded_and_never_repeated(code: int) -> None:
    """The Session retires whether the driver freed its handle or kept it."""
    release = _loop_module._driver.glowcap_driver_session_release
    listener = await tcp.listen("127.0.0.1", 0)
    try:
        async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.plain,)))]) as runtime:
            dialed = await asyncio.wait_for(runtime.connect(tcp.locator("127.0.0.1", listener.port)), timeout=10)
            accepted = await asyncio.wait_for(listener.__anext__(), timeout=10)
            handle = accepted._key
            freed: list[int] = []

            def fail(loop, session) -> int:
                if session.value != handle:
                    return release(loop, session)
                freed.append(session.value)
                if release_result_consumed(code) and len(freed) == 1:
                    assert release(loop, session) == 0
                return code

            _loop_module._driver.glowcap_driver_session_release = fail
            try:
                accepted.close_transport()
                assert accepted.released, "a failed release left its Session open"
                accepted.close_transport()
                assert listener.host.get_session(handle) is None
                await dialed.close()
                await asyncio.sleep(0.05)
                assert freed == [handle], freed
                (failure,) = listener.host.take_failures()
                assert failure.operation == "host.release" and failure.primary_result == -abs(code), failure
                assert accepted.terminal_failures == ()
            finally:
                _loop_module._driver.glowcap_driver_session_release = release
    finally:
        await asyncio.wait_for(asyncio.gather(listener.close(), return_exceptions=True), timeout=10)


async def _a_listener_closes_over_a_session_whose_release_failed(code: int) -> None:
    """No caller holds a session that was never taken, so the Host records its
    failed release and the loop goes on."""
    release = _loop_module._driver.glowcap_driver_session_release
    host = Host()
    listener = await tcp.listen("127.0.0.1", 0, host=host)
    loop = listener._driver_loop
    refused: list[int] = []

    def fail(raw, session) -> int:
        refused.append(session.value)
        if release_result_consumed(code):
            assert release(raw, session) == 0
        return code

    async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.plain,)))]) as runtime:
        await asyncio.wait_for(runtime.connect(tcp.locator("127.0.0.1", listener.port)), timeout=10)
        async with asyncio.timeout(10):
            while not loop._unclaimed_sessions:
                await asyncio.sleep(0.001)
        with patch.object(_loop_module._driver, "glowcap_driver_session_release", fail):
            await asyncio.wait_for(listener.close(), timeout=10)
    assert len(refused) == 1, refused
    recorded = [(failure.operation, failure.primary_result) for failure in host.take_failures()]
    assert recorded == [("host.release", -abs(code))], recorded
    again = await tcp.listen("127.0.0.1", 0, host=host)
    await asyncio.wait_for(again.close(), timeout=10)
    await asyncio.wait_for(host.close(), timeout=10)


async def _failed_listener_stop_still_retires_its_owned_loop() -> None:
    driver = _loop_module._driver
    stop = driver.glowcap_driver_listener_close
    name = ctypes.create_string_buffer(b"ListenerStopFailed")

    def fail_stop(raw, listener, out):
        assert stop(raw, listener, out) == 0
        return _write_failure(out, ERR_IO, name)

    server = await tcp.listen("127.0.0.1", 0)
    loop = server._driver_loop
    try:
        # The first retirement request also fails before admission. A second
        # close must retry it and keep the listener's original failure.
        with (
            patch.object(driver, "glowcap_driver_listener_close", fail_stop),
            patch.object(driver, "glowcap_driver_retire", return_value=ERR_INVALID_ARGUMENT),
        ):
            try:
                await server.close()
            except GlowcapError as error:
                assert error.code == ERR_IO, error
                assert [failure.code for failure in error.secondary] == [ERR_INVALID_ARGUMENT], error.secondary
            else:
                raise AssertionError("server close lost the stop failure")
        try:
            await server.close()
        except GlowcapError as error:
            assert error is server._listener.failure, error
        else:
            raise AssertionError("a later close forgot the stop failure")
        await asyncio.wait_for(loop.wait_closed(), timeout=2)
        assert loop._released
    finally:
        loop.close()
        await asyncio.wait_for(loop.wait_closed(), timeout=2)


async def _events_ahead_of_an_unreadable_one_are_dispatched() -> None:
    """The unreadable event ends the loop. A dial that failed before it still
    raises its own failure."""

    def unknown(event) -> None:
        event.kind = 99

    def undecodable(event) -> None:
        event.kind = DRIVER_EVENT_COMPLETION
        event.action.kind = 99

    for unreadable in (unknown, undecodable):
        host = Host()
        loop = DriverLoop.take_host(host)
        dialing = asyncio.get_running_loop().create_future()
        loop._pending_dials[77] = dialing

        def failed_dial(event) -> None:
            event.kind = DRIVER_EVENT_OPEN_FAILED
            event.operation_id = 77
            event.primary_result = ERR_IO

        with _scripted_events([failed_dial, unreadable]):
            loop._step_background()
        assert isinstance(dialing.exception(), GlowcapError), dialing
        assert dialing.exception().code == ERR_IO, dialing.exception()
        assert loop._terminal_failure is not None and loop._terminal_failure.code == ERR_INTERNAL
        try:
            await asyncio.wait_for(host.close(), timeout=10)
        except GlowcapError as error:
            assert error is loop._terminal_failure, error


async def _a_released_session_is_named_by_no_later_event() -> None:
    """The driver drops the events that name a session it released, so a session
    no dial waits for is released once even when it has already closed."""
    host = Host()
    loop = DriverLoop.take_host(host)
    released: list[int] = []
    script = []

    def opened(event) -> None:
        event.kind = DRIVER_EVENT_OPENED
        event.operation_id = 77
        event.session = 4096

    def closed(event) -> None:
        event.kind = DRIVER_EVENT_SESSION_CLOSED
        event.session = 4096

    def release(_loop, session) -> int:
        released.append(session.value)
        script.clear()
        return 0

    script += [opened, closed]
    with _scripted_events(script), patch.object(_loop_module._driver, "glowcap_driver_session_release", release):
        loop._step_background()
    assert released == [4096], released
    await asyncio.wait_for(host.close(), timeout=10)


@contextlib.contextmanager
def _scripted_events(script):
    """One driver step that leaves these events ready."""
    steps = iter((0,))

    def next_event(_loop, out) -> int:
        if not script:
            return WOULD_BLOCK
        event = ctypes.cast(out, ctypes.POINTER(_DriverEvent)).contents
        ctypes.memset(ctypes.addressof(event), 0, ctypes.sizeof(event))
        script.pop(0)(event)
        return 0

    with (
        patch.object(_loop_module._driver, "glowcap_driver_step", lambda *_args: next(steps, WOULD_BLOCK)),
        patch.object(_loop_module._driver, "glowcap_driver_next_event", next_event),
    ):
        yield


async def _released_loop_refuses_listener_verbs() -> None:
    # A Host close releases its driver loop, but a Server still names its
    # listener. Every loop verb then refuses before reaching freed memory.
    host = Host()
    server = await tcp.listen("127.0.0.1", 0, host=host)
    loop = server._driver_loop
    await host.close()
    for name, verb in (
        ("locator", lambda: server.locator),
        ("restoration state", lambda: loop.listener_restoration_state(server._listener)),
        ("select", lambda: loop.select_listener(server._listener)),
        ("has transport", lambda: loop._has_transport("tcp")),
    ):
        try:
            verb()
        except GlowcapError as error:
            assert error.code == ERR_CLOSED, (name, error)
        else:
            raise AssertionError(f"{name} answered on a released driver loop")
    loop.close_listener(server._listener)


def run() -> None:
    asyncio.run(_refused_live_release_retries_at_public_boundary())
    asyncio.run(_deferred_consuming_failure_retires_once_and_stays_ordered())
    asyncio.run(_released_session_handle_never_reenters_the_loop())
    asyncio.run(_raw_release_of_a_wrapped_handle_retires_its_session())
    for code in (-ERR_IO, ERR_INVALID_ARGUMENT):
        asyncio.run(_a_failed_session_release_is_recorded_and_never_repeated(code))
        asyncio.run(_a_listener_closes_over_a_session_whose_release_failed(code))
    asyncio.run(_failed_listener_stop_still_retires_its_owned_loop())
    asyncio.run(_events_ahead_of_an_unreadable_one_are_dispatched())
    asyncio.run(_a_released_session_is_named_by_no_later_event())
    asyncio.run(_released_loop_refuses_listener_verbs())
