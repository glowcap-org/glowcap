"""Host construction, close, and implicit-release lifecycle evidence."""

from __future__ import annotations

import asyncio
import ctypes
import gc
import threading

import glowcap._host as _host_module
import glowcap._host.finalizer as _host_finalizer
from glowcap import GlowcapError, Host, Locator, enable_trace
from glowcap._constants import ERR_INVALID_ARGUMENT, ERR_IO, HOST_DURABLE_ENTROPY_LEN
from glowcap._ffi_host import _host, _host_key_material
from glowcap._loop import DriverLoop
from glowcap._trampoline import _entry_for
from held_channel import accept, dial, held_pair, retire, turns


def _key_material_is_cleared() -> None:
    """Neither constructor keeps the session-key root it lent the library."""
    identity = bytes(range(32))
    new_host = _host.glowcap_host_new_in
    lent = []

    def record(context, material, length, *rest) -> int:
        lent.append((material, bytes(material)))
        assert length == 64, length
        return new_host(context, material, length, *rest)

    async def open_loop() -> None:
        loop = DriverLoop.open(seed=identity)
        try:
            assert loop.wrapper_host().seed == identity
        finally:
            loop.close()
            await loop.wait_closed()

    _host.glowcap_host_new_in = record
    try:
        asyncio.run(Host(seed=identity).close())
        asyncio.run(open_loop())
    finally:
        _host.glowcap_host_new_in = new_host
    assert len(lent) == 2, lent
    roots = set()
    for material, read in lent:
        assert read[:32] == identity, "the library read another identity"
        roots.add(read[32:])
        assert bytes(material) == bytes(64), "the session-key root outlived Host creation"
    assert len(roots) == 2 and bytes(32) not in roots, "a Host reused or skipped its session-key root"


def run() -> None:
    _key_material_is_cleared()
    for invalid_seed in (b"\0" * 31, b"\0" * 33):
        try:
            Host(seed=invalid_seed)
        except GlowcapError as exc:
            assert exc.code == ERR_INVALID_ARGUMENT, exc.code
        else:
            raise AssertionError("Host must reject a seed that is not 32 bytes")

    own_host = Host(profile="glowcap")
    interop = Host(profile="interop")
    assert (own_host.codec, own_host.captp_version) == ("capnp", "next")
    assert (interop.codec, interop.captp_version) == ("syrup", "v1_0")
    asyncio.run(own_host.close())
    asyncio.run(interop.close())
    try:
        Host(profile="glowcap", codec="syrup")
    except GlowcapError as exc:
        assert exc.code == ERR_INVALID_ARGUMENT, exc.code
    else:
        raise AssertionError("Host profile must reject an independent codec")

    caller_seed = bytearray(range(32))
    owned_seed_host = Host(seed=caller_seed)
    try:
        expected_designator = owned_seed_host.designator()
        caller_seed[0] ^= 0xFF
        assert owned_seed_host.designator() == expected_designator
        assert owned_seed_host.seed == bytes(range(32))
    finally:
        asyncio.run(owned_seed_host.close())

    locator_host = Host()
    locator_host.set_advertised_locator(Locator("tcp", "127.0.0.1:7441", {}))
    locator_host.remove_advertised_locator("tcp")
    asyncio.run(locator_host.close())

    async def make_loop_bound_host() -> Host:
        return Host()

    stopped_loop = asyncio.new_event_loop()
    stopped_host = stopped_loop.run_until_complete(make_loop_bound_host())
    assert not stopped_loop.is_running() and not stopped_loop.is_closed()
    stopped_loop.run_until_complete(stopped_host.close())
    assert stopped_host.released, "release must not queue cleanup onto a stopped event loop"
    stopped_loop.close()

    stopped_work_loop = asyncio.new_event_loop()
    stopped_work_finished = False

    async def make_host_with_active_work() -> Host:
        host = Host()
        started = asyncio.Event()

        async def pending() -> None:
            nonlocal stopped_work_finished
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                stopped_work_finished = True

        host.start_dial_task(1, 0, pending)
        await started.wait()
        await host.cancel_dial_task(1, 0)
        return host

    stopped_work_host = stopped_work_loop.run_until_complete(make_host_with_active_work())
    stopped_work_loop.run_until_complete(stopped_work_host.close())
    assert stopped_work_finished, "CANCEL_DIAL did not join its ticketed task"
    assert stopped_work_host._raw is None, "stopped-loop close retained the FFI Host after joining work"
    stopped_work_loop.close()

    # Collection is not an operational Host verb and may run on any Python
    # thread. The finalizer therefore owns raw teardown state rather than
    # trying to hop a dead event loop or touching the collected wrapper.
    async def make_finalizable_host() -> tuple[Host, int]:
        host = Host()
        # Close the ownership cycle: Host -> behavior -> Host.
        # The process-global trampoline lookup must not turn it into a root.
        host.publish("finalized", lambda _verb, _args: host.released)
        return host, host._publications["finalized"]

    finalizer_loop = asyncio.new_event_loop()
    finalized, finalized_ctx = finalizer_loop.run_until_complete(make_finalizable_host())
    handoff = [finalized]
    del finalized
    finalizer_loop.close()

    def collect_host() -> None:
        handoff.pop()
        gc.collect()

    collector = threading.Thread(target=collect_host)
    collector.start()
    collector.join()
    assert _entry_for(finalized_ctx) is None, "off-thread Host finalization must retire FFI and trampoline authority"

    # A finalizer release refused outside a callback transfers to one process
    # retry owner. The next safe Host boundary retries it instead of retaining
    # the raw Host and allocator context forever.
    original_host_release = _host_module._host.glowcap_host_release
    attempts = 0

    def refuse_once(_raw) -> int:
        nonlocal attempts
        attempts += 1
        return ERR_INVALID_ARGUMENT if attempts == 1 else 0

    retry_state = _host_module._HostFinalizerState(ctypes.c_void_p(1), {}, [], {}, None, 0)
    _host_module._host.glowcap_host_release = refuse_once
    try:
        _host_module._release_finalizer_state(retry_state, checked=False)
        assert _host_finalizer._pending_finalizer_retry_count() == 1
        _host_module._drain_deferred_finalizer_states()
        assert retry_state.raw is None
        assert _host_finalizer._pending_finalizer_retry_count() == 0
        assert attempts == 2
    finally:
        _host_module._host.glowcap_host_release = original_host_release

    construction_releases = []

    class ConstructionContext:
        def __init__(self) -> None:
            self.released = 0

        def _release_handle(self) -> None:
            self.released += 1

    construction_context = ConstructionContext()
    _host_module._host.glowcap_host_release = lambda raw: construction_releases.append(raw) or ERR_INVALID_ARGUMENT
    try:
        cleanup = _host_module._release_unpublished_host(ctypes.c_void_p(3), construction_context)
        assert isinstance(cleanup, GlowcapError) and cleanup.code == ERR_INVALID_ARGUMENT
        assert construction_context.released == 0, "pre-commit construction cleanup freed the borrowed Context"
        assert _host_finalizer._pending_finalizer_retry_count() == 1
        _host_module._host.glowcap_host_release = lambda raw: construction_releases.append(raw) or 0
        _host_module._drain_deferred_finalizer_states()
        assert construction_context.released == 1
        assert len(construction_releases) == 2
    finally:
        _host_module._host.glowcap_host_release = original_host_release

    reports = []

    class FinalizerRecorder:
        def _report_failure(self, **report) -> None:
            reports.append(report)

        def _release_handle(self) -> None:
            pass

    consumed_state = _host_module._HostFinalizerState(ctypes.c_void_p(2), {}, [], {}, FinalizerRecorder(), 73)
    _host_module._host.glowcap_host_release = lambda _raw: -ERR_IO
    try:
        _host_module._release_finalizer_state(consumed_state, checked=False)
        assert consumed_state.raw is None, "a consumed Host release retained a dangling pointer"
        assert _host_finalizer._pending_finalizer_retry_count() == 0
        assert len(reports) == 1 and reports[0]["scope_id"] == 73, reports
        assert reports[0]["operation"] == "host.finalizer.release", reports
    finally:
        _host_module._host.glowcap_host_release = original_host_release

    seed = bytes([7] * 32)
    entropy = bytes([3] * HOST_DURABLE_ENTROPY_LEN)
    host = Host(seed=seed)
    original_dropped: list[bool] = []

    class Original:
        def __del__(self) -> None:
            original_dropped.append(True)

    original = Original()

    def live(_verb, _args, _keep=original):
        return None

    name = host.publish_durable(live, entropy)
    refused_dropped: list[bool] = []

    class Refused:
        def __del__(self) -> None:
            refused_dropped.append(True)

    refused_keep = Refused()

    def refused(_verb, _args, _keep=refused_keep):
        return None

    try:
        host.publish_durable(refused, entropy)
    except GlowcapError:
        pass
    else:
        raise AssertionError("live durable entropy collision must be refused")
    del refused
    del refused_keep
    gc.collect()
    gc.collect()
    assert refused_dropped, "refused publication returns its behavior custody"
    assert not original_dropped, "collision does not retire the original actor"
    try:
        host.publish_durable(lambda _verb, _args: None, b"\0")
    except GlowcapError as exc:
        assert exc.code == ERR_INVALID_ARGUMENT, exc.code
    else:
        raise AssertionError("durable entropy of the wrong length must be refused")
    try:
        host.publish_durable(lambda _verb, _args: None, bytes(HOST_DURABLE_ENTROPY_LEN + 1))
    except GlowcapError as exc:
        assert exc.code == ERR_INVALID_ARGUMENT, exc.code
    else:
        raise AssertionError("overlong durable entropy must be refused")
    assert host.remove_durable(name)
    assert host.publish_durable(lambda _verb, _args: None, entropy) == name
    asyncio.run(host.close())
    restored = Host(seed=seed)
    try:
        assert restored.publish_durable(lambda _verb, _args: None, entropy) == name
        other = restored.publish_durable(lambda _verb, _args: None, bytes([4] * HOST_DURABLE_ENTROPY_LEN))
        assert other != name
    finally:
        asyncio.run(restored.close())


def _a_host_clears_the_key_material_it_was_made_from() -> None:
    identity = bytes(range(32))
    roots = set()
    for _ in range(2):
        with _host_key_material(identity) as material:
            assert material.raw[:32] == identity
            roots.add(material.raw[32:])
        assert material.raw == bytes(64), "the key material outlived the Host's construction"
    assert len(roots) == 2 and bytes(32) not in roots, "a session-key root was not drawn fresh"


async def _a_burst_of_kicks_shares_one_waiting_drain() -> None:
    """Kicks coalesce only until the drain they share starts."""
    host = Host()
    drains = 0
    kick = host.kick_actions

    async def counted() -> None:
        nonlocal drains
        drains += 1
        if drains == 1:
            host.schedule_kick()
        await kick()

    host.kick_actions = counted
    try:
        for _ in range(40):
            host.schedule_kick()
        await host._join_action_drains()
        assert drains == 2, f"40 kicks and one from inside their drain ran {drains} drains"
        # A drain cancelled before it starts covers nothing after it.
        host.schedule_kick()
        for task in host._action_drains:
            task.cancel()
        await host._join_action_drains()
        host.schedule_kick()
        await host._join_action_drains()
        assert drains == 3, "a cancelled drain kept the next kick from draining"
    finally:
        host.kick_actions = kick
        await host.close()


async def _a_behavior_tells_from_any_call_that_runs_it() -> None:
    """A verb called before the drain runs the turns queued ahead of it, and a
    behavior it runs can still use its Host."""
    calls = {
        "session.close_transport": lambda session, _far: session.close_transport(),
        "session.fetch": lambda session, _far: session.fetch("service"),
        "session.send": lambda session, far: session.send(far, "call", []),
        "session.tell": lambda session, far: session.tell(far, "call", []),
        "host.send": lambda session, far: session.host.send(far, "call", []),
        "host.tell": lambda session, far: session.host.tell(far, "call", []),
        "session.close": lambda session, _far: session.close(),
    }
    for name, call in calls.items():
        server, client = Host(), Host()
        ends = held_pair()
        pending: list[asyncio.Future] = []
        heard: list[str] = []
        try:
            session, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
            pending += [session.serve(), dialed.serve()]
            client.publish("service", lambda _verb, _args: None)
            far = await asyncio.wait_for(session.fetch("service"), 3)
            listener = server.spawn(lambda verb, _args, heard=heard: heard.append(verb))
            behavior = server.spawn(lambda _verb, _args, to=listener, host=server: host.tell(to, "heard", []))

            async def ask(session=session, far=far, call=call, host=server, behavior=behavior) -> None:
                host.tell(behavior, "run", [])
                result = call(session, far)
                if result is not None:
                    await result

            pending.append(asyncio.ensure_future(ask()))
            await turns()
            assert heard == ["heard"], f"{name}: the behavior's tell was lost: {heard}"
        finally:
            await retire((server, client), ends, pending)


async def _a_trace_observer_can_close_the_session_it_observes() -> None:
    """The Host refuses the transport report and the release while it calls an
    observer, so both wait for that call to return."""
    server, client = Host(), Host()
    ends = held_pair()
    pending: list[asyncio.Future] = []
    observed: list[bool] = []
    session, _dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))

    def close_once(record: dict) -> None:
        if not observed and record.get("outbound"):
            session.close_transport()
            observed.append(session.released)

    uninstall = enable_trace(close_once)
    try:
        pending += [session.serve(), asyncio.ensure_future(session.fetch("service"))]
        await turns()
        assert observed == [False], f"the session was not closed inside its observer: {observed}"
        assert session.released, "the release never ran after the observer returned"
        assert session.terminal_failures == (), session.terminal_failures
    finally:
        uninstall()
        await retire((server, client), ends, pending)
