"""What a refused release costs: a later try, or one record."""

from __future__ import annotations

import asyncio
import itertools
from unittest.mock import patch

from glowcap import GlowcapError, Runtime, _action, _gc, _pump, tcp
from glowcap import _constants as _abi
from glowcap._value import _ref_from_id
from held_channel import turns

from .transport_ends import raised, with_pair


async def _a_release_refused_for_good_is_recorded_once_and_dropped() -> None:
    async def body(_accepted, dialed, _end) -> None:
        host = dialed.host
        kept = host.spawn(lambda _verb, _args: None)
        host.gc.disarm(kept)
        host.gc._on_capability_dropped(1 << 60)
        host.gc._on_capability_dropped(kept.id)
        await turns()
        # The refusal is no failure of the verbs that follow it.
        for _ in range(2):
            await asyncio.wait_for(dialed.fetch("echo"), 3)
        assert not host.gc.pending, host.gc.pending
        operations = [failure.operation for failure in host.take_failures()]
        assert operations == ["host.release"], operations
        try:
            host.retain(_ref_from_id(kept.id))
        except GlowcapError as error:
            assert error.code == _abi.ERR_NOT_FOUND, error
        else:
            raise AssertionError("a refused release held back the one behind it")

    await with_pair(body)


async def with_driven_dialer(body) -> None:
    listener = await tcp.listen("127.0.0.1", 0)
    listener.host.publish("echo", lambda _verb, args: args[0])
    try:
        async with Runtime.open(providers=[tcp.provider(tcp.Config(profiles=(tcp.plain,)))]) as runtime:
            dialed = await runtime.connect(tcp.locator("127.0.0.1", listener.port))
            accepted = await asyncio.wait_for(anext(listener), 5)
            accepted.serve()
            await body(accepted, dialed, None)
    finally:
        await listener.close()


async def _a_release_refused_for_now_is_made_again() -> None:
    """An idle Host makes it at each interval. It is no failure of the action
    drain, so nothing else waits and nobody hears of it."""
    release = _gc._host.glowcap_host_ref_release
    drain = _action._host.glowcap_host_pump_drain

    async def run(pair, code: int, failed_drains: int = 0) -> None:
        async def body(_accepted, dialed, _end) -> None:
            host = dialed.host
            refs = [host.spawn(lambda _verb, _args: None) for _ in range(2)]
            for ref in refs:
                host.gc.disarm(ref)
            clock = asyncio.get_running_loop().time
            tried: list[tuple[int, float]] = []
            refusing = True
            refused_drains = 0

            def refuse(raw, ref, delta) -> int:
                token = ref._obj.id
                tried.append((token, clock()))
                return code if refusing and token == refs[0].id else release(raw, ref, delta)

            def refuse_drain(raw, *rest) -> int:
                nonlocal refused_drains
                if raw == host.raw and refused_drains < failed_drains:
                    refused_drains += 1
                    return _abi.ERR_INTERNAL
                return drain(raw, *rest)

            async with asyncio.timeout(5):
                with (
                    patch.object(_gc._host, "glowcap_host_ref_release", refuse),
                    patch.object(_action._host, "glowcap_host_pump_drain", refuse_drain),
                ):
                    with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 20):
                        for ref in refs:
                            host.gc._on_capability_dropped(ref.id)
                        await turns()
                        assert [token for token, _ in tried[:2]] == [ref.id for ref in refs], tried
                        assert list(host.gc.pending) == [refs[0].id], host.gc.pending
                        while refused_drains < failed_drains or host.drain_failing:
                            await asyncio.sleep(0.001)
                        await turns()
                        tried.clear()
                        while len(tried) < 3:
                            await asyncio.sleep(0.001)
                    times = [at for _, at in tried]
                    assert all(after - before > 0.015 for before, after in itertools.pairwise(times)), times
                    # The next try is a minute away, and a paused drain would wait for it.
                    with patch.object(_abi, "HOST_MEMORY_RETRY_MS", 60_000):
                        host._retry_waiting()
                        await dialed.fetch("echo")
                        assert list(host.gc.pending) == [refs[0].id], host.gc.pending
                        refusing = False
                        host._retry_waiting()
                        assert not host.gc.pending, host.gc.pending
            observed = [failure.operation for failure in host.take_failures()]
            assert observed == ["host.drain"] * bool(failed_drains), observed

        await pair(body)

    for code in (_abi.ERR_INTERNAL, _abi.WOULD_BLOCK):
        await run(with_pair, code)
        await run(with_driven_dialer, code)
        await run(with_pair, code, failed_drains=2)


async def _a_refused_break_of_an_answer_follows_the_release_rule() -> None:
    abandon = _gc._host.glowcap_host_resolver_abandon

    async def run(pair, code: int, clears: bool) -> None:
        async def body(accepted, dialed, _end) -> None:
            tried: list[int] = []

            def refuse(*args) -> int:
                tried.append(code)
                return code if not clears or len(tried) < 3 else abandon(*args)

            async def fail(_verb, _args) -> None:
                raise RuntimeError("no answer")

            accepted.host.publish("failing", fail)
            failing = await dialed.fetch("failing")
            with (
                patch.object(_gc._host, "glowcap_host_resolver_abandon", refuse),
                patch.object(_abi, "HOST_MEMORY_RETRY_MS", 20),
            ):
                asked = asyncio.ensure_future(dialed.send(failing, "ask", []))
                await asyncio.wait((asked,), timeout=3 if clears else 0.1)
            recorded = [(f.operation, f.primary_result) for f in accepted.host.take_failures()]
            if clears:
                assert asked.done() and "no answer" in str(asked.exception()), asked
                assert len(tried) == 3 and recorded == [], (tried, recorded)
            else:
                assert not asked.done(), asked
                assert tried == [code] and recorded == [("host.release", code)], (tried, recorded)
                asked.cancel()
                await asyncio.gather(asked, return_exceptions=True)
            assert accepted.host.terminal_failures == (), accepted.host.terminal_failures

        await pair(body)

    for pair in (with_pair, with_driven_dialer):
        await run(pair, _abi.ERR_INTERNAL, True)
        await run(pair, _abi.WOULD_BLOCK, True)
        await run(pair, _abi.ERR_NOT_FOUND, False)


async def _a_refused_session_release_is_recorded_and_never_repeated() -> None:
    release = _pump._host.glowcap_host_session_release
    progress = _pump._host.glowcap_host_session_close_progress

    async def run(code: int) -> None:
        async def body(accepted, _dialed, _end) -> None:
            raw = accepted.raw
            calls: list[int] = []
            stale: list[int] = []

            def refuse(session) -> int:
                if session is not raw:
                    return release(session)
                calls.append(code)
                if _abi.release_result_consumed(code) and len(calls) == 1:
                    release(session)
                return code

            def close_progress(session, *rest) -> int:
                # The driver of an explicit close polls the handle until the
                # session is released.
                if session is raw and calls:
                    stale.append(code)
                    return _abi.ERR_CLOSED
                return progress(session, *rest)

            with (
                patch.object(_pump._host, "glowcap_host_session_release", refuse),
                patch.object(_pump._host, "glowcap_host_session_close_progress", close_progress),
            ):
                accepted.host.take_failures()
                assert await raised(accepted.close()) is None
                assert await raised(accepted.close()) is None
            assert not stale, "the close driver read a released handle"
            recorded = [(f.operation, f.primary_result) for f in accepted.host.take_failures()]
            assert recorded == [("host.release", -abs(code))], recorded
            assert accepted.released and accepted.terminal_failures == ()
            # A late drain retry or transport report has no handle to give the Host.
            accepted.host._retry_waiting()
            await turns()
            _pump.report_transport_closed(accepted, _abi.TRANSPORT_WRITE_FAILED)
            assert calls == [code], calls

        await with_pair(body)

    await run(-_abi.ERR_INTERNAL)
    await run(_abi.ERR_INVALID_ARGUMENT)


async def run() -> None:
    await _a_release_refused_for_good_is_recorded_once_and_dropped()
    await _a_release_refused_for_now_is_made_again()
    await _a_refused_break_of_an_answer_follows_the_release_rule()
    await _a_refused_session_release_is_recorded_and_never_repeated()
    print("python test OK: a refused release is kept or dropped by its cause")
