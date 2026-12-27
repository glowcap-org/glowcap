"""Host actors, told async behaviors, and far-promise breaks.

A Host spawns, sends to, and tells actors with no session, and a callback's
Host verbs join its turn. A refused Host send returns a failed future, and a
spawned actor's behavior entry leaves when the actor is collected, and
Hosts spawning on two threads at once never share a behavior id. A told
behavior has no answer, so its failure is recorded once in the Host's
failure journal. A session breaks the far promises still waiting on its
partner and stays usable, and a driver-owned session refuses the break. A
partner's op:abort stays readable after its session is released.
"""

from __future__ import annotations

import asyncio
import gc
import threading
from unittest.mock import patch

from glowcap import (
    FailureLayer,
    Forward,
    GlowcapError,
    Host,
    Locator,
    ObservationState,
    Observer,
    PartnerAbort,
    Ref,
    Symbol,
    VowBroken,
    tcp,
)
from glowcap import _constants as _abi
from glowcap._constants import DESIGNATOR_SCHEME_ADDRESS, ERR_INVALID_ARGUMENT, TRANSPORT_TCP
from held_channel import accept, dial, held_pair, retire

from scenarios.runtime import run_managed, tcp_connect


def _counter(start: int):
    count = [start]

    def behavior(verb, args):
        if verb == "add":
            count[0] += args[0]
            return count[0]
        if verb == "get":
            return count[0]
        raise ValueError(f"unexpected verb {verb}")

    return behavior


async def host_actors_need_no_session() -> None:
    host = Host()
    try:
        counter = host.spawn(_counter(0))
        assert await host.send(counter, "add", [2]) == 2
        host.tell(counter, "add", [3])
        assert await host.send(counter, "get") == 5, "a Host tell runs before the later send"

        turn_sends: list[asyncio.Future] = []

        def factory(verb, _args):
            assert verb == "make", verb
            host.tell(counter, "add", [1])
            turn_sends.append(host.send(counter, "add", [1]))
            return [host.spawn(lambda _verb, _args: Symbol("made"))]

        made_ref = host.spawn(factory)
        made = await host.send(made_ref, "make")
        assert isinstance(made, list) and isinstance(made[0], Ref), made
        assert await host.send(made[0], "probe") == Symbol("made")
        assert await asyncio.wait_for(turn_sends[0], 5) == 7, "the turn-time send answers after its tell"
        assert await host.send(counter, "get") == 7, "turn-time tell and send both committed"

        # A refused send queues nothing and fails its own future, so gather
        # still delivers the sibling's answer.
        released = host.spawn(_counter(0))
        host.release(released)
        answers = await asyncio.gather(
            host.send(counter, "get"),
            host.send(released, "get"),
            host.send(asyncio.get_running_loop().create_future(), "get"),
            return_exceptions=True,
        )
        assert answers[0] == 7, answers
        assert isinstance(answers[1], ValueError), answers
        assert isinstance(answers[2], TypeError), answers
    finally:
        await host.close()


class _Unprintable(Exception):
    def __str__(self) -> str:
        raise RuntimeError("this exception has no text")


async def unprintable_behavior_failure_breaks_the_answer() -> None:
    """Failure diagnostics cannot unwind through the ctypes callback."""

    class HiddenName(type):
        @property
        def __name__(cls) -> str:
            raise RuntimeError("no type name")

    class Hidden(_Unprintable, metaclass=HiddenName):
        pass

    class Interrupt(BaseException):
        pass

    interruption = Interrupt("interrupted")

    async def interrupted():
        raise interruption

    def behavior(verb, _args):
        if verb == "interrupted":
            return interrupted()
        if verb == "unprintable":
            raise _Unprintable()
        if verb == "hidden":
            raise Hidden()
        if verb == "path":
            raise ValueError("path \udcff")
        return "ok"

    host = Host()
    try:
        actor = host.spawn(behavior)
        for verb, expected in (("unprintable", "_Unprintable"), ("hidden", "Exception"), ("path", r"path \udcff")):
            try:
                await asyncio.wait_for(host.send(actor, verb), 5)
            except VowBroken as broken:
                assert broken.reason == expected, broken.reason
            else:
                raise AssertionError("a raising behavior answered")
        assert await host.send(actor, "again") == "ok"
        try:
            await asyncio.wait_for(host.send(actor, "interrupted"), 5)
        except VowBroken as broken:
            assert broken.reason == "interrupted"
        else:
            raise AssertionError("async interruption left an answer")
    finally:
        try:
            await host.close()
        except Interrupt as error:
            assert error is interruption
        else:
            raise AssertionError("host lost the interruption")


async def _settle_collection(host: Host, tick: Ref, want: int) -> int:
    # Collection crosses a finalizer, the Host's GC drain, and the Vat's next
    # turn, which the send to ``tick`` drives. Bound the rounds.
    for _ in range(60):
        gc.collect()
        host.gc.drain_gc()
        await host.send(tick, "tick")
        if len(host._behavior_entries) == want:
            break
    return len(host._behavior_entries)


async def spawned_entries_leave_at_collection() -> None:
    host = Host()
    try:
        tick = host.spawn(lambda _verb, _args: None)
        baseline = len(host._behavior_entries)
        probe = host.spawn(lambda _verb, _args: Symbol("alive"))
        assert await host.send(probe, "ping") == Symbol("alive")
        assert len(host._behavior_entries) == baseline + 1
        del probe
        assert await _settle_collection(host, tick, baseline) == baseline, "a collected actor kept its entry"

        # A capability in a Host-send answer is tracked like any other owned
        # reference, so dropping it collects the actor it names.
        factory = host.spawn(lambda _verb, _args: [host.spawn(lambda _v, _a: Symbol("made"))])
        made = await host.send(factory, "make")
        assert await host.send(made[0], "probe") == Symbol("made")
        assert len(host._behavior_entries) == baseline + 2
        del made
        left = await _settle_collection(host, tick, baseline + 1)
        assert left == baseline + 1, "an answer's capability was not released"
    finally:
        await host.close()


async def _spawn_on_own_thread(tag: str, barrier: threading.Barrier, ids: dict[str, set[int]]) -> None:
    host = Host()
    try:
        tick = host.spawn(lambda _verb, _args: None)
        baseline = len(host._behavior_entries)
        barrier.wait()
        actors = [(host.spawn(lambda _verb, _args, name=f"{tag}{i}": name), f"{tag}{i}") for i in range(40)]
        ids[tag] = set(host._behavior_entries)
        # Both Hosts hold every actor before either collects, so a shared id
        # would let this Host's collection retire the other's live entry.
        barrier.wait()
        survivors = actors[1::2]
        del actors
        left = await _settle_collection(host, tick, baseline + len(survivors))
        assert left == baseline + len(survivors), f"{tag}: collection released {left} of the expected entries"
        barrier.wait()
        for actor, name in survivors:
            assert await host.send(actor, "who") == name, f"{tag}: a survivor answered as another actor"
    finally:
        await host.close()


def concurrent_spawns_take_their_own_ids() -> None:
    barrier = threading.Barrier(2, timeout=30)
    ids: dict[str, set[int]] = {}
    failures: list[BaseException] = []

    def racer(tag: str) -> None:
        try:
            asyncio.run(_spawn_on_own_thread(tag, barrier, ids))
        except BaseException as err:
            barrier.abort()
            failures.append(err)

    threads = [threading.Thread(target=racer, args=(tag,)) for tag in ("a", "b")]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(60)
    if failures:
        raise failures[0]
    assert not (ids["a"] & ids["b"]), "two concurrent spawns took the same behavior id"


async def told_behavior_failures_are_each_recorded_once() -> None:
    """A tell has no answer to break, so its behavior's failure is recorded on
    its Host, once, whether it raises in the turn or after it."""
    server, client = Host(), Host()
    ends = held_pair()
    pending: list[asyncio.Future] = []

    finished = asyncio.Event()

    def raises(_verb, _args):
        finished.set()
        raise RuntimeError("told behavior failed")

    async def rejects(_verb, _args):
        await asyncio.sleep(0)
        raises(_verb, _args)

    async def runs(_verb, _args):
        await asyncio.sleep(0)
        finished.set()

    try:
        accepted, dialed = await asyncio.gather(accept(server, ends[0]), dial(client, ends[1]))
        pending += [accepted.serve(), dialed.serve()]
        for name, behavior, expected in (("raises", raises, 1), ("rejects", rejects, 1), ("runs", runs, 0)):
            server.publish(name, behavior)
            far = await asyncio.wait_for(dialed.fetch(name), 5)
            for teller, target in ((server, server.spawn(behavior)), (client, far)):
                finished.clear()
                teller.tell(target, "go")
                await asyncio.wait_for(finished.wait(), 5)
                failures = server.take_failures()
                assert len(failures) == expected, (name, failures)
                for failure in failures:
                    assert failure.operation == "tell.behavior", failure
                    assert failure.layer is FailureLayer.APPLICATION_OBSERVER, failure
                    assert failure.primary_message == "told behavior failed", failure
                assert client.take_failures() == (), name
    finally:
        await retire((server, client), ends, pending)


async def told_async_behaviors_are_bounded() -> None:
    """At the task cap every tell is refused before its behavior runs, and
    each refusal is reported. An answered call takes no part of the cap, and
    a behavior still forwards one."""
    host, client = Host(), Host()
    ends = held_pair()
    pending: list[asyncio.Future] = []
    release = asyncio.Event()
    started = 0
    answered = asyncio.Event()
    waiting = 0
    ran: list[str | None] = []

    async def slow(_verb, _args):
        nonlocal started
        started += 1
        await release.wait()

    async def answer(_verb, _args):
        nonlocal waiting
        waiting += 1
        if waiting == 4:
            answered.set()
        await release.wait()

    def plain(verb, _args):
        ran.append(verb)
        return 7

    def assert_refusals(count: int) -> None:
        failures = host.take_failures()
        assert len(failures) == count, failures
        for failure in failures:
            assert failure.operation == "tell.behavior", failure
            assert failure.primary_result == _abi.WOULD_BLOCK, failure
            assert "4 async behaviors are already running" in failure.primary_message, failure

    try:
        accepted, dialed = await asyncio.gather(accept(host, ends[0]), dial(client, ends[1]))
        pending += [accepted.serve(), dialed.serve()]
        host.publish("plain", plain)
        far = await asyncio.wait_for(dialed.fetch("plain"), 5)
        with patch.object(_abi, "BINDING_BEHAVIOR_TASK_CAP", 4):
            caller = host.spawn(answer)
            answers = [host.send(caller, "wait", []) for _ in range(4)]
            await asyncio.wait_for(answered.wait(), 5)
            target = host.spawn(slow)
            for _ in range(8):
                host.tell(target, "go")
            probe = host.spawn(lambda _verb, _args: None)
            await asyncio.wait_for(host.send(probe, "after"), 5)
            await asyncio.sleep(0)
            assert started == 4, started
            assert_refusals(4)
            client.tell(far, "refused")
            # A fetch on the same session passes the refused tell without running plain.
            dialed.release(await asyncio.wait_for(dialed.fetch("plain"), 5))
            assert_refusals(1)

            served = host.spawn(plain)
            host.tell(served, "refused")
            proxy = host.spawn(lambda _verb, args: Forward(served, "forwarded", args))
            assert await asyncio.wait_for(host.send(proxy, "any"), 5) == 7
            assert ran == ["forwarded"], ran
            assert_refusals(1)

            release.set()
            await asyncio.wait_for(asyncio.gather(*answers), 5)
            await asyncio.sleep(0)
            host.tell(target, "go")
            await asyncio.wait_for(host.send(probe, "after"), 5)
            await asyncio.sleep(0)
            assert started == 5, "finished behaviors kept their part of the cap"
    finally:
        release.set()
        await retire((host, client), ends, pending)


class _MemoryChannel:
    """One half of an in-memory byte channel for a byte-fed session pair."""

    designator_scheme = DESIGNATOR_SCHEME_ADDRESS

    def __init__(self) -> None:
        self.inbound: asyncio.Queue[bytes | None] = asyncio.Queue()
        self.peer: _MemoryChannel | None = None
        self.closed = False

    async def read(self) -> bytes | None:
        return await self.inbound.get()

    async def write(self, data: bytes) -> None:
        assert self.peer is not None
        await self.peer.inbound.put(bytes(data))

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        self.inbound.put_nowait(None)
        if self.peer is not None:
            self.peer.inbound.put_nowait(None)

    async def wait_closed(self) -> None:
        return None


async def _memory_pair(server_host: Host, client_host: Host):
    """Establish one byte-fed session between two Hosts, server side first."""
    from glowcap._session import Session

    client_channel = _MemoryChannel()
    server_channel = _MemoryChannel()
    client_channel.peer = server_channel
    server_channel.peer = client_channel
    designator = tcp.address_designator("127.0.0.1", 1)
    return await asyncio.gather(
        Session.establish_accepted(server_host, TRANSPORT_TCP, designator, server_channel, verified_channel_key=None),
        Session.establish_dialed_locator(
            client_host,
            Locator(TRANSPORT_TCP, designator, {}, "boolean-false"),
            client_channel,
            verified_channel_key=None,
        ),
    )


async def session_spawned_entries_leave_at_collection() -> None:
    """A session-spawned actor's behavior entry and local-composition row
    leave when the released actor is collected."""
    client_host = Host()
    server_host = Host()
    server_session, session = await _memory_pair(server_host, client_host)
    try:
        tick = server_host.spawn(lambda _verb, _args: None)
        baseline = len(server_host._behavior_entries)
        made = server_session.spawn(lambda _verb, _args: Symbol("made"))
        made_id = made.id
        assert len(server_host._behavior_entries) == baseline + 1
        assert made_id in server_session.hosted
        server_session.release(made)
        left = await _settle_collection(server_host, tick, baseline)
        assert left == baseline, "a collected session actor kept its entry"
        assert made_id not in server_session.hosted, "a collected session actor kept its composition row"

        # A factory's reply carries the only lasting hold on what it spawns,
        # so the actor leaves once the partner lets go of it.
        def factory_behavior(verb, _args):
            return server_session.spawn(lambda _v, _a: Symbol("built")) if verb == "make" else None

        server_session.publish("factory", factory_behavior)
        server_session.serve()
        session.serve()
        factory = await session.fetch("factory")
        baseline = len(server_host._behavior_entries)
        for _ in range(3):
            built = await asyncio.wait_for(session.send(factory, "make"), 5)
            assert await asyncio.wait_for(session.send(built, "probe"), 5) == Symbol("built")
            session.release(built)
        for _ in range(20):
            await asyncio.wait_for(session.send(factory, "idle"), 5)
            left = await _settle_collection(server_host, tick, baseline)
            if left == baseline:
                break
        assert left == baseline, f"{left - baseline} factory-made actors outlived their partner's release"
    finally:
        await session.close()
        await server_session.close()
        await asyncio.gather(client_host.close(), server_host.close())


async def break_far_promises_keeps_the_session() -> None:
    client_host = Host()
    server_host = Host()
    server_session, session = await _memory_pair(server_host, client_host)
    parked = asyncio.Event()

    async def hang(verb, _args):
        if verb != "hang":
            return Symbol("alive")
        parked.set()
        await asyncio.Future()

    try:
        server_session.publish("svc", hang)
        server_session.serve()
        session.serve()
        svc = await session.fetch("svc")
        pending = session.send(svc, "hang")
        await asyncio.wait_for(parked.wait(), 5)
        session.break_far_promises("gave up waiting")
        try:
            await asyncio.wait_for(pending, 5)
        except VowBroken as broken:
            assert "gave up waiting" in str(broken), broken
        else:
            raise AssertionError("a broken far promise fulfilled")
        assert await session.send(svc, "ping") == Symbol("alive")
        assert server_session.partner_abort() is None, "no partner abort before close"
        # The close sends op:abort, and its kind and message outlive the
        # released handle that retained them.
        await session.close()
        await server_session.close()
        assert server_session.released, "the server session released its handle"
        assert server_session.partner_abort() == PartnerAbort("NormalShutdown", "session closing"), (
            server_session.partner_abort()
        )
        assert session.partner_abort() is None, "the closing side received no abort"
    finally:
        await session.close()
        await server_session.close()
        await asyncio.gather(client_host.close(), server_host.close())


async def driver_owned_session_refuses_break() -> None:
    host = Host()
    host.publish("echo", lambda _verb, args: args[0])
    server = await tcp.listen("127.0.0.1", 0, host=host)

    async def serve() -> None:
        async for accepted in server:
            await accepted.serve()

    serving = asyncio.create_task(serve())
    try:
        session = await tcp_connect(tcp.locator("127.0.0.1", server.port))
        echo = await session.fetch("echo")
        try:
            session.break_far_promises("not ours to break")
        except GlowcapError as refused:
            assert refused.code == ERR_INVALID_ARGUMENT, refused
        else:
            raise AssertionError("a driver-owned session accepted a far-promise break")
        assert await session.send(echo, "echo", [3]) == 3, "the refused break left the session usable"
        await session.close()
    finally:
        await server.close()
        await serving
        await host.close()


def run() -> None:
    asyncio.run(host_actors_need_no_session())
    print("python test OK: a Host spawned, sent to, and told actors with no session")
    asyncio.run(unprintable_behavior_failure_breaks_the_answer())
    print("python test OK: a behavior failure with unprintable text broke its answer by type name")
    asyncio.run(spawned_entries_leave_at_collection())
    print("python test OK: a collected Host actor released its behavior entry")
    concurrent_spawns_take_their_own_ids()
    print("python test OK: Hosts spawning on two threads took their own behavior ids")
    run_managed(driver_owned_session_refuses_break())
    print("python test OK: a driver-owned session refused the far-promise break")
    asyncio.run(told_behavior_failures_are_each_recorded_once())
    print("python test OK: a told behavior's failure was recorded once, in its turn or after it")
    asyncio.run(told_async_behaviors_are_bounded())
    print("python test OK: a Host refused told async behaviors past its task cap")
    asyncio.run(session_spawned_entries_leave_at_collection())
    print("python test OK: a collected session actor released its behavior entry and composition row")
    asyncio.run(break_far_promises_keeps_the_session())
    print(
        "python test OK: breaking far promises failed the waiting send and kept the session, and a close left its partner abort"
    )


def observer() -> None:
    view = Observer()
    ticket = view.begin(7)
    assert ticket is not None
    for invalid in (-1, 1 << 64):
        try:
            view.begin(invalid)
        except ValueError:
            pass
        else:
            raise AssertionError("invalid observation time was admitted")
    assert view.finish(ticket, available=True, changed=False, resync=False) is ObservationState.CURRENT
    assert view.state(12, 5) is ObservationState.STALE
    late = view.begin(13)
    assert late is not None
    view.invalidate()
    assert view.finish(late, available=True, changed=False, resync=False) is ObservationState.STALE
    view.close()
    assert view.begin(14) is None
