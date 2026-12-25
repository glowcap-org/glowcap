"""What a Host does when it refuses the answer to one of its actions: a gift id,
or the report of a dial."""

from __future__ import annotations

import asyncio
import contextlib
from unittest.mock import patch

from glowcap import Connector, FailureLayer, GlowcapError, Host, Locator, Runtime, _action, _dial, tcp
from glowcap import _constants as _abi
from glowcap._host_action_gen import NeedGiftId


async def _serve_all(server) -> None:
    async for session in server:
        session.serve()


@contextlib.asynccontextmanager
async def _a_gift_to_hand_over():
    """A Host, the session and target that receive the gift, and the gift, which
    another partner exports. A byte-fed Host draws its own gift ids. A driver
    would draw them in C."""
    exporter = await tcp.listen("127.0.0.1", 0)
    recipient = await tcp.listen("127.0.0.1", 0)
    accepting = [asyncio.ensure_future(_serve_all(server)) for server in (exporter, recipient)]
    host = Host()
    runtime = await Runtime.open(adopt_host=host, connectors=[tcp.connector()], handshake_timeout_ms=10_000)
    try:
        held = []
        for server in (exporter, recipient):
            server.host.publish("cap", lambda _verb, _args: None)
            session = await runtime.connect(tcp.locator("127.0.0.1", server.port))
            session.serve()
            held.append((session, await session.fetch("cap")))
        (_, gift), (to_recipient, target) = held
        yield host, to_recipient, target, gift
    finally:
        await runtime.close()
        for task in accepting:
            task.cancel()
        await recipient.close()
        await exporter.close()


async def _first_failures(host: Host) -> list:
    async with asyncio.timeout(10):
        while not (failures := host.take_failures()):
            await asyncio.sleep(0.001)
    return list(failures)


async def _a_gift_id_that_cannot_be_drawn_is_journaled() -> None:
    """A tell that hands one partner's capability to another has no answer to
    break, so the C Host journals a gift id the binding could not draw. The
    binding records the reason first."""

    class NoEntropy:
        @staticmethod
        def token_bytes(_size: int) -> bytes:
            raise OSError("entropy unavailable")

    async with _a_gift_to_hand_over() as (host, to_recipient, target, gift):
        with patch.object(_action, "secrets", NoEntropy):
            await to_recipient.tell(target, "keep", [gift])
            failures = await _first_failures(host)
        assert [failure.operation for failure in failures] == ["host.action", "handoff.gift"], failures
        reason, gift_failure = failures
        assert reason.primary_message == "entropy unavailable", failures
        assert gift_failure.layer is FailureLayer.CORE, failures
        assert gift_failure.primary_name == "EntropyUnavailable", failures


async def _a_refused_gift_id_settles_its_ticket() -> None:
    """The refusal left the ticket open, so the send that waits on it breaks."""
    for code in (_abi.ERR_INVALID_ARGUMENT, _abi.ERR_NULL_POINTER):
        async with _a_gift_to_hand_over() as (host, to_recipient, target, gift):
            with patch.object(_action._host, "glowcap_host_provide_gift_id", lambda *_args, code=code: code):
                try:
                    await asyncio.wait_for(to_recipient.send(target, "keep", [gift]), 3)
                except GlowcapError as broken:
                    assert broken.code == _abi.ERR_BROKEN, broken
                else:
                    raise AssertionError("a handoff without a gift id was answered")
            failures = host.take_failures()
            assert [(f.operation, f.primary_result) for f in failures] == [("host.action", code)], failures


async def _a_gift_id_refused_after_it_settled_is_not_failed_again() -> None:
    """Without a Context the Host returns the cause of a ticket it has settled."""
    failed: list[object] = []
    host = Host()
    with (
        patch.object(_action._host, "glowcap_host_provide_gift_id", lambda *_args: _abi.ERR_INTERNAL),
        patch.object(_action._host, "glowcap_host_gift_id_failed", lambda *args: failed.append(args) or _abi.OK),
    ):
        try:
            await host.action_handlers.need_gift_id(NeedGiftId(ticket=1))
        except GlowcapError as refusal:
            assert refusal.code == _abi.ERR_INTERNAL, refusal
        else:
            raise AssertionError("the refusal disappeared")
    assert failed == [], failed
    await host.close()


async def _refuse_connection(*_args):
    raise OSError("no route")


async def _never_connect(*_args):
    await asyncio.Event().wait()


_NOWHERE = Locator(_abi.TRANSPORT_TCP, "127.0.0.1:9012", {})


async def _a_dial_report_without_memory_waits_for_the_host_retry() -> None:
    async def run(connector: Connector, locator: Locator, report: str) -> None:
        submit = getattr(_dial._host, report)
        clock = asyncio.get_running_loop().time
        tried: list[float] = []
        host = Host()
        host.install_connectors((connector,))

        def refuse_once(*args) -> int:
            tried.append(clock())
            return _abi.ERR_INTERNAL if len(tried) == 1 else submit(*args)

        try:
            with patch.object(_dial._host, report, refuse_once), patch.object(_abi, "HOST_MEMORY_RETRY_MS", 100):
                (outcome,) = await asyncio.wait_for(
                    asyncio.gather(host.fetch_at(locator, "cap"), return_exceptions=True), 3
                )
            if connector.realize is _refuse_connection:
                assert isinstance(outcome, GlowcapError) and outcome.is_exporter_unreachable(), outcome
            else:
                assert not isinstance(outcome, BaseException), outcome
            assert len(tried) == 2 and tried[1] - tried[0] > 0.09, tried
            assert host.take_failures() == ()
        finally:
            await host.close()

    server = await tcp.listen("127.0.0.1", 0)
    server.host.publish("cap", lambda _verb, _args: None)
    accepting = asyncio.ensure_future(_serve_all(server))
    try:
        await run(tcp.connector(), server.locator, "glowcap_host_dialed")
        await run(Connector((_abi.TRANSPORT_TCP,), _refuse_connection), _NOWHERE, "glowcap_host_dial_failed")
    finally:
        accepting.cancel()
        await server.close()


async def _a_dial_report_the_host_keeps_refusing_ends_with_the_host() -> None:
    """A report refused for good is recorded once. One that waits for memory is
    dropped by the close, which cancels the dial."""

    async def run(code: int, recorded: list[tuple[str, int]]) -> None:
        reported = asyncio.Event()
        reports = 0

        def refuse(*_args) -> int:
            nonlocal reports
            reports += 1
            reported.set()
            return code

        host = Host()
        host.install_connectors((Connector((_abi.TRANSPORT_TCP,), _refuse_connection),))
        with (
            patch.object(_dial._host, "glowcap_host_dial_failed", refuse),
            patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000),
        ):
            fetching = asyncio.ensure_future(host.fetch_at(_NOWHERE, "cap"))
            async with asyncio.timeout(3):
                await reported.wait()
                await asyncio.sleep(0.05)
                failures = host.take_failures()
                await host.close()
                await asyncio.gather(fetching, return_exceptions=True)
        assert reports == 1, reports
        assert [(f.operation, f.primary_result) for f in failures] == recorded, failures

    await run(_abi.ERR_INVALID_ARGUMENT, [("host.action", _abi.ERR_INVALID_ARGUMENT)])
    await run(_abi.ERR_INTERNAL, [])


async def _a_cancelled_dial_ends_and_still_reports() -> None:
    """An event loop that shuts down cancels every task and waits for each one.
    The dial ends at once, and its report waits for memory without it."""

    async def run(connector: Connector, locator: Locator, refused: tuple[str, ...]) -> None:
        reports = {name: getattr(_dial._host, name) for name in ("glowcap_host_dialed", "glowcap_host_dial_failed")}
        waiting = asyncio.Event()
        full = True

        def refuse(name: str):
            def submit(*args) -> int:
                if full and name in refused:
                    waiting.set()
                    return _abi.ERR_INTERNAL
                return reports[name](*args)

            return submit

        host = Host()
        host.install_connectors((connector,))
        try:
            with (
                patch.multiple(_dial._host, **{name: refuse(name) for name in reports}),
                patch.object(_abi, "HOST_MEMORY_RETRY_MS", 20),
            ):
                fetching = asyncio.ensure_future(host.fetch_at(locator, "cap"))
                async with asyncio.timeout(3):
                    while not host._dial_tasks:
                        await asyncio.sleep(0.001)
                    if connector.realize is not _never_connect:
                        await waiting.wait()
                    await asyncio.sleep(0.05)
                (dialing,) = host._dial_tasks.values()
                dialing.cancel()
                await asyncio.wait((dialing,), timeout=1)
                assert dialing.cancelled(), "a cancelled dial went on waiting"
                full = False
                (outcome,) = await asyncio.wait_for(asyncio.gather(fetching, return_exceptions=True), 3)
            assert isinstance(outcome, GlowcapError) and outcome.is_exporter_unreachable(), outcome
            assert host.take_failures() == ()
        finally:
            await asyncio.wait_for(host.close(), 3)

    server = await tcp.listen("127.0.0.1", 0)
    server.host.publish("cap", lambda _verb, _args: None)
    accepting = asyncio.ensure_future(_serve_all(server))
    both = ("glowcap_host_dialed", "glowcap_host_dial_failed")
    try:
        await run(tcp.connector(), server.locator, both)
        await run(Connector((_abi.TRANSPORT_TCP,), _refuse_connection), _NOWHERE, both)
        await run(Connector((_abi.TRANSPORT_TCP,), _never_connect), _NOWHERE, both)
    finally:
        accepting.cancel()
        await server.close()


async def run() -> None:
    await _a_gift_id_that_cannot_be_drawn_is_journaled()
    await _a_refused_gift_id_settles_its_ticket()
    await _a_gift_id_refused_after_it_settled_is_not_failed_again()
    await _a_dial_report_without_memory_waits_for_the_host_retry()
    await _a_dial_report_the_host_keeps_refusing_ends_with_the_host()
    await _a_cancelled_dial_ends_and_still_reports()
    print("python test OK: a refused answer settles its action or is made again")
