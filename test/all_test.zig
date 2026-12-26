//! Select the test suites by layer. `zig build test -Dtest-layer=engine,driver`
//! compiles only those layers' files while iterating. The bare step compiles
//! all layers. CI partitions the shipped-mode compile and checks full coverage.

const std = @import("std");
const selection = @import("test_layers");
const Layer = enum { loam, root, foundation, crypto, sealed, codec, engine, driver, model, net, session, actors, c_abi };
/// Which layers compile, resolved once so each `wanted` call is one lookup
/// and the selection's length never grows the comptime branch budget.
const wanted_layers = blk: {
    var mask = std.enums.EnumArray(Layer, bool).initFill(selection.layers.len == 0);
    for (selection.layers) |selected| {
        const layer = for (std.enums.values(Layer)) |layer| {
            if (std.mem.eql(u8, @tagName(layer), selected)) break layer;
        } else @compileError("unknown test layer: " ++ selected);
        mask.set(layer, true);
    }
    break :blk mask;
};

fn wanted(comptime layer: Layer) bool {
    return wanted_layers.get(layer);
}

comptime {
    // Shared support runs its own tests whichever layers compile.
    _ = @import("support/failing_once.zig");
    _ = @import("support/poison.zig");
    if (wanted(.loam)) {
        _ = @import("loam/core/store_test.zig");
        _ = @import("loam/core/backend_test.zig");
        _ = @import("loam/core/engine_test.zig");
        _ = @import("loam/core/evaluation_test.zig");
        _ = @import("loam/core/names_test.zig");
        _ = @import("loam/core/cache_commit_test.zig");
        _ = @import("loam/core/read_ahead_test.zig");
        _ = @import("loam/core/collection_test.zig");
        _ = @import("loam/core/collection_resume_test.zig");
        _ = @import("loam/core/collection_custody_test.zig");
        _ = @import("loam/hosting/actors_test.zig");
        _ = @import("loam/hosting/retry_gate_test.zig");
        _ = @import("loam/hosting/failure_test.zig");
        _ = @import("loam/hosting/reference_test.zig");
        _ = @import("loam/hosting/live_epoch_test.zig");
        _ = @import("loam/hosting/live_reference_test.zig");
        _ = @import("loam/hosting/reference_window_test.zig");
        _ = @import("loam/hosting/reference_metadata_test.zig");
        _ = @import("loam/hosting/reference_scratch_test.zig");
        _ = @import("loam/hosting/ingress_capacity_test.zig");
        _ = @import("loam/hosting/wire_test.zig");
        _ = @import("loam/hosting/arguments_test.zig");
        _ = @import("loam/hosting/continuation_test.zig");
        _ = @import("loam/hosting/read_scope_test.zig");
        _ = @import("loam/hosting/discovery_test.zig");
        _ = @import("loam/hosting/worker_test.zig");
        _ = @import("loam/hosting/read_failure_test.zig");
        _ = @import("loam/access/hosting_test.zig");
        _ = @import("loam/access/registration_test.zig");
        _ = @import("loam/access/callback_context_test.zig");
        _ = @import("loam/access/content_graph_test.zig");
        _ = @import("loam/access/content_graph_hosted_test.zig");
        _ = @import("loam/access/continuation_hosted_test.zig");
        _ = @import("loam/access/read_scope_hosted_test.zig");
        _ = @import("loam/access/graph_read_scope_test.zig");
        _ = @import("loam/access/reference_test.zig");
        _ = @import("loam/access/hosting_wire_test.zig");
        _ = @import("loam/access/sharing_test.zig");
        _ = @import("loam/access/tree_hosted_test.zig");
        _ = @import("loam/access/mutation_test.zig");
        _ = @import("loam/access/retry_window_test.zig");
        _ = @import("loam/access/mutation_depth_test.zig");
        _ = @import("loam/access/management_test.zig");
        _ = @import("loam/access/value_record_test.zig");
        _ = @import("loam/access/resource_lifecycle_test.zig");
        _ = @import("loam/access/description_test.zig");
        _ = @import("loam/core/record_test.zig");
        _ = @import("loam/access/graph_test.zig");
        _ = @import("loam/access/scope_test.zig");
        _ = @import("loam/access/resource_view_test.zig");
        _ = @import("loam/access/resource_record_test.zig");
        _ = @import("loam/access/grant_view_test.zig");
        _ = @import("loam/access/grant_record_test.zig");
        _ = @import("loam/access/change_history_test.zig");
        _ = @import("loam/access/observation_test.zig");
        _ = @import("loam/access/observation_lifetime_test.zig");
        _ = @import("loam/access/identity_registry_test.zig");
        _ = @import("loam/access/maintenance_test.zig");
        _ = @import("loam/access/observation_hosted_test.zig");
        _ = @import("loam/access/owner_test.zig");
        _ = @import("loam/access/owner_composed_test.zig");
        _ = @import("loam/access/directory_edit_test.zig");
        _ = @import("loam/access/owner_index_test.zig");
        _ = @import("loam/access/stored_capability_test.zig");
        _ = @import("loam/access/stored_capability_memory_test.zig");
        _ = @import("loam/access/stored_capability_record_test.zig");
        _ = @import("loam/access/owner_records_test.zig");
        _ = @import("loam/access/policy_test.zig");
        _ = @import("loam/access/applicability_test.zig");
        _ = @import("loam/access/grants_test.zig");
        _ = @import("loam/access/grant_limits_test.zig");
        _ = @import("loam/access/grant_memory_test.zig");
        _ = @import("loam/access/grant_events_test.zig");
        _ = @import("loam/access/grant_transaction_test.zig");
        _ = @import("loam/access/grant_transaction_memory_test.zig");
        _ = @import("loam/access/graph_reservation_test.zig");
        _ = @import("loam/access/grant_capability_test.zig");
        _ = @import("loam/access/grant_capability_memory_test.zig");
        _ = @import("loam/collections/fuzz_test.zig");
        _ = @import("loam/collections/persistent_map_test.zig");
    }
    if (wanted(.root)) {
        _ = @import("api_surface_test.zig");
    }
    if (wanted(.foundation)) {
        _ = @import("foundation/utf8_test.zig");
        _ = @import("foundation/break_cause_test.zig");
        // Oracle protocol tests run under `zig build oracle-check` only.
        _ = @import("foundation/frame_test.zig");
        _ = @import("foundation/id_test.zig");
        _ = @import("foundation/id_issuer_test.zig");
        _ = @import("foundation/thread_affinity_test.zig");
        _ = @import("foundation/identity_hash_test.zig");
        _ = @import("foundation/handle_table_test.zig");
        _ = @import("foundation/bearer_table_test.zig");
        _ = @import("foundation/inline_rows_test.zig");
        _ = @import("foundation/spill_test.zig");
        _ = @import("foundation/failure_chain_test.zig");
        _ = @import("foundation/carried_error_test.zig");
        _ = @import("foundation/stream_framing_test.zig");
    }
    if (wanted(.crypto)) {
        _ = @import("crypto/keys_test.zig");
    }
    if (wanted(.sealed)) {
        _ = @import("sealed/noise_test.zig");
        _ = @import("sealed/identity_test.zig");
        _ = @import("sealed/channel_test.zig");
        _ = @import("sealed/fuzz_test.zig");
    }
    if (wanted(.codec)) {
        _ = @import("codec/syrup/encode_test.zig");
        _ = @import("codec/syrup/meter_test.zig");
        _ = @import("codec/syrup/render_test.zig");
        _ = @import("codec/syrup/struct_order_test.zig");
        _ = @import("codec/syrup/encode_view_test.zig");
        _ = @import("codec/syrup/decode_test.zig");
        _ = @import("codec/syrup/decode_records_test.zig");
        _ = @import("codec/syrup/decode_slab_test.zig");
        _ = @import("codec/syrup/decode_hints_test.zig");
        _ = @import("codec/syrup/decode/borrowed_test.zig");
        _ = @import("codec/syrup/argument_test.zig");
        _ = @import("codec/syrup/oracle_test.zig");
        _ = @import("codec/syrup/view_test.zig");
        _ = @import("codec/capnp_test.zig");
        _ = @import("codec/capnp_malformed_test.zig");
        _ = @import("codec/capnp_flag_word_test.zig");
        _ = @import("codec/capnp_word_run_test.zig");
        _ = @import("codec/capnp_view_encode_test.zig");
        _ = @import("codec/sequence_length_test.zig");
        _ = @import("codec/struct_slab_test.zig");
        _ = @import("codec/capnp_golden_test.zig");
        _ = @import("codec/whole_frame_test.zig");
        _ = @import("codec/registry_test.zig");
        _ = @import("codec/encode_budget_test.zig");
        _ = @import("codec/fuzz_test.zig");
        _ = @import("codec/codec_equivalence_test.zig");
        _ = @import("codec/reference_row_test.zig");
    }
    if (wanted(.engine)) {
        _ = @import("engine/fuzz_test.zig");
        _ = @import("engine/held_resolution_test.zig");
        _ = @import("engine/allocation_failure_test.zig");
        _ = @import("engine/parse_once_test.zig");
        _ = @import("engine/give_location_test.zig");
        _ = @import("engine/peer/ownership_test.zig");
        _ = @import("engine/peer/encoded_send_test.zig");
        _ = @import("engine/peer/provisional_window_test.zig");
        _ = @import("engine/peer/freight_send_test.zig");
        _ = @import("engine/peer/answer_release_test.zig");
        _ = @import("engine/peer/v1_translation/gc_test.zig");
        _ = @import("engine/peer/v1_translation/oom_test.zig");
        _ = @import("engine/peer/v1_translation/resolver_test.zig");
        _ = @import("engine/peer/v1_translation/shared_resolver_test.zig");
        _ = @import("engine/peer/pipeline_test.zig");
        _ = @import("engine/peer/pipeline_undeliverable_test.zig");
        _ = @import("engine/peer/pipeline_pressure_test.zig");
        _ = @import("engine/peer/pipeline_reply_identity_test.zig");
        _ = @import("engine/peer/pipeline_remote_forward_test.zig");
        _ = @import("engine/peer/pipeline_local_promise_test.zig");
        _ = @import("engine/peer/pipeline_local_promise_drain_test.zig");
        _ = @import("engine/peer/pipeline/fail_closed_test.zig");
        _ = @import("engine/peer/abort_test.zig");
        _ = @import("engine/peer/shortening_test.zig");
        _ = @import("engine/peer/shortening_own_promise_test.zig");
        _ = @import("engine/peer/settling_test.zig");
        _ = @import("engine/peer/listener_discard_test.zig");
        _ = @import("engine/peer/listener_hold_test.zig");
        _ = @import("engine/peer/listener_hold_sequences_test.zig");
        _ = @import("engine/peer/listen_failure_test.zig");
        _ = @import("engine/relay_resolution_test.zig");
        _ = @import("engine/deferred_settlement_test.zig");
        _ = @import("engine/listen_on_far_test.zig");
        _ = @import("engine/resolver_export_test.zig");
        _ = @import("engine/alloc_budget_test.zig");
        _ = @import("engine/resolve_alloc_budget_test.zig");
        _ = @import("engine/listener_fire_budget_test.zig");
        _ = @import("engine/deliver_set_scratch_budget_test.zig");
        _ = @import("engine/footprint_budget_test.zig");
        _ = @import("engine/gc_churn_test.zig");
        _ = @import("engine/completion_seam_test.zig");
        _ = @import("engine/negotiation_test.zig");
        _ = @import("engine/abort_projection_test.zig");
        _ = @import("engine/error_taxonomy_test.zig");
        _ = @import("engine/value_depth_policy_test.zig");
        _ = @import("engine/pipeline_test.zig");
        _ = @import("engine/projection_test.zig");
        _ = @import("engine/resolve_window_test.zig");
        _ = @import("engine/fetch_test.zig");
        _ = @import("engine/bootstrap_test.zig");
        _ = @import("engine/sturdyref_test.zig");
        _ = @import("engine/sturdyref_generation_test.zig");
        _ = @import("engine/gift_registry_test.zig");
        _ = @import("engine/gift_registry_budget_test.zig");
        _ = @import("engine/cross_peer/authority_test.zig");
        _ = @import("engine/cross_peer/withdraw_test.zig");
        _ = @import("engine/cross_peer/parked_test.zig");
        _ = @import("engine/cross_peer/parked_released_answer_test.zig");
        _ = @import("engine/cross_peer/parked_admission_test.zig");
        _ = @import("engine/cross_peer/parked_marks_test.zig");
        _ = @import("engine/cross_peer/capnp_test.zig");
        _ = @import("engine/pairing/handshake_test.zig");
        _ = @import("engine/pairing/route_vocabulary_test.zig");
        _ = @import("engine/pairing/offers_test.zig");
        _ = @import("engine/pairing/signature_test.zig");
        _ = @import("engine/pairing/resolver_test.zig");
        _ = @import("engine/node/tables_test.zig");
        _ = @import("engine/node/proxy_test.zig");
        _ = @import("engine/node/proxy/convergence_test.zig");
        _ = @import("engine/node/proxy/lifecycle_test.zig");
        _ = @import("engine/node/proxy/settling_consumers_test.zig");
        _ = @import("engine/node/proxy/listener_hold_test.zig");
        _ = @import("engine/node/gift_test.zig");
        _ = @import("engine/node/staged_order_test.zig");
        _ = @import("engine/node/answer_settlement_test.zig");
        _ = @import("engine/node/gift_failure_test.zig");
        _ = @import("engine/node/relay_failure_test.zig");
        _ = @import("engine/node/staged_local_promise_test.zig");
        _ = @import("engine/node/dial_test.zig");
        _ = @import("engine/node/relief_latch_test.zig");
        _ = @import("engine/node/dial/allocation_test.zig");
        _ = @import("engine/node/dial/id_route_test.zig");
        _ = @import("engine/node/dial/exporter_cache_test.zig");
        _ = @import("engine/node/dial/conflict_test.zig");
        _ = @import("engine/node/dial/cancellation_test.zig");
        _ = @import("engine/node/withdraw_test.zig");
        _ = @import("engine/node/enroll_test.zig");
        _ = @import("engine/node/relay_test.zig");
        _ = @import("engine/node/relay_pipeline_test.zig");
        _ = @import("engine/node/chains/routes_test.zig");
        _ = @import("engine/node/chains/withdrawals_test.zig");
        _ = @import("engine/node/chains/gifts_test.zig");
        _ = @import("engine/node/chains/proxies_test.zig");
        _ = @import("engine/node/chains/proxy_positions_test.zig");
        _ = @import("engine/node/chains/windows_test.zig");
        _ = @import("engine/node/chains/mentions_test.zig");
    }
    if (wanted(.driver)) {
        _ = @import("driver/fuzz_test.zig");
        _ = @import("driver/promise_argument_test.zig");
        _ = @import("driver/promise_owner_test.zig");
        _ = @import("driver/vow_capability_test.zig");
        _ = @import("driver/vow_capability_bounds_test.zig");
        _ = @import("driver/vow_capability_chain_test.zig");
        _ = @import("driver/vow_capability_local_test.zig");
        _ = @import("driver/held_break_test.zig");
        _ = @import("driver/promise_cleanup_release_test.zig");
        _ = @import("driver/promise_chain_release_test.zig");
        _ = @import("driver/off_turn_settle_test.zig");
        _ = @import("driver/settle_pressure_test.zig");
        if (@import("builtin").target.os.tag == .linux) {
            _ = @import("driver/host_runtime_multiplexed/lifecycle_test.zig");
            _ = @import("driver/host_runtime_multiplexed/park_test.zig");
            _ = @import("driver/host_runtime_multiplexed/parked_input_test.zig");
            _ = @import("driver/host_runtime_multiplexed/zig_server_test.zig");
            _ = @import("driver/host_runtime_multiplexed/conversation_test.zig");
            _ = @import("driver/host_runtime_multiplexed/completion_resident_test.zig");
            _ = @import("driver/host_runtime_multiplexed/provider_test.zig");
            _ = @import("driver/host_runtime_multiplexed/wait_scratch_test.zig");
            _ = @import("driver/host_runtime_multiplexed/descriptor_pressure_test.zig");
            _ = @import("driver/session_wire_fault_test.zig");
            _ = @import("driver/host_runtime_step/dial_retry_test.zig");
            _ = @import("driver/host_runtime_step/accept_refusal_test.zig");
        }
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("driver/host_runtime_step/serve_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("driver/host_runtime_multiplexed/external_short_write_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("driver/host_runtime_multiplexed/park_watch_test.zig");
        _ = @import("driver/host_runtime_step/flood_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("driver/host_runtime_step/deferred_release_claim_test.zig");
        _ = @import("driver/host_runtime_step/refused_partner_release_test.zig");
        _ = @import("driver/host_runtime_step/staged_dial_test.zig");
        _ = @import("driver/host_runtime_step/dial_admission_test.zig");
        _ = @import("driver/host_runtime_step/held_input_test.zig");
        _ = @import("driver/host_runtime_step/wake_test.zig");
        _ = @import("driver/host_runtime_step/yield_test.zig");
        _ = @import("driver/host_runtime_step/outbound_pressure_test.zig");
        _ = @import("driver/host_runtime_step/attend_pressure_test.zig");
        _ = @import("driver/host_runtime_step/close_owed_output_test.zig");
        _ = @import("driver/host_runtime_step/close_pressure_test.zig");
        _ = @import("driver/host_runtime_step/failed_read_close_test.zig");
        _ = @import("driver/host_runtime_step/transport_end_test.zig");
        _ = @import("driver/host_runtime_step/lost_release_test.zig");
        _ = @import("driver/host_runtime_step/feed_pressure_test.zig");
        _ = @import("driver/host_runtime_step/core_retry_test.zig");
        _ = @import("driver/host_runtime_step/resident_retry_test.zig");
        _ = @import("driver/host_runtime_multiplexed/completion_rearm_test.zig");
        _ = @import("driver/host_runtime_step/core_retry_callers_test.zig");
        _ = @import("driver/host_runtime_step/core_retry_open_test.zig");
        _ = @import("driver/host_runtime_step/enliven_test.zig");
        _ = @import("driver/host_runtime_step/enliven_decision_test.zig");
        _ = @import("driver/host_runtime_step/enliven_rewake_test.zig");
        _ = @import("driver/host_runtime_step/enliven_deadline_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_edges_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_faces_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_exits_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_waits_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_closes_test.zig");
        _ = @import("driver/host_runtime_step/redeem_report_terminal_test.zig");
        _ = @import("driver/host_runtime_step/unattended_close_test.zig");
        _ = @import("driver/host_runtime_step/sweep_edges_test.zig");
        _ = @import("driver/host_runtime_step/held_list_test.zig");
        _ = @import("driver/host_runtime_step/relief_seat_test.zig");
        _ = @import("driver/host_runtime_multiplexed/external_resident_test.zig");
        _ = @import("driver/host_runtime_multiplexed/external_close_failure_test.zig");
        _ = @import("driver/host_runtime_multiplexed/close_progress_test.zig");
        _ = @import("driver/host_runtime_multiplexed/detached_abort_test.zig");
        _ = @import("driver/host_runtime_multiplexed/inproc_resident_test.zig");
        _ = @import("driver/host_runtime_multiplexed/relay_resident_test.zig");
        _ = @import("driver/host_runtime_multiplexed/noise_tcp_resident_test.zig");
        _ = @import("driver/host_runtime_multiplexed/onion_resident_test.zig");
        _ = @import("driver/host_runtime_multiplexed/stream_stack_test.zig");
        _ = @import("driver/session_loopback_test.zig");
        _ = @import("driver/session_fault_test.zig");
        _ = @import("driver/server_accept_refusal_test.zig");
        _ = @import("driver/served_byte_fed_test.zig");
        _ = @import("driver/host_runtime_handoff_test.zig");
        _ = @import("driver/core_host.zig");
        _ = @import("driver/value_views_test.zig");
        _ = @import("driver/sealed_channel_test.zig");
        _ = @import("driver/sealed_name_rules_test.zig");
        _ = @import("driver/noise_tcp_live_test.zig");
        _ = @import("driver/capability_registry_test.zig");
        _ = @import("driver/actor_reclaim_test.zig");
        _ = @import("driver/durable_publication_test.zig");
        _ = @import("driver/dial_plan_test.zig");
        _ = @import("driver/dial_retry_test.zig");
        _ = @import("driver/host_limits_test.zig");
        _ = @import("driver/served_budget_test.zig");
        _ = @import("driver/core_host_budget_test.zig");
        _ = @import("driver/core_host_adopt_test.zig");
        _ = @import("driver/gc_stateless_test.zig");
        _ = @import("driver/inproc_netlayer_test.zig");
        _ = @import("driver/onion_host_test.zig");
        _ = @import("driver/session_target_test.zig");
        _ = @import("driver/keyed_tcp_restart_test.zig");
    }
    if (wanted(.model)) {
        _ = @import("model/fuzz_test.zig");
        _ = @import("model/model_test.zig");
        _ = @import("model/equality_test.zig");
        _ = @import("model/view_test.zig");
        _ = @import("model/uri_test.zig");
    }
    if (wanted(.net)) {
        _ = @import("net/inproc_completion_test.zig");
        _ = @import("net/completion_poll_test.zig");
        _ = @import("net/hinted_try_io_test.zig");
        _ = @import("net/completion_listeners_test.zig");
        _ = @import("net/tcp_completion_policy_test.zig");
        _ = @import("net/completion_resident_test.zig");
        _ = @import("net/completion_resident_failure_test.zig");
        _ = @import("net/completion_resident_listener_test.zig");
        _ = @import("net/completion_resident_rearm_test.zig");
        _ = @import("net/completion_resident_watch_test.zig");
        _ = @import("net/completion_resident_close_refused_test.zig");
        _ = @import("net/fuzz_test.zig");
        _ = @import("net/connection_test.zig");
        _ = @import("net/completion_contract_test.zig");
        _ = @import("net/frame_stream_test.zig");
        _ = @import("net/clock_test.zig");
        _ = @import("net/netlayer_test.zig");
        _ = @import("net/operation_owner_test.zig");
        _ = @import("net/onion_control_test.zig");
        _ = @import("net/onion_control_session_test.zig");
        _ = @import("net/onion_completion_test.zig");
        _ = @import("net/onion_control_reply_limits_test.zig");
        _ = @import("net/onion_resident_test.zig");
        _ = @import("net/onion_socks5_test.zig");
        _ = @import("net/tcp_parse_test.zig");
        _ = @import("net/tcp_test.zig");
        _ = @import("net/tcp_keepalive_test.zig");
        _ = @import("net/tls_engine_test.zig");
        _ = @import("net/tls_runtime_owner_test.zig");
        _ = @import("net/tls_pollable_stream_test.zig");
        _ = @import("net/tls_transform_test.zig");
        _ = @import("net/keyed_relay_failure_test.zig");
        _ = @import("net/keyed_relay_address_race_test.zig");
        _ = @import("net/keyed_relay_frame_test.zig");
        _ = @import("net/keyed_relay_url_test.zig");
        _ = @import("net/keyed_relay/listener_test.zig");
        _ = @import("net/keyed_relay/rendezvous_test.zig");
        _ = @import("net/keyed_relay/alias_test.zig");
        _ = @import("net/keyed_relay/loop_test.zig");
        _ = @import("net/keyed_relay/carrier_test.zig");
        _ = @import("net/keyed_relay/close_test.zig");
        _ = @import("net/keyed_relay/close_door_test.zig");
        _ = @import("net/keyed_relay/write_test.zig");
        _ = @import("net/keyed_relay/registration_test.zig");
        _ = @import("net/keyed_relay_completion_test.zig");
        _ = @import("net/keyed_relay_completion_dial_test.zig");
        _ = @import("net/keyed_relay_completion_bounds_test.zig");
        _ = @import("net/keyed_relay_bounds_test.zig");
        _ = @import("net/keyed_relay_registration_bounds_test.zig");
        _ = @import("net/keyed_relay_completion_dns_test.zig");
        _ = @import("net/keyed_relay_completion_tls_close_test.zig");
        _ = @import("net/keyed_relay_completion_tls_test.zig");
        _ = @import("net/keyed_relay_completion_wire_test.zig");
        _ = @import("net/keyed_tcp_test.zig");
        _ = @import("net/noise_tcp_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("net/completion_loop_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("net/completion_listener_test.zig");
        _ = @import("net/external_listen_failure_test.zig");
        _ = @import("net/external_close_claim_test.zig");
        _ = @import("net/completion_loop_backpressure_test.zig");
        _ = @import("net/completion_loop_stream_test.zig");
        _ = @import("net/completion_loop_spill_test.zig");
        _ = @import("net/completion_loop_reclaim_test.zig");
        _ = @import("net/completion_loop_reclaim/fan_in_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("net/completion_dialer_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()) {
            _ = @import("net/completion/cross_arm_test.zig");
            _ = @import("net/completion/wake_test.zig");
            _ = @import("net/completion/close_slot_test.zig");
        }
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin()) {
            _ = @import("net/readiness_test.zig");
            _ = @import("net/poll_test.zig");
        }
        if (@import("builtin").target.os.tag == .linux)
            _ = @import("net/uring_test.zig");
        if (@import("builtin").target.os.tag == .linux) {
            _ = @import("net/uring_listener_test.zig");
            _ = @import("net/uring_listener_lifetime_test.zig");
        }
        if (@import("builtin").target.os.tag == .linux)
            _ = @import("net/linux_completion_test.zig");
        if (@import("builtin").target.os.tag.isDarwin())
            _ = @import("net/kqueue_test.zig");
    }
    if (wanted(.session)) {
        _ = @import("session/fuzz_test.zig");
        _ = @import("session/lifecycle_test.zig");
        _ = @import("session/traffic_test.zig");
        _ = @import("session/descriptor_roles_test.zig");
        _ = @import("session/depth_boundary_test.zig");
        _ = @import("session/set_uniqueness_test.zig");
        _ = @import("session/answer_test.zig");
        _ = @import("session/answer_notification_test.zig");
        _ = @import("session/table_authority_test.zig");
        _ = @import("session/gc_test.zig");
        _ = @import("session/gc_prepared_test.zig");
        _ = @import("session/resolver_link_test.zig");
        _ = @import("session/grant_test.zig");
        _ = @import("session/handoff_test.zig");
        _ = @import("session/resolver_test.zig");
        _ = @import("session/listen_record_test.zig");
        _ = @import("session/imported_promise_test.zig");
        _ = @import("session/held_import_test.zig");
        _ = @import("session/slot_test.zig");
        _ = @import("session/answers_slot_test.zig");
        _ = @import("session/position_slab_test.zig");
        _ = @import("session/bootstrap_test.zig");
        _ = @import("session/inspect_test.zig");
        _ = @import("session/inventory_test.zig");
        _ = @import("session/freight_test.zig");
        _ = @import("session/integer_run_test.zig");
        _ = @import("session/freight_scratch_test.zig");
    }
    if (wanted(.actors)) {
        _ = @import("actors/break_cause_test.zig");
        _ = @import("actors/depth_boundary_test.zig");
        _ = @import("actors/fuzz_test.zig");
        _ = @import("actors/vat/turn_test.zig");
        _ = @import("actors/vat/turn_commit_test.zig");
        _ = @import("actors/vat/turn_far_test.zig");
        _ = @import("actors/vat/hosted_test.zig");
        _ = @import("actors/vat/ingress_test.zig");
        _ = @import("actors/vat/opaque_test.zig");
        _ = @import("actors/vat/told_failure_test.zig");
        _ = @import("actors/vat/far_test.zig");
        _ = @import("actors/vat/far_lend_test.zig");
        _ = @import("actors/vat/delivery_enqueue_test.zig");
        _ = @import("actors/vat/snapshot_test.zig");
        _ = @import("actors/vat/move_test.zig");
        _ = @import("actors/vat/become_test.zig");
        _ = @import("actors/vat/borrowed_reply_test.zig");
        _ = @import("actors/actor_roots_test.zig");
        _ = @import("actors/vat_alloc_budget_test.zig");
        _ = @import("actors/freight_send_test.zig");
        _ = @import("actors/invocation_shape_test.zig");
        _ = @import("actors/interface_direct_receiver_test.zig");
        _ = @import("actors/vat_footprint_budget_test.zig");
        _ = @import("actors/ocap_test.zig");
        _ = @import("actors/host_test.zig");
        _ = @import("actors/observer_test.zig");
        _ = @import("actors/resolver_vow_test.zig");
    }
    if (wanted(.c_abi)) {
        _ = @import("c_abi/header_parity_test.zig");
        _ = @import("c_abi/archive_contract_test.zig");
        _ = @import("c_abi/locator_adapter_test.zig");
        _ = @import("c_abi/uri_test.zig");
        _ = @import("c_abi/views_to_c_test.zig");
        _ = @import("c_abi/designator_test.zig");
        _ = @import("c_abi/host/close_test.zig");
        _ = @import("c_abi/host/authority_test.zig");
        _ = @import("c_abi/host/verbs_test.zig");
        _ = @import("c_abi/host/values_test.zig");
        _ = @import("c_abi/host/turn_test.zig");
        _ = @import("c_abi/host/local_delivery_test.zig");
        _ = @import("c_abi/host/ctx_transfer_test.zig");
        _ = @import("c_abi/host/invocation_test.zig");
        _ = @import("c_abi/host/dial_plan_test.zig");
        _ = @import("c_abi/host/pending_dial_test.zig");
        _ = @import("c_abi/host/open_rollback_test.zig");
        _ = @import("c_abi/host/gift_failure_test.zig");
        _ = @import("c_abi/host/told_failure_test.zig");
        _ = @import("c_abi/host/handoff_test.zig");
        _ = @import("c_abi/host/stream_test.zig");
        _ = @import("c_abi/host/frame_admission_test.zig");
        _ = @import("c_abi/host/transport_close_test.zig");
        _ = @import("c_abi/host/transport_outcome_test.zig");
        _ = @import("c_abi/host/feed_state_test.zig");
        _ = @import("c_abi/host/release_retry_test.zig");
        _ = @import("c_abi/host/take_outbound_test.zig");
        _ = @import("c_abi/host/thread_affinity_test.zig");
        _ = @import("c_abi/host/trace_borrow_test.zig");
        _ = @import("c_abi/host/callback_test.zig");
        _ = @import("c_abi/host/last_error_cause_test.zig");
        _ = @import("c_abi/host/capability_free_deliver_test.zig");
        _ = @import("c_abi/host/depth_boundary_test.zig");
        _ = @import("c_abi/host/settled_depth_test.zig");
        _ = @import("c_abi/host/reply_lend_test.zig");
        _ = @import("c_abi/host/near_lift_refusal_test.zig");
        _ = @import("c_abi/last_error_test.zig");
        _ = @import("c_abi/failure_diagnostics_test.zig");
        _ = @import("c_abi/foreign_call_barrier_test.zig");
        _ = @import("c_abi/inproc_loopback_test.zig");
        _ = @import("c_abi/onion_loopback/provider_test.zig");
        _ = @import("c_abi/onion_loopback/conversation_test.zig");
        _ = @import("c_abi/onion_loopback/refusal_test.zig");
        _ = @import("c_abi/onion_loopback/closing_test.zig");
        _ = @import("c_abi/relay_provider_test.zig");
        _ = @import("c_abi/relay_provider/buffered_accept_test.zig");
        _ = @import("c_abi/relay_provider/readiness_test.zig");
        _ = @import("c_abi/relay_provider/reactor_failure_test.zig");
        _ = @import("c_abi/tcp_provider_options_test.zig");
        _ = @import("c_abi/tcp_provider_shutdown_test.zig");
        _ = @import("c_abi/tcp_profiles_test.zig");
        if (@import("builtin").target.os.tag == .linux or @import("builtin").target.os.tag.isDarwin())
            _ = @import("c_abi/driver_loop/close_test.zig");
        _ = @import("c_abi/driver_loop/adopt_test.zig");
        _ = @import("c_abi/driver_loop/dial_rollback_test.zig");
        _ = @import("c_abi/driver_loop/provider_test.zig");
        _ = @import("c_abi/driver_loop/provider_composition_test.zig");
        _ = @import("c_abi/driver_loop/provider_failure_test.zig");
        _ = @import("c_abi/driver_loop/failure_taxonomy_test.zig");
        _ = @import("c_abi/driver_loop/readiness_contract_test.zig");
        _ = @import("c_abi/driver_loop/teardown_contract_test.zig");
        _ = @import("c_abi/driver_loop/listener_test.zig");
        _ = @import("c_abi/driver_loop/accept_pressure_test.zig");
        _ = @import("c_abi/driver_loop/stream_listen_failure_test.zig");
        _ = @import("c_abi/driver_loop/stream_release_failure_test.zig");
        _ = @import("c_abi/driver_loop/live_stream_close_test.zig");
        _ = @import("c_abi/driver_loop/archive_test.zig");
        _ = @import("c_abi/driver_loop/loopback_test.zig");
        _ = @import("c_abi/driver_loop/session_release_test.zig");
        _ = @import("c_abi/context_test.zig");
        _ = @import("c_abi/frame_test.zig");
    }
}
