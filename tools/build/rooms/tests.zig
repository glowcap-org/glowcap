//! Rooms' self-contained Deno test inventory and build steps. The application
//! build composes this subject. It owns how the suite is cached, divided into
//! bounded processes, and attached to `runtime-check`.

const std = @import("std");
const commands = @import("../commands.zig");
const execution = @import("../execution.zig");
const Binary = @import("peers.zig").Binary;

pub const Context = struct {
    b: *std.Build,
    runtime_gate: *execution.RuntimeGate,
    ocapn_install: *std.Build.Step,
    host_install: *std.Build.Step,
    driver_install: *std.Build.Step,
    tcp_install: *std.Build.Step,
    relay_install: *std.Build.Step,
    archive_install: *std.Build.Step,
    wasm_install: *std.Build.Step,
    browser_assets: *std.Build.Step,
};

const command: []const []const u8 = &.{
    "deno",
    "test",
    "--config=apps/rooms/deno.json",
    "--preload=apps/rooms/test/support/browser_application.ts",
    "--cert=test/net/fixtures/tls_root.pem",
    "--allow-ffi",
    "--unstable-ffi",
    "--allow-read",
    "--allow-net",
    "--allow-run",
    "--allow-env",
    "--allow-write",
};

const batches: []const []const []const u8 = &.{
    &.{
        "apps/rooms/test/peering_client_test.ts",
    },
    // Every pair of share gestures at every call is a batch of its own.
    &.{
        "apps/rooms/test/session/managed_share_order_test.ts",
    },
    &.{
        "apps/rooms/test/bridge/prefix_test.ts",
        "apps/rooms/test/bridge/form_test.ts",
        "apps/rooms/test/routes_test.ts",
        "apps/rooms/test/ask_ref_test.ts",
        "apps/rooms/test/nick_rule_mirror_test.ts",
    },
    &.{
        "apps/rooms/test/text_test.ts",
        "apps/rooms/test/clipboard_test.ts",
        "apps/rooms/test/choices_test.ts",
        "apps/rooms/test/chunks_test.ts",
        "apps/rooms/test/error_boundary_test.ts",
        "apps/rooms/test/admission_feedback_test.ts",
        "apps/rooms/test/room/presence_narration_test.ts",
        "apps/rooms/test/member_identity_test.ts",
        "apps/rooms/test/dm_transport_test.ts",
        "apps/rooms/test/route_address_test.ts",
        "apps/rooms/test/join_address_test.ts",
        "apps/rooms/test/view_preferences_test.ts",
        "apps/rooms/test/browser_data_test.ts",
        "apps/rooms/test/server_choice_test.ts",
        "apps/rooms/test/server_probe_test.ts",
        "apps/rooms/test/access_label_test.ts",
        "apps/rooms/test/local_network_test.ts",
        "apps/rooms/test/session_offer_test.ts",
        "apps/rooms/test/page_base_test.ts",
        "apps/rooms/test/complete_test.ts",
        "apps/rooms/test/media_test.ts",
        "apps/rooms/test/store/attachments_test.ts",
        "apps/rooms/test/store/link_preview_test.ts",
        "apps/rooms/test/store/directory_test.ts",
        "apps/rooms/test/store/trouble_test.ts",
        "apps/rooms/test/ground_link_test.ts",
        "apps/rooms/test/build_reload_test.ts",
        "apps/rooms/test/directory_conversation_test.ts",
        "apps/rooms/test/direct_reconnect_test.ts",
        "apps/rooms/test/store/typing_test.ts",
        "apps/rooms/test/store/following_test.ts",
        "apps/rooms/test/live/card_shape_test.ts",
        "apps/rooms/test/live/transcript_test.ts",
        "apps/rooms/test/live/live_view_test.ts",
        "apps/rooms/test/live/step_view_test.ts",
        "apps/rooms/test/live/terminal_keys_test.ts",
        "apps/rooms/test/live/terminal_view_test.ts",
        "apps/rooms/test/live/beneath_view_test.ts",
        "apps/rooms/test/live/thread_view_test.ts",
        "apps/rooms/test/live/thread_settings_test.ts",
        "apps/rooms/test/live/thread_lines_test.ts",
        "apps/rooms/test/live/thread_acts_test.ts",
        "apps/rooms/test/live/waiting_test.ts",
        "apps/rooms/test/live/direct_poll_test.ts",
        "apps/rooms/test/live/thread_anatomy_test.ts",
        "apps/rooms/test/live/session_chip_test.ts",
        "apps/rooms/test/live/bot_view_test.ts",
        "apps/rooms/test/store/roster_test.ts",
        "apps/rooms/test/store/roster_order_test.ts",
        "apps/rooms/test/store/roster_kind_test.ts",
        "apps/rooms/test/store/app_shell_test.ts",
        "apps/rooms/test/page_projection_test.ts",
        "apps/rooms/test/bot/pi_rooms_extension_test.ts",
    },
    &.{
        "apps/rooms/test/session/setup_projection_test.ts",
        "apps/rooms/test/session/managed_viewer_test.ts",
        "apps/rooms/test/session/managed_link_state_test.ts",
        "apps/rooms/test/session/managed_link_test.ts",
        "apps/rooms/test/session/managed_link_open_test.ts",
        "apps/rooms/test/session/managed_open_page_test.ts",
        "apps/rooms/test/session/managed_link_door_test.ts",
        "apps/rooms/test/session/managed_link_install_test.ts",
        "apps/rooms/test/session/managed_link_binding_test.ts",
        "apps/rooms/test/session/managed_relink_test.ts",
        "apps/rooms/test/session/managed_relink_held_test.ts",
        "apps/rooms/test/session/managed_after_commit_test.ts",
        "apps/rooms/test/session/managed_operator_test.ts",
        "apps/rooms/test/session/operator_reread_test.ts",
        "apps/rooms/test/session/operator_live_test.ts",
        "apps/rooms/test/session/managed_reads_test.ts",
        "apps/rooms/test/session/managed_opening_relink_test.ts",
        "apps/rooms/test/session/managed_committed_test.ts",
        "apps/rooms/test/session/managed_unread_test.ts",
        "apps/rooms/test/session/managed_edit_relink_test.ts",
        "apps/rooms/test/session/managed_access_lost_test.ts",
        "apps/rooms/test/session/managed_share_relink_test.ts",
        "apps/rooms/test/session/managed_read_relink_test.ts",
        "apps/rooms/test/session/managed_share_table_test.ts",
        "apps/rooms/test/session/managed_at_most_once_test.ts",
        "apps/rooms/test/session/managed_upload_relink_test.ts",
        "apps/rooms/test/session/managed_catch_up_test.ts",
        "apps/rooms/test/session/managed_directory_address_test.ts",
        "apps/rooms/test/session/managed_typing_test.ts",
    },
    &.{
        "apps/rooms/test/session/managed_access_test.ts",
        "apps/rooms/test/session/managed_access_turn_test.ts",
        "apps/rooms/test/session/managed_access_row_table_test.ts",
        "apps/rooms/test/session/managed_access_restore_test.ts",
        "apps/rooms/test/session/managed_access_failures_test.ts",
        "apps/rooms/test/session/managed_access_hold_test.ts",
        "apps/rooms/test/session/managed_access_card_test.ts",
        "apps/rooms/test/session/managed_press_follow_up_test.ts",
        "apps/rooms/test/session/managed_press_answer_test.ts",
        "apps/rooms/test/session/managed_press_cards_test.ts",
        "apps/rooms/test/session/managed_edit_table_test.ts",
        "apps/rooms/test/session/managed_drafts_test.ts",
        "apps/rooms/test/session/managed_reload_loss_test.ts",
        "apps/rooms/test/session/managed_recovery_test.ts",
        "apps/rooms/test/session/managed_admission_test.ts",
        "apps/rooms/test/session/managed_selection_test.ts",
        "apps/rooms/test/session/managed_local_command_test.ts",
    },
    &.{
        "apps/rooms/test/session/managed_acquisition_test.ts",
        "apps/rooms/test/session/managed_conflict_exhaustion_test.ts",
        "apps/rooms/test/session/managed_acquisition_outcome_test.ts",
        "apps/rooms/test/session/managed_cancellation_test.ts",
        "apps/rooms/test/session/managed_cancellation_projection_test.ts",
        "apps/rooms/test/session/managed_completion_test.ts",
        "apps/rooms/test/session/managed_completion_stage_test.ts",
        "apps/rooms/test/session/managed_line_completion_test.ts",
        "apps/rooms/test/session/managed_direct_recovery_test.ts",
        "apps/rooms/test/session/direct_opening_retry_test.ts",
        "apps/rooms/test/session/managed_release_test.ts",
    },
    &.{
        "apps/rooms/test/session/managed_projection_test.ts",
        "apps/rooms/test/session/managed_projection_cost_test.ts",
        "apps/rooms/test/session/conversation_lookup_test.ts",
        "apps/rooms/test/session/managed_operations_test.ts",
        "apps/rooms/test/session/managed_composer_test.ts",
        "apps/rooms/test/session/send_receipt_projection_test.ts",
        "apps/rooms/test/session/recovery_words_test.ts",
        "apps/rooms/test/session/managed_controller_test.ts",
        "apps/rooms/test/session/managed_moderator_test.ts",
        "apps/rooms/test/session/managed_refused_joins_test.ts",
        "apps/rooms/test/session/managed_made_rooms_test.ts",
        "apps/rooms/test/session/managed_directory_test.ts",
        "apps/rooms/test/session/managed_session_moves_test.ts",
        "apps/rooms/test/session/workspace_deletion_test.ts",
        "apps/rooms/test/session/managed_navigation_test.ts",
        "apps/rooms/test/session/managed_join_test.ts",
        "apps/rooms/test/session/room_join_retry_test.ts",
        "apps/rooms/test/session/managed_history_test.ts",
        "apps/rooms/test/session/managed_history_settings_test.ts",
        "apps/rooms/test/session/managed_refusal_sites_test.ts",
        "apps/rooms/test/session/managed_manager_recovery_test.ts",
        "apps/rooms/test/session/managed_manager_recovery_request_test.ts",
        "apps/rooms/test/session/moderator_claim_render_test.ts",
        "apps/rooms/test/session/managed_archive_shares_test.ts",
        "apps/rooms/test/session/managed_bots_test.ts",
        "apps/rooms/test/session/archive_reconciliation_test.ts",
        "apps/rooms/test/session/archive_thread_replay_test.ts",
    },
    &.{
        "apps/rooms/test/store/room_access_test.ts",
        "apps/rooms/test/store/irc_test.ts",
        "apps/rooms/test/store/line_identity_test.ts",
        "apps/rooms/test/store/unread_identity_test.ts",
        "apps/rooms/test/store/line_change_recording_test.ts",
        "apps/rooms/test/store/archive_sections_test.ts",
        "apps/rooms/test/store/room_identity_test.ts",
        "apps/rooms/test/store/room_policy_pending_test.ts",
        "apps/rooms/test/ops_bundle_test.ts",
        "apps/rooms/test/operator/deployment_test.ts",
        "apps/rooms/test/operator/choice_test.ts",
        "apps/rooms/test/operator/paging_test.ts",
        "apps/rooms/test/operator/parser_test.ts",
        "apps/rooms/test/directory_signal_test.ts",
        "apps/rooms/test/directory_registration_test.ts",
        "apps/rooms/test/standalone_peer_test.ts",
        "apps/rooms/test/attached/line_custody_test.ts",
        "apps/rooms/test/attached/line_first_words_test.ts",
        "apps/rooms/test/attached/line_projection_custody_test.ts",
        "apps/rooms/test/attached/projection_media_test.ts",
        "apps/rooms/test/attached/thread_line_test.ts",
    },
    &.{
        "apps/rooms/test/toast_test.ts",
        "apps/rooms/test/page_storage_test.ts",
        "apps/rooms/test/richtext_test.ts",
        "apps/rooms/test/writing_test.ts",
        "apps/rooms/test/room/facts_test.ts",
        "apps/rooms/test/room/presence_test.ts",
        "apps/rooms/test/room/client_custody_test.ts",
        "apps/rooms/test/room/message_stream_test.ts",
        "apps/rooms/test/commands_test.ts",
        "apps/rooms/test/mentions_command_test.ts",
        "apps/rooms/test/opening_handoff_test.ts",
        "apps/rooms/test/page_moving_command_test.ts",
        "apps/rooms/test/error_detail_test.ts",
        "apps/rooms/test/log_test.ts",
        "apps/rooms/test/bounded_waits_test.ts",
        "apps/rooms/test/locator_dial_test.ts",
        "apps/rooms/test/bind_host_test.ts",
        "apps/rooms/test/proof_child_environment_test.ts",
        "apps/rooms/test/intent_test.ts",
        "apps/rooms/test/rail_filter_test.ts",
        "apps/rooms/test/scroll_memory_test.ts",
        "apps/rooms/test/page_motion_test.ts",
        "apps/rooms/test/page_tokens_test.ts",
    },
    &.{
        "apps/rooms/test/deadline_test.ts",
        "apps/rooms/test/scenario_deadline_test.ts",
        "apps/rooms/test/reopen_capture_test.ts",
        "apps/rooms/test/reopen_journal_test.ts",
        "apps/rooms/test/protocol_gen_test.ts",
        "apps/rooms/test/dm_inbox_test.ts",
        "apps/rooms/test/upload_stop_test.ts",
        "apps/rooms/test/async_action_test.ts",
        "apps/rooms/test/commitment_test.ts",
        "apps/rooms/test/history_hold_test.ts",
        "apps/rooms/test/capability_set_test.ts",
        "apps/rooms/test/conv_body_load_test.ts",
        "apps/rooms/test/markup_test.ts",
        "apps/rooms/test/ice_test.ts",
        "apps/rooms/test/listener_wire_test.ts",
        "apps/rooms/test/redeem_routes_test.ts",
    },
    &.{
        "apps/rooms/test/web/serve_test.ts",
    },
    &.{
        "apps/rooms/test/web/serve_supervision_test.ts",
    },
    &.{
        "apps/rooms/test/web/trace_proxy_test.ts",
    },
    &.{
        "apps/rooms/test/browser_bundle_test.ts",
    },
    &.{
        "apps/rooms/test/irc/protocol_test.ts",
        "apps/rooms/test/irc/bridge_process_test.ts",
        "apps/rooms/test/irc/server_test.ts",
    },
};

const archive_files: []const []const u8 = &.{
    "apps/rooms/test/archive/merge_test.ts",
    "apps/rooms/test/archive/protocol_test.ts",
    "apps/rooms/test/archive/record_document_test.ts",
    "apps/rooms/test/archive/record_filing_test.ts",
    "apps/rooms/test/archive/wire_test.ts",
    "apps/rooms/test/archive/peer_test.ts",
};

fn dependOnRuntimeArchives(step: *std.Build.Step, ctx: Context, relay: bool) void {
    step.dependOn(ctx.ocapn_install);
    step.dependOn(ctx.host_install);
    step.dependOn(ctx.driver_install);
    step.dependOn(ctx.tcp_install);
    if (relay) step.dependOn(ctx.relay_install);
}

pub fn register(ctx: Context) *std.Build.Step {
    const b = ctx.b;
    // Check the complete inventory here. Timed batches use --no-check so
    // their smaller module graphs never type-check again inside the deadline.
    const cache = commands.addRootedSystemCommand(ctx.b, .build_tool, &.{ "deno", "test", "--no-run" });
    cache.addArgs(command[2..]);
    for (batches) |files| cache.addArgs(files);
    cache.addArgs(archive_files);
    // UI imports include the generated production Rust application surface.
    cache.step.dependOn(ctx.wasm_install);

    const server_step = b.step("rooms-server-test", "Run the in-tree Rooms server and UI contract tests (needs cargo + deno)");
    // Formatting, lint, and type checks are compile work, so they run as a
    // build tool and only the tests run under the deadline.
    const web_static = commands.addRootedSystemCommand(ctx.b, .build_tool, &.{
        "deno", "task", "--config", "apps/rooms/deno.json", "static",
    });
    web_static.step.dependOn(ctx.wasm_install);
    const web_tooling = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{
        "deno", "task", "--config", "apps/rooms/deno.json", "test",
    });
    web_tooling.step.dependOn(&web_static.step);
    web_tooling.has_side_effects = true;
    server_step.dependOn(&web_tooling.step);
    const archive = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{"env"});
    Binary.archive.addEnv(archive);
    archive.addArgs(command);
    archive.addArg("--no-check");
    archive.step.dependOn(ctx.archive_install);
    commands.setLibDir(archive, .host);
    archive.addArgs(archive_files);
    archive.step.dependOn(&cache.step);
    dependOnRuntimeArchives(&archive.step, ctx, false);
    archive.has_side_effects = true;
    const archive_step = ctx.b.step("rooms-archive-test", "Prove the member-owned archive contract, durable store, wire floor, and peer restart (needs cargo + deno)");
    archive_step.dependOn(&archive.step);
    server_step.dependOn(archive_step);

    var previous: ?*std.Build.Step = &web_tooling.step;
    for (batches) |files| {
        const batch = commands.addRootedSystemCommand(ctx.b, .{ .deterministic = 30 }, &.{"env"});
        Binary.server.addEnv(batch);
        Binary.irc_bridge.addEnv(batch);
        Binary.irc_server.addEnv(batch);
        batch.step.dependOn(ctx.archive_install);
        Binary.web.addEnv(batch);
        for (files) |file| {
            if (std.mem.eql(u8, file, "apps/rooms/test/browser_bundle_test.ts")) batch.step.dependOn(ctx.wasm_install);
            if (std.mem.eql(u8, file, "apps/rooms/test/web/serve_test.ts")) batch.step.dependOn(ctx.browser_assets);
        }
        batch.addArgs(command);
        batch.addArg("--no-check");
        commands.setLibDir(batch, .host);
        batch.addArgs(files);
        batch.step.dependOn(&cache.step);
        if (previous) |prior| batch.step.dependOn(prior);
        previous = &batch.step;
        batch.has_side_effects = true;
        // Depend on exactly the archives this suite opens. The global install
        // is not needed by the TypeScript-only batches.
        dependOnRuntimeArchives(&batch.step, ctx, true);
        server_step.dependOn(&batch.step);
    }

    // Each deterministic Deno process owns a bounded subject rather than the
    // whole application suite. The runtime gate gives side-effecting commands
    // exclusive execution without making focused checks depend on one another.
    ctx.runtime_gate.add(server_step);
    return server_step;
}
