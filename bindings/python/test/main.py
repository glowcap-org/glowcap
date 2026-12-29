"""The Python binding's test suite over the Zig glowcap C ABI archives, through the idiomatic
``glowcap`` module: drive OCapN with plain Python values, no FFI in sight.
The public ``connect`` / ``listen`` scenarios run over the driver loop
archive (``libglowcap_driver``, ADR-0024). This is the consumer ``zig build
bindings`` runs."""

from __future__ import annotations

import array
import asyncio
import gc
import socket
import threading
from contextvars import ContextVar

from glowcap import (
    VERSION_MAJOR,
    VERSION_MINOR,
    VERSION_PATCH,
    Context,
    FailureLayer,
    FailureScope,
    GlowcapError,
    Ref,
    Runtime,
    abi_version,
    format_sturdyref,
    parse_sturdyref,
    tcp,
)
from glowcap._constants import (
    ERR_INTERNAL,
    ERR_IO,
    FAILURE_LAYER_TRANSPORT,
    FAILURE_SCOPE_LISTENER,
    LIFECYCLE_ACTIVE,
    LIFECYCLE_CLOSED,
    _provenance_from_abi,
)
from glowcap._lifecycle import _lifecycle_closed
from glowcap.inproc import InprocNetlayer
from glowcap.tcp import TcpNetlayer
from scenarios import (
    allocator_failures,
    connectors,
    conversation,
    driver_release,
    failures,
    finalizer_reentry,
    host_actors,
    host_lifecycle,
    iroh_failures,
    lifecycle,
    loop_fairness,
    memory_wait,
    one_failure,
    reference_ownership,
    refused_answers,
    refused_releases,
    runtime,
    runtime_open,
    transport_ends,
    transports,
    value_ownership,
    verbs,
    vow_lifetime,
)
from scenarios.runtime import tcp_connect
from scenarios.verbs import pipeline

_scenario_runtimes: ContextVar[list[Runtime] | None] = ContextVar("scenario_runtimes", default=None)


async def _typed_integer_array_sends_as_a_list() -> None:
    """An array.array("q") argument leaves as one ARG_INTEGERS run and the
    handler receives the same three integers as a list."""
    server = await tcp.listen("127.0.0.1", 0)
    published = asyncio.Event()
    try:

        async def serve_one() -> None:
            async for session in server:

                def svc(verb, args):
                    assert verb == "probe", verb
                    assert args[0] == [7, -8, 9], args
                    assert isinstance(args[0], list), args
                    return "ok"

                session.publish("svc", svc)
                published.set()
                await session.serve()
                break

        hosted = asyncio.ensure_future(serve_one())
        session = await tcp_connect(tcp.locator("127.0.0.1", server.port))
        session.serve()
        await asyncio.wait_for(published.wait(), timeout=5)
        svc_ref = await session.fetch("svc")
        reply = await session.send(svc_ref, "probe", [array.array("q", [7, -8, 9])])
        assert reply == "ok", reply
        await session.close()
        await asyncio.wait_for(hosted, timeout=5)
    finally:
        await server.close()


def main() -> int:
    host_actors.observer()
    assert not _lifecycle_closed(LIFECYCLE_ACTIVE)
    assert _lifecycle_closed(LIFECYCLE_CLOSED)
    for decode in (_lifecycle_closed, _provenance_from_abi):
        try:
            decode(0xFFFF_FFFF)
        except (GlowcapError, ValueError):
            pass
        else:
            raise AssertionError("unknown FFI discriminant was normalized")
    asyncio.run(failures._integers_too_wide_for_their_c_field_are_refused())
    print("python test OK: integers too wide for their C field are refused")
    host_lifecycle._a_host_clears_the_key_material_it_was_made_from()
    print("python test OK: a Host clears the key material it was made from")
    failures._stale_archive_is_refused_before_use()
    failures._dial_reports_require_fresh_local_causes()
    failures._publication_miss_query_respects_provenance()
    failures._driver_failure_preserves_carrier_detail()
    failures._gift_id_completion_preserves_ffi_refusal()
    vow_lifetime.retired_gc_ignores_late_finalizers()
    asyncio.run(vow_lifetime.abandoned_vow_drops_pending_completion())
    asyncio.run(vow_lifetime.late_outcomes_count_only_live_rows())
    asyncio.run(vow_lifetime.refused_observation_reclaims_a_delivered_result())
    asyncio.run(vow_lifetime.promise_adoption_releases_every_post_mint_failure())
    print("python test OK: a dropped promise abandons its local completion row")
    asyncio.run(transport_ends.run())
    asyncio.run(memory_wait.run())
    asyncio.run(memory_wait.run_floor())
    asyncio.run(refused_releases.run())
    asyncio.run(failures._host_owns_async_behavior_settlement_failure())
    print("python test OK: Host shutdown owns async behavior settlement failure")
    asyncio.run(iroh_failures._iroh_read_returns_one_chunk())
    print("python test OK: each iroh read returns one owned chunk before parking again")
    asyncio.run(iroh_failures._iroh_readiness_failure_settles_waiters_exactly())
    print("python test OK: iroh readiness faults settle every waiter exactly")
    asyncio.run(iroh_failures._iroh_cancel_failure_never_skips_cleanup())
    print("python test OK: a failed iroh cancel never skips the close and reaches the dial's caller")
    asyncio.run(iroh_failures._iroh_interrupted_close_settles_every_dial())
    print("python test OK: an interrupted iroh close still settles every dial")
    asyncio.run(iroh_failures._iroh_interrupt_in_a_connection_close_settles_every_dial())
    print("python test OK: an interrupt in an iroh connection close still settles every dial")
    asyncio.run(iroh_failures._iroh_transport_close_releases_the_netlayer_after_a_failure())
    print("python test OK: a failed iroh transport close still releases the netlayer and keeps its first failure")
    asyncio.run(iroh_failures._iroh_failed_dial_rollback_joins_the_netlayer_release())
    print("python test OK: a failed dial's rollback joins the netlayer release it started")
    asyncio.run(iroh_failures._iroh_transport_wait_closed_joins_after_a_failed_close())
    print("python test OK: an iroh transport joins its netlayer release after a failed close")
    asyncio.run(iroh_failures._iroh_loop_close_runs_every_step_after_a_failure())
    print("python test OK: a failed iroh connection close still closes every other connection")
    asyncio.run(iroh_failures._iroh_transport_close_runs_every_step_in_order_after_an_interrupt())
    print("python test OK: an interrupted iroh transport close runs every step in order")
    asyncio.run(failures._local_tell_failure_belongs_to_host())
    print("python test OK: local tell failure enters its Host diagnostic seam")
    asyncio.run(failures._a_released_host_refuses_a_gift_id())
    asyncio.run(refused_answers.run())
    asyncio.run(one_failure.run())
    failures._interrupt_during_lease_join_still_releases_once()
    print("python test OK: an interrupted lease join still releases the handle once")
    failures._netlayer_joins_children_after_failure()
    finalizer_reentry.run()
    failures._ffi_finalizer_failure_is_nonfatal_and_observable()
    print("python test OK: FFI finalizer failures stay nonfatal and observable")
    failures._parent_release_waits_for_a_collected_child()
    print("python test OK: a parent handle is released after a collected child")
    allocator_failures._callback_exceptions_are_contained()
    print("python test OK: allocator callback exceptions stay nonfatal and observable")
    driver_release.run()
    loop_fairness.run()
    print("python test OK: refused live driver releases stay owned and recur")
    runtime.run_managed(runtime._missing_connector_retains_cause())
    runtime.run_managed(runtime._connector_install_is_transactional())
    runtime.run_managed(runtime._cancelled_dial_does_not_report_failure())
    runtime.run_managed(runtime._cancelled_connector_dependency_settles_its_dial())
    runtime.run_managed(runtime._cancelled_connector_dependency_settles_its_dial(cancel_worker=True))
    runtime.run_managed(connectors._closing_host_finishes_after_its_dial_is_cancelled())
    connectors._connector_realizer_arity_is_checked_at_construction()
    runtime.run_managed(runtime._unrenderable_connector_failure_settles_its_dial())
    runtime.run_managed(allocator_failures._refused_success_report_rechecks_the_established_dial())
    runtime.run_managed(allocator_failures._refused_success_report_rechecks_the_established_dial(retire=True))
    runtime.run_managed(allocator_failures._refused_pending_mint_retires_its_channel())
    runtime.run_managed(allocator_failures._cancel_arm_can_run_inside_its_own_dial_worker())
    runtime.run_managed(allocator_failures._drain_failure_keeps_the_actions_already_popped())
    runtime.run_managed(host_lifecycle._a_burst_of_kicks_shares_one_waiting_drain())
    runtime.run_managed(host_lifecycle._a_behavior_tells_from_any_call_that_runs_it())
    runtime.run_managed(host_lifecycle._a_trace_observer_can_close_the_session_it_observes())
    runtime.run_managed(runtime._driver_completion_preserves_failure_category())
    runtime.run_managed(runtime_open.is_transactional())
    runtime.run_managed(runtime_open.cancelled_entry_and_close())
    print("python test OK: Runtime.open preserves caller-owned Hosts across failed provider setup")
    runtime.run_managed(runtime_open.options_reach_the_host())
    runtime.run_managed(runtime_open.frame_cap_zero_is_refused())
    print("python test OK: Runtime.open forwards Host options and adopt_host refuses each by name")
    print("python test OK: connector installation is transactional")
    sturdyref = parse_sturdyref(
        "ocapn://wy46gxdweyqn5m7ntzwlxinhdia2jjanlsh37gxklwhfec7yxqr4k3qd.onion/s/"
        "eQjP4nR28ffX5eoNCK5DWH6DT_d7BIqD3-My459CUbU",
        "v1_0",
    )
    assert sturdyref.locator.transport == "onion"
    assert sturdyref.swissnum == bytes.fromhex(
        "79 08 cf e2 74 76 f1 f7 d7 e5 ea 0d 08 ae 43 58 7e 83 4f f7 7b 04 8a 83 df e3 32 e3 9f 42 51 b5"
    )
    formatted_sturdyref = format_sturdyref(tcp.locator("127.0.0.1", 9045), b"durable:0123456789abcdef", "next")
    assert parse_sturdyref(formatted_sturdyref, "next").swissnum == b"durable:0123456789abcdef"
    printed_sturdyref = repr(parse_sturdyref(formatted_sturdyref, "next"))
    assert "9045" in printed_sturdyref and "durable" not in printed_sturdyref, printed_sturdyref

    try:
        Ref(1)
        raise AssertionError("application code must not construct capability ids")
    except TypeError:
        pass

    # The linked library reports the ABI version the binding was built against.
    assert abi_version() == (VERSION_MAJOR, VERSION_MINOR, VERSION_PATCH), abi_version()

    value_ownership.run()
    print("python test OK: C argument bytes borrow immutable Python storage")

    with Context() as diagnostic_context:
        diagnostic_context._report_failure(
            layer=FAILURE_LAYER_TRANSPORT,
            scope=FAILURE_SCOPE_LISTENER,
            operation="listener.close",
            primary_name="CloseFailed",
            primary_result=ERR_IO,
            primary_message="socket refused shutdown",
            scope_id=31,
            operation_id=47,
            secondary_result=ERR_INTERNAL,
            secondary_name="ReleaseFailed",
            secondary_message="descriptor remained live",
            secondary_count=2,
        )
        taken = diagnostic_context.take_failures()
        assert len(taken) == 1, taken
        failure = taken[0]
        assert failure.sequence == 1 and failure.dropped_before == 0, failure
        assert failure.layer is FailureLayer.TRANSPORT, failure
        assert failure.scope is FailureScope.LISTENER, failure
        assert failure.scope_id == 31 and failure.operation_id == 47, failure
        assert failure.primary_result == ERR_IO, failure
        assert failure.secondary_result == ERR_INTERNAL, failure
        assert failure.secondary_count == 2, failure
        assert failure.operation == "listener.close", failure
        assert failure.primary_name == "CloseFailed", failure
        assert failure.primary_message == "socket refused shutdown", failure
        assert failure.secondary_name == "ReleaseFailed", failure
        assert failure.secondary_message == "descriptor remained live", failure
        assert diagnostic_context.next_failure() is None
    print("python test OK: Context preserves the cross-language FFI failure vector exactly once")

    host_lifecycle.run()
    host_actors.run()
    # Run a real frame over a TCP socket: one frame, loopback. The blocking TCP
    # shuttle is its own à-la-carte archive, composed from `glowcap.tcp`.
    with TcpNetlayer() as nl:
        listener = nl.listen("127.0.0.1", 0)
        port = listener.port()
        received: list[bytes] = []

        def serve() -> None:
            accepted = listener.accept()
            received.append(accepted.read_frame())
            accepted.close()

        thread = threading.Thread(target=serve)
        thread.start()
        client = nl.connect("127.0.0.1", port)
        client.write_frame(b"<8'op:abort3\"bye>")
        thread.join()
        assert received == [b"<8'op:abort3\"bye>"], received
    assert client._ffi.closed and listener._ffi.closed, (
        "TCP netlayer release must retire its borrowed child handles first"
    )
    client.close()
    listener.close()

    # A dropped wrapper still owns its FFI handle. Listener collection must
    # stop accepting, and endpoint collection must close the connected socket;
    # otherwise the parent's WeakSet silently forgets leaked C authority.
    with TcpNetlayer() as nl:
        orphan_listener = nl.listen("127.0.0.1", 0)
        orphan_port = orphan_listener.port()
        del orphan_listener
        gc.collect()
        with socket.socket() as probe:
            probe.settimeout(1)
            assert probe.connect_ex(("127.0.0.1", orphan_port)) != 0

        listener = nl.listen("127.0.0.1", 0)
        peer = socket.create_connection(("127.0.0.1", listener.port()), timeout=1)
        orphan_endpoint = listener.accept()
        del orphan_endpoint
        gc.collect()
        peer.settimeout(1)
        assert peer.recv(1) == b""
        peer.close()
        listener.close()

    # ctypes may release the GIL in every blocking transport call. Closing a
    # connection or its owner must interrupt a blocked read, join that lease,
    # and only then free FFI storage.
    nl = TcpNetlayer()
    listener = nl.listen("127.0.0.1", 0)
    peer = socket.create_connection(("127.0.0.1", listener.port()), timeout=1)
    accepted = listener.accept()
    entered = threading.Event()
    read_errors: list[BaseException] = []

    def blocked_tcp_read() -> None:
        entered.set()
        try:
            accepted.read_frame()
        except BaseException as exc:
            read_errors.append(exc)

    reader = threading.Thread(target=blocked_tcp_read, daemon=True)
    reader.start()
    assert entered.wait(1)
    transports._wait_for_ffi_call(accepted, "TCP read")
    assert reader.is_alive(), "the empty TCP connection did not block read"
    accepted.close()
    reader.join(timeout=2)
    assert not reader.is_alive(), "TCP close did not join a blocked read"
    assert read_errors, "TCP shutdown did not interrupt a blocked read"
    peer.close()
    listener.close()
    nl.release()

    nl = TcpNetlayer()
    listener = nl.listen("127.0.0.1", 0)
    entered = threading.Event()
    accept_errors: list[BaseException] = []

    def blocked_tcp_accept() -> None:
        entered.set()
        try:
            listener.accept()
        except BaseException as exc:
            accept_errors.append(exc)

    accepter = threading.Thread(target=blocked_tcp_accept, daemon=True)
    accepter.start()
    assert entered.wait(1)
    transports._wait_for_ffi_call(listener, "TCP accept")
    assert accepter.is_alive(), "the empty TCP listener did not block accept"
    nl.release()
    accepter.join(timeout=2)
    assert not accepter.is_alive(), "TCP owner release did not join a blocked accept"
    assert accept_errors, "TCP listener shutdown did not interrupt a blocked accept"

    # The socket-free in-process transport is its own archive too, surfaced as
    # `glowcap.inproc`: a listener binds an opaque designator and a dialer names
    # it, the same frame shuttle as TCP, no kernel socket touched.
    with InprocNetlayer() as nl:
        listener = nl.listen("smoke")
        received_inproc: list[bytes] = []

        def serve_inproc() -> None:
            accepted = listener.accept()
            received_inproc.append(accepted.read_frame())
            accepted.close()

        thread = threading.Thread(target=serve_inproc)
        thread.start()
        client = nl.connect("smoke")
        client.write_frame(b"<8'op:abort3\"bye>")
        thread.join()
        assert received_inproc == [b"<8'op:abort3\"bye>"], received_inproc
    assert client._ffi.closed and listener._ffi.closed, (
        "inproc netlayer release must retire its borrowed child handles first"
    )
    client.close()
    listener.close()

    with InprocNetlayer() as nl:
        orphan_listener = nl.listen("orphan-smoke")
        del orphan_listener
        gc.collect()
        try:
            nl.connect("orphan-smoke")
        except GlowcapError:
            pass
        else:
            raise AssertionError("a collected inproc listener kept FFI authority")

    nl = InprocNetlayer()
    listener = nl.listen("blocked-read")
    client = nl.connect("blocked-read")
    accepted = listener.accept()
    entered = threading.Event()
    read_errors = []

    def blocked_inproc_read() -> None:
        entered.set()
        try:
            accepted.read_frame()
        except BaseException as exc:
            read_errors.append(exc)

    reader = threading.Thread(target=blocked_inproc_read, daemon=True)
    reader.start()
    assert entered.wait(1)
    transports._wait_for_ffi_call(accepted, "in-process read")
    assert reader.is_alive(), "the empty in-process connection did not block read"
    nl.release()
    reader.join(timeout=2)
    assert not reader.is_alive(), "inproc owner release did not join a blocked read"
    assert read_errors, "inproc shutdown did not interrupt a blocked read"
    client.close()

    nl = InprocNetlayer()
    listener = nl.listen("blocked-accept")
    entered = threading.Event()
    accept_errors = []

    def blocked_inproc_accept() -> None:
        entered.set()
        try:
            listener.accept()
        except BaseException as exc:
            accept_errors.append(exc)

    accepter = threading.Thread(target=blocked_inproc_accept, daemon=True)
    accepter.start()
    assert entered.wait(1)
    transports._wait_for_ffi_call(listener, "in-process accept")
    assert accepter.is_alive(), "the empty in-process listener did not block accept"
    nl.release()
    accepter.join(timeout=2)
    assert not accepter.is_alive(), "inproc owner release did not join a blocked accept"
    assert accept_errors, "inproc listener shutdown did not interrupt a blocked accept"

    print("python test OK: the blocking TCP and in-process transports shuttled a frame")

    transports._ipv6_hosts_keep_their_brackets_in_every_locator()
    runtime.run_managed(transports._noise_only_runtime_refuses_a_plain_tcp_locator())
    print("python test OK: a noise-only runtime refuses a plain tcp locator and connects to a noise locator")
    runtime.run_managed(transports._plain_only_runtime_connects_plain_and_refuses_sealed())
    print("python test OK: a plain-only runtime connects to a plain locator and refuses a noise locator")
    runtime.run_managed(transports._an_empty_profile_list_is_refused_when_the_provider_installs())
    print("python test OK: an empty TCP profile list is refused at install")
    transports._onion_against_a_fake_daemon()
    print("python test OK: the onion transport reached a fake Tor and reported its service")
    asyncio.run(transports._closing_an_unstarted_loop_leaves_the_event_loop_running())
    print("python test OK: closing a loop that never started leaves the event loop running")

    transports._loop_archive_stepping_parity()
    print(
        "python test OK: the public Session surface ran over the driver archive — connect, fetch, an eventual-send round trip, VowBroken, and close"
    )

    runtime.run_managed(conversation._allocator_context_round_trip())
    print("python test OK: drove a published counter round-trip from a context-backed Host")

    runtime.run_managed(conversation._live_trace_produces_timeline())
    print("python test OK: the live trace produced the timeline schema for a whole conversation")

    runtime.run_managed(reference_ownership.run())
    runtime.run_managed(conversation._async_behavior_defers())
    print("python test OK: an async behavior deferred its answer onto a resolver vow and settled off-turn")

    runtime.run_managed(conversation._capnp_codec_round_trip())
    print("python test OK: a capnp session opens and big-integer + keyword args round-trip")

    runtime.run_managed(_typed_integer_array_sends_as_a_list())
    print("python test OK: an array.array('q') argument arrives as a list of integers")

    runtime.run_managed(conversation._empty_codec_is_not_the_default())
    print("python test OK: an empty codec offer is refused, not rewritten as Syrup")

    runtime.run_managed(conversation._feed_refusals_are_typed())
    print("python test OK: an over-cap frame refuses typed and a refused frame carries its abort cause")

    runtime.run_managed(conversation._tightened_admission_cap_refuses())
    print("python test OK: a tightened session limit refuses a frame the default cap admits")
    runtime.run_managed(conversation._runtime_frame_cap_refuses_over_cap())
    print("python test OK: Runtime.open frame_cap sizes the Host's admission cap")

    runtime.run_managed(conversation._disconnect_rejects_pending_send())
    print("python test OK: an outstanding send rejects on disconnect")

    runtime.run_managed(lifecycle._listen_surfaces_bound_port())
    print("python test OK: high-level listen() surfaces the bound port and accepts")

    runtime.run_managed(lifecycle._rude_probe_cannot_close_the_listener())
    print("python test OK: a rude probe cannot close the listener")

    runtime.run_managed(lifecycle._supplied_host_tcp_listener_ownership())
    print("python test OK: supplied TCP Hosts transfer to the driver transactionally")

    runtime.run_managed(lifecycle._failed_listener_preserves_supplied_host())
    print("python test OK: failed listener setup preserves its supplied Host for retry")

    runtime.run_managed(lifecycle._listener_close_preserves_sibling())
    print("python test OK: closing one listener preserves a sibling listener")

    runtime.run_managed(lifecycle._host_release_joins_dial_task())
    print("python test OK: Host close joins every registered DIAL task")

    runtime.run_managed(lifecycle._supplied_host_iroh_listener_ownership())
    print("python test OK: supplied iroh Hosts transfer to the resident driver")

    runtime.run_managed(lifecycle._proof_refusal_releases_minted_session())
    print("python test OK: proof refusal releases the newly minted session")

    runtime.run_managed(lifecycle._cancelled_endpoint_open_joins_release())
    print("python test OK: repeated cancellation joins iroh and WebRTC endpoint release")

    runtime.run_managed(lifecycle._iroh_close_joins_after_cancellation())
    print("python test OK: canceled iroh close still joins FFI teardown")

    runtime.run_managed(lifecycle._session_close_joins_owned_transport_release())
    print("python test OK: Session.close joins owned transport teardown")

    runtime.run_managed(lifecycle._session_repeated_close_joins_published_failure())
    print("python test OK: repeated Session.close joins its published failure")

    runtime.run_managed(lifecycle._session_close_retains_every_terminal_failure())
    print("python test OK: Session.close retains every terminal failure in order")

    runtime.run_managed(lifecycle.cancelled_close_waiter_preserves_transport_coordinator())
    print("python test OK: canceled close waiter preserves transport retirement")

    runtime.run_managed(lifecycle.cancelled_loop_close_waiter_preserves_terminal_chain())
    print("python test OK: canceled loop close waiter preserves terminal evidence")

    runtime.run_managed(lifecycle.partner_release_keeps_a_freed_handle_from_loop_close())
    print("python test OK: a partner's release keeps the freed handle from loop close")

    runtime.run_managed(lifecycle.passive_observers_join_physical_retirement())
    runtime.run_managed(lifecycle.passive_observers_join_physical_retirement(pending_writer=True))
    print("python test OK: passive retirement joins the channel and its writer")

    runtime.run_managed(lifecycle._session_wire_failure_is_exact_and_retired())
    print("python test OK: Session wire failure is exact and joins retirement")

    runtime.run_managed(lifecycle._host_close_joins_session_transport_failure())
    runtime.run_managed(lifecycle._host_close_joins_session_transport_failure(asynchronous=True))
    runtime.run_managed(lifecycle._host_close_joins_session_transport_failure(asynchronous=True, retired=True))
    print("python test OK: Host close preserves a session transport-close failure")
    runtime.run_managed(lifecycle._loop_close_joins_session_retirement(through_host=True))
    runtime.run_managed(lifecycle._loop_close_joins_session_retirement(through_host=False))
    print("python test OK: adopted Host and driver close join session retirement")

    runtime.run_managed(lifecycle._cancelled_session_close_waiter_does_not_stop_driver())
    print("python test OK: canceled Session.close waiter leaves the shared close driver running")

    runtime.run_managed(lifecycle._observe_session_retirement_without_serve_or_close())
    print("python test OK: Session.closed observes retirement without serve or close")

    runtime.run_managed(lifecycle._repeated_host_close_observes_recorded_timeout())
    print("python test OK: repeated Host.close observes the recorded finish timeout")

    runtime.run_managed(lifecycle._loop_finish_close_reports_finite_grace_timeout())
    print("python test OK: a loop finish close that outlives its finite grace reports the typed timeout")

    runtime.run_managed(lifecycle._silent_loop_dial_reaches_ffi_handshake_deadline())
    print("python test OK: a silent loop dial reaches glowcap's FFI handshake deadline")

    runtime.run_managed(lifecycle._host_close_shuts_a_still_open_listener())
    print("python test OK: Host.close completes over an open listener and ends its accept stream")

    runtime.run_managed(lifecycle._host_enliven_refuses_with_would_block_while_the_peer_handshakes())
    print("python test OK: Host.enliven refuses with would-block while the peer handshakes")

    runtime.run_managed(verbs._structured_args_round_trip())
    print("python test OK: a Set round-trips as a Set, a nested capability stays sendable, a break is typed")

    runtime.run_managed(verbs._enliven_round_trips_then_caches())
    print("python test OK: a sturdyref enlivens to a live capability, and a repeat enliven hits the cache")

    runtime.run_managed(verbs._unproved_redeem_names_the_identity_reason())
    print("python test OK: an unproved redeem refuses with the named identity reason both forms share")

    runtime.run_managed(verbs._distributed_release_reaches_each_capability_home())
    print("python test OK: distributed release reaches fetched, replied, and delivered capability homes")

    runtime.run_managed(verbs._fetch_failed_is_typed())
    print("python test OK: a non-capability fetch raises the typed FetchFailed")

    runtime.run_managed(pipeline.drives_chain())
    print("python test OK: promise pipelining drives one batch and refuses a colliding vow from another Host")

    runtime.run_managed(pipeline.passes_a_pending_promise())
    print("python test OK: a pending promise passes as a capability, bare and nested, and a plain Future is refused")

    runtime.run_managed(verbs._turn_spawn_survives_originating_port_close())
    print("python test OK: turn-time spawn uses the Host after the originating Port closes")

    runtime.run_managed(pipeline.unawaited_break_stays_silent())
    print("python test OK: an unawaited send is an asyncio.Future whose far break stays silent")

    runtime.run_managed(pipeline.projections_reach_a_field())
    print("python test OK: pipelined projections untag->index reach a field, and a late source await still settles")

    runtime.run_managed(verbs._forwarding_proxies_over_the_wire())
    print("python test OK: forwarding proxies forward, attenuate, and revoke over the wire")

    runtime.run_managed(verbs._forwarding_proxy_local_call())
    print("python test OK: a forwarding proxy answers its host's own local call (local and far target)")

    runtime.run_managed(verbs._mid_turn_driving_verb_breaks_the_answer())
    print("python test OK: a behavior's mid-turn driving verb is refused and breaks its own answer")

    runtime.run_managed(verbs._mid_turn_host_release_orders_sessions_before_host())
    print("python test OK: callback-time Host close records FFI intent")

    runtime.run_managed(transports._send_redeeming_surfaces_the_direct_exporter())
    print(
        "python test OK: send_redeeming surfaces the redeemed exporter session, and a reply capability hosted on it routes"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
