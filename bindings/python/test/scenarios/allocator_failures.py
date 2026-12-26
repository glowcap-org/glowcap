"""Python allocator callbacks retain failures without fabricating ownership."""

from __future__ import annotations

import asyncio
import ctypes

import glowcap
from glowcap import Connector, Context, GlowcapError, Host, tcp
from glowcap._constants import ERR_INTERNAL, TRANSPORT_TCP


def _callback_exceptions_are_contained() -> None:
    glowcap.take_runtime_failures()
    alloc_error = RuntimeError("allocator refused")

    def fail_alloc(_size: int, _alignment: int) -> int:
        raise alloc_error

    try:
        Context.with_allocator(fail_alloc, lambda *_args: None)
    except GlowcapError:
        pass
    else:
        raise AssertionError("null allocator result must refuse Context construction")
    failures = glowcap.take_runtime_failures()
    assert len(failures) == 1, failures
    assert failures[0].operation == "context.allocator.alloc", failures
    assert failures[0].primary_message == str(alloc_error), failures

    live = {}
    free_error = RuntimeError("allocator free refused")

    def allocate(size: int, alignment: int) -> int:
        backing = (ctypes.c_uint8 * (size + alignment))()
        base = ctypes.addressof(backing)
        address = (base + alignment - 1) & ~(alignment - 1) if alignment > 1 else base
        live[address] = backing
        return address

    def fail_free(_address: int, _size: int, _alignment: int) -> None:
        raise free_error

    context = Context.with_allocator(allocate, fail_free)
    context.close()
    failures = glowcap.take_runtime_failures()
    assert failures, "free callback exception disappeared"
    assert failures[0].operation == "context.allocator.free", failures
    assert failures[0].primary_message == str(free_error), failures
    assert live, "failed free fabricated successful ownership release"


async def _refused_success_report_rechecks_the_established_dial(*, retire: bool = False) -> None:
    from glowcap import _dial as dial_module

    server = await tcp.listen("127.0.0.1", 0)
    host = Host()
    transport = tcp.connector()
    connector_calls = 0
    reports = []
    original_success = dial_module._host.glowcap_host_dialed
    original_failure = dial_module._host.glowcap_host_dial_failed
    refused = asyncio.Event()
    failure_reports = 0
    opened = None

    async def connect(*args):
        nonlocal connector_calls, opened
        connector_calls += 1
        opened = await transport.realize(*args)
        return opened

    def report(*args):
        reports.append((args[1], args[2], args[3]))
        if len(reports) == 1:
            refused.set()
            if retire:
                asyncio.get_running_loop().call_soon(opened.close_transport)
            return ERR_INTERNAL
        return original_success(*args)

    def failure(*args):
        nonlocal failure_reports
        failure_reports += 1
        return original_failure(*args)

    async def serve() -> None:
        async for session in server:
            session.serve()

    accepting = asyncio.create_task(serve())
    try:
        server.host.publish("first", lambda _verb, _args: None)
        server.host.publish("second", lambda _verb, _args: None)
        host.install_connectors((Connector((TRANSPORT_TCP,), connect),))
        dial_module._host.glowcap_host_dialed = report
        dial_module._host.glowcap_host_dial_failed = failure
        async with asyncio.timeout(2):
            if retire:
                result = await asyncio.gather(host.fetch_at(server.locator, "first"), return_exceptions=True)
                assert isinstance(result[0], GlowcapError) and result[0].is_exporter_unreachable(), result
                assert connector_calls == failure_reports == len(reports) == 1
            else:
                async with asyncio.TaskGroup() as group:
                    first = group.create_task(host.fetch_at(server.locator, "first"))
                    await refused.wait()
                    second = group.create_task(host.fetch_at(server.locator, "second"))
                assert first.result() is not None and second.result() is not None
                assert connector_calls == 1 and failure_reports == 0
                assert len(reports) == 2 and reports[0] == reports[1], reports
    finally:
        dial_module._host.glowcap_host_dialed = original_success
        dial_module._host.glowcap_host_dial_failed = original_failure
        accepting.cancel()
        await asyncio.gather(accepting, return_exceptions=True)
        await host.close()
        await server.close()


async def _refused_pending_mint_retires_its_channel() -> None:
    from glowcap._constants import ERR_INVALID_ARGUMENT
    from glowcap._session import Session

    class Channel:
        closes = 0
        retired = False

        def close(self) -> None:
            self.closes += 1

        async def wait_closed(self) -> None:
            assert self.closes == 1
            await asyncio.sleep(0)
            self.retired = True

    host = Host()
    channel = Channel()
    try:
        await Session.establish_dialed_locator(
            host, tcp.locator("127.0.0.1", 9010), channel, verified_channel_key=None, pending_dial=(1, 0)
        )
    except GlowcapError as error:
        assert error.code == ERR_INVALID_ARGUMENT, error
    else:
        raise AssertionError("an inactive pending route minted a session")
    finally:
        await host.close()
    assert channel.retired and channel.closes == 1


async def _cancel_arm_can_run_inside_its_own_dial_worker() -> None:
    from glowcap._action import _Handlers
    from glowcap._host_action_gen import CancelDial

    host = Host()
    stopped = asyncio.Event()

    async def dial() -> None:
        try:
            await _Handlers(host).cancel_dial(CancelDial(1, 0))
            await asyncio.Event().wait()
        finally:
            stopped.set()

    host.start_dial_task(1, 0, dial)
    await asyncio.wait_for(stopped.wait(), 1)
    await asyncio.wait_for(host.close(), 1)
    assert not host.terminal_failures


async def _drain_failure_keeps_the_actions_already_popped() -> None:
    """A drain that runs out of memory at one action has already handed over
    the ones before it, and nothing pops those again."""
    from glowcap import _action
    from glowcap._session import Session

    class Channel:
        def __init__(self) -> None:
            self.wrote = asyncio.Event()

        async def write(self, _data: bytes) -> None:
            self.wrote.set()

        def close(self) -> None:
            pass

    original = _action._host.glowcap_host_pump_drain

    def drain_then_refuse(*args):
        code = original(*args)
        return ERR_INTERNAL if code == 0 else code

    host = Host()
    channel = Channel()
    session = Session._open_dialed_locator(host, tcp.locator("127.0.0.1", 9010), channel)
    try:
        _action._host.glowcap_host_pump_drain = drain_then_refuse
        try:
            await host.kick_actions()
        except GlowcapError as error:
            assert error.code == ERR_INTERNAL, error
        else:
            raise AssertionError("the drain lost its own failure")
        finally:
            _action._host.glowcap_host_pump_drain = original
        # The hello left only if its popped FLUSH reached the writer.
        await asyncio.wait_for(channel.wrote.wait(), 1)
    finally:
        session.close_transport()
        await host.close()
