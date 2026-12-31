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
        "apps/rooms/test/lib/peer/peering_client_test.ts",
        "apps/rooms/test/ui/operations/peering_pane_test.ts",
    },
    // Every pair of share gestures at every call is a batch of its own.
    &.{
        "apps/rooms/test/ui/session/access/shares/share_order_test.ts",
    },
    &.{
        "apps/rooms/test/support/bridge/prefix_test.ts",
        "apps/rooms/test/lib/bridge/form_test.ts",
        "apps/rooms/test/lib/routes_test.ts",
        "apps/rooms/test/lib/peer/ask_ref_test.ts",
        "apps/rooms/test/lib/nick_rule_mirror_test.ts",
    },
    &.{
        "apps/rooms/test/ui/content/text_test.ts",
        "apps/rooms/test/ui/controls/clipboard_test.ts",
        "apps/rooms/test/ui/controls/choices_test.ts",
        "apps/rooms/test/ui/behavior/lazy_test.ts",
        "apps/rooms/test/ui/controls/error_boundary_test.ts",
        "apps/rooms/test/ui/state/action_refusals_test.ts",
        "apps/rooms/test/ui/session/lines/presence_narration_test.ts",
        "apps/rooms/test/ui/state/rooms/member_identity_test.ts",
        "apps/rooms/test/ui/server/dm_transport_test.ts",
        "apps/rooms/test/ui/state/route_address_test.ts",
        "apps/rooms/test/ui/state/join_address_test.ts",
        "apps/rooms/test/ui/state/view/view_preferences_test.ts",
        "apps/rooms/test/ui/app/browser_data_test.ts",
        "apps/rooms/test/ui/server/server_choice_test.ts",
        "apps/rooms/test/ui/server/server_probe_test.ts",
        "apps/rooms/test/lib/access_label_test.ts",
        "apps/rooms/test/ui/server/local_network_test.ts",
        "apps/rooms/test/ui/session/session_offer_test.ts",
        "apps/rooms/test/ui/browser/base_path_test.ts",
        "apps/rooms/test/ui/content/complete_test.ts",
        "apps/rooms/test/ui/state/chat/media_test.ts",
        "apps/rooms/test/ui/chat/composer/attachments_test.ts",
        "apps/rooms/test/ui/chat/link_preview_test.ts",
        "apps/rooms/test/ui/state/rooms/directory_test.ts",
        "apps/rooms/test/ui/state/view/trouble_test.ts",
        "apps/rooms/test/ui/app/ground_link_test.ts",
        "apps/rooms/test/ui/state/rooms/directory_drops_test.ts",
        "apps/rooms/test/ui/state/view/build_reload_test.ts",
        "apps/rooms/test/ui/state/directory_conversation_test.ts",
        "apps/rooms/test/ui/chat/composer/direct_reconnect_test.ts",
        "apps/rooms/test/ui/session/lines/peer_typing_test.ts",
        "apps/rooms/test/ui/chat/writing_test.ts",
        "apps/rooms/test/ui/state/view/layers_test.ts",
        "apps/rooms/test/ui/session/following_test.ts",
        "apps/rooms/test/ui/live/card_shape_test.ts",
        "apps/rooms/test/lib/live/transcript_test.ts",
        "apps/rooms/test/ui/live/live_view_test.ts",
        "apps/rooms/test/ui/live/transcript/step_view_test.ts",
        "apps/rooms/test/ui/live/terminal/terminal_keys_test.ts",
        "apps/rooms/test/ui/live/terminal/terminal_view_test.ts",
        "apps/rooms/test/ui/live/transcript/beneath_view_test.ts",
        "apps/rooms/test/ui/live/thread/thread_view_test.ts",
        "apps/rooms/test/ui/live/thread/thread_settings_test.ts",
        "apps/rooms/test/ui/live/thread/thread_lines_test.ts",
        "apps/rooms/test/ui/live/thread/thread_acts_test.ts",
        "apps/rooms/test/ui/live/transcript/waiting_test.ts",
        "apps/rooms/test/ui/live/direct_poll_test.ts",
        "apps/rooms/test/ui/live/thread/thread_anatomy_test.ts",
        "apps/rooms/test/ui/live/session_chip_test.ts",
        "apps/rooms/test/ui/live/bot/bot_view_test.ts",
        "apps/rooms/test/ui/session/rooms/roster_test.ts",
        "apps/rooms/test/ui/chat/roster_order_test.ts",
        "apps/rooms/test/ui/chat/roster_kind_test.ts",
        "apps/rooms/test/ui/sidebar/app_shell_test.ts",
        "apps/rooms/test/ui/session/page_projection_test.ts",
        "apps/rooms/test/bot/pi_rooms_extension_test.ts",
    },
    &.{
        "apps/rooms/test/ui/setup/setup_projection_test.ts",
        "apps/rooms/test/ui/session/viewer_test.ts",
        "apps/rooms/test/ui/session/link/link_state_test.ts",
        "apps/rooms/test/ui/session/link/link_test.ts",
        "apps/rooms/test/ui/session/link/link_open_test.ts",
        "apps/rooms/test/ui/session/open_page_test.ts",
        "apps/rooms/test/ui/session/link/link_door_test.ts",
        "apps/rooms/test/ui/session/link/link_install_test.ts",
        "apps/rooms/test/ui/session/link/link_binding_test.ts",
        "apps/rooms/test/ui/session/link/relink_test.ts",
        "apps/rooms/test/ui/session/changes/relink_held_test.ts",
        "apps/rooms/test/ui/session/changes/after_commit_test.ts",
        "apps/rooms/test/ui/session/operations/operator_test.ts",
        "apps/rooms/test/ui/session/operations/operator_reread_test.ts",
        "apps/rooms/test/ui/session/operations/operator_live_test.ts",
        "apps/rooms/test/ui/session/link/reads_test.ts",
        "apps/rooms/test/ui/session/rooms/opening_relink_test.ts",
        "apps/rooms/test/ui/session/changes/committed_test.ts",
        "apps/rooms/test/ui/session/link/unread_test.ts",
        "apps/rooms/test/ui/session/access/edit_relink_test.ts",
        "apps/rooms/test/ui/session/access/access_lost_test.ts",
        "apps/rooms/test/ui/session/access/shares/share_relink_test.ts",
        "apps/rooms/test/ui/session/link/read_relink_test.ts",
        "apps/rooms/test/ui/session/access/shares/share_table_test.ts",
        "apps/rooms/test/ui/session/changes/at_most_once_test.ts",
        "apps/rooms/test/ui/session/lines/upload_relink_test.ts",
        "apps/rooms/test/ui/session/catch_up_test.ts",
        "apps/rooms/test/ui/state/rooms/directory_address_test.ts",
        "apps/rooms/test/ui/session/lines/typing_test.ts",
    },
    &.{
        "apps/rooms/test/ui/session/access/access_test.ts",
        "apps/rooms/test/ui/session/access/access_turn_test.ts",
        "apps/rooms/test/ui/session/access/access_row_table_test.ts",
        "apps/rooms/test/ui/session/access/access_restore_test.ts",
        "apps/rooms/test/ui/session/access/access_failures_test.ts",
        "apps/rooms/test/ui/session/access/access_hold_test.ts",
        "apps/rooms/test/ui/settings/access_card_test.ts",
        "apps/rooms/test/ui/session/workspace/press_follow_up_test.ts",
        "apps/rooms/test/ui/session/access/press_answer_test.ts",
        "apps/rooms/test/ui/session/access/press_cards_test.ts",
        "apps/rooms/test/ui/session/access/edit_table_test.ts",
        "apps/rooms/test/ui/session/lines/drafts_test.ts",
        "apps/rooms/test/ui/session/changes/reload_loss_test.ts",
        "apps/rooms/test/ui/session/changes/recovery_test.ts",
        "apps/rooms/test/ui/session/changes/command_admission_test.ts",
        "apps/rooms/test/ui/session/access/selection_test.ts",
        "apps/rooms/test/ui/session/changes/local_command_test.ts",
    },
    &.{
        "apps/rooms/test/ui/session/changes/acquisition_test.ts",
        "apps/rooms/test/ui/session/rooms/named_room_test.ts",
        "apps/rooms/test/ui/session/rooms/going_in_test.ts",
        "apps/rooms/test/ui/session/changes/conflict_exhaustion_test.ts",
        "apps/rooms/test/ui/session/changes/acquisition_outcome_test.ts",
        "apps/rooms/test/ui/session/changes/cancellation_test.ts",
        "apps/rooms/test/ui/session/rooms/cancellation_state_test.ts",
        "apps/rooms/test/ui/session/changes/completion_test.ts",
        "apps/rooms/test/ui/session/changes/completion_stage_test.ts",
        "apps/rooms/test/ui/session/lines/line_completion_test.ts",
        "apps/rooms/test/ui/session/rooms/direct_recovery_test.ts",
        "apps/rooms/test/ui/session/rooms/direct_opening_retry_test.ts",
        "apps/rooms/test/ui/session/changes/release_test.ts",
    },
    &.{
        "apps/rooms/test/ui/session/state_writer_test.ts",
        "apps/rooms/test/ui/session/state_writer_cost_test.ts",
        "apps/rooms/test/ui/session/conversation_lookup_test.ts",
        "apps/rooms/test/ui/session/operations/operations_test.ts",
        "apps/rooms/test/ui/session/lines/composer_test.ts",
        "apps/rooms/test/ui/session/lines/send_receipt_projection_test.ts",
        "apps/rooms/test/ui/session/changes/recovery_words_test.ts",
        "apps/rooms/test/ui/session/rooms/session_acts_test.ts",
        "apps/rooms/test/ui/session/rooms/moderator_test.ts",
        "apps/rooms/test/ui/session/rooms/refused_joins_test.ts",
        "apps/rooms/test/ui/session/rooms/made_rooms_test.ts",
        "apps/rooms/test/ui/session/rooms/directory_test.ts",
        "apps/rooms/test/ui/session/rooms/name_ask_test.ts",
        "apps/rooms/test/ui/session/workspace/session_moves_test.ts",
        "apps/rooms/test/ui/session/workspace/workspace_deletion_test.ts",
        "apps/rooms/test/ui/session/workspace/navigation_test.ts",
        "apps/rooms/test/ui/session/rooms/join_test.ts",
        "apps/rooms/test/ui/session/rooms/room_join_retry_test.ts",
        "apps/rooms/test/ui/session/lines/history_test.ts",
        "apps/rooms/test/ui/settings/history_settings_test.ts",
        "apps/rooms/test/ui/session/refusal_sites_test.ts",
        "apps/rooms/test/ui/session/rooms/manager_recovery_test.ts",
        "apps/rooms/test/ui/session/rooms/manager_recovery_request_test.ts",
        "apps/rooms/test/ui/cards/moderator_claim_render_test.ts",
        "apps/rooms/test/ui/session/lines/archive_shares_test.ts",
        "apps/rooms/test/ui/session/bots_test.ts",
        "apps/rooms/test/ui/session/lines/archive_reconciliation_test.ts",
        "apps/rooms/test/ui/session/lines/archive_thread_replay_test.ts",
    },
    &.{
        "apps/rooms/test/ui/session/rooms/irc_test.ts",
        "apps/rooms/test/ui/state/line_identity_test.ts",
        "apps/rooms/test/ui/state/unread_identity_test.ts",
        "apps/rooms/test/ui/session/lines/archive_sections_test.ts",
        "apps/rooms/test/ui/state/rooms/listed_rooms_test.ts",
        "apps/rooms/test/ui/state/rooms/room_policy_pending_test.ts",
        "apps/rooms/test/ui/state/operations/ops_bundle_test.ts",
        "apps/rooms/test/ui/operations/deployment/deployment_test.ts",
        "apps/rooms/test/ui/operations/choice_test.ts",
        "apps/rooms/test/ui/session/operations/paging_test.ts",
        "apps/rooms/test/lib/operator/parser_test.ts",
        "apps/rooms/test/lib/peer/directory_registration_test.ts",
        "apps/rooms/test/ui/session/lines/line_custody_test.ts",
        "apps/rooms/test/ui/session/lines/line_first_words_test.ts",
        "apps/rooms/test/ui/session/lines/line_projection_custody_test.ts",
        "apps/rooms/test/ui/session/lines/projection_media_test.ts",
        "apps/rooms/test/ui/session/lines/thread_line_test.ts",
    },
    &.{
        "apps/rooms/test/ui/state/view/toast_test.ts",
        "apps/rooms/test/ui/browser/browser_storage_test.ts",
        "apps/rooms/test/ui/message/richtext_test.ts",
        "apps/rooms/test/ui/message/writing_test.ts",
        "apps/rooms/test/lib/facts_test.ts",
        "apps/rooms/test/lib/room/presence_test.ts",
        "apps/rooms/test/lib/peer/client_custody_test.ts",
        "apps/rooms/test/lib/peer/room/message_stream_test.ts",
        "apps/rooms/test/lib/session_content_test.ts",
        "apps/rooms/test/ui/state/commands/commands_test.ts",
        "apps/rooms/test/ui/state/commands/mentions_command_test.ts",
        "apps/rooms/test/ui/browser/opening_handoff_test.ts",
        "apps/rooms/test/ui/state/commands/page_moving_command_test.ts",
        "apps/rooms/test/ui/state/error_detail_test.ts",
        "apps/rooms/test/ui/content/log_test.ts",
        "apps/rooms/test/support/bounded_waits_test.ts",
        "apps/rooms/test/lib/peer/locator_dial_test.ts",
        "apps/rooms/test/support/proof_child_environment_test.ts",
        "apps/rooms/test/ui/state/joining/intent_test.ts",
        "apps/rooms/test/ui/sidebar/rail_filter_test.ts",
        "apps/rooms/test/ui/behavior/scroll_memory_test.ts",
        "apps/rooms/test/ui/behavior/page_motion_test.ts",
        "apps/rooms/test/bundle/page_tokens_test.ts",
    },
    &.{
        "apps/rooms/test/lib/peer/deadline_test.ts",
        "apps/rooms/test/support/scenario_deadline_test.ts",
        "apps/rooms/test/support/reopen_capture_test.ts",
        "apps/rooms/test/support/reopen_journal_test.ts",
        "apps/rooms/test/lib/protocol_gen_test.ts",
        "apps/rooms/test/lib/peer/dm_inbox_test.ts",
        "apps/rooms/test/ui/behavior/async_action_test.ts",
        "apps/rooms/test/ui/behavior/commitment_test.ts",
        "apps/rooms/test/ui/app/history_hold_test.ts",
        "apps/rooms/test/ui/settings/capability_set_test.ts",
        "apps/rooms/test/support/markup_test.ts",
        "apps/rooms/test/lib/peer/introduction_test.ts",
    },
    &.{
        "apps/rooms/test/web_server/serve_test.ts",
    },
    &.{
        "apps/rooms/test/web_server/serve_supervision_test.ts",
    },
    &.{
        "apps/rooms/test/web_server/trace_proxy_test.ts",
    },
    &.{
        "apps/rooms/test/bundle/browser_bundle_test.ts",
    },
    &.{
        "apps/rooms/test/irc/protocol_test.ts",
        "apps/rooms/test/irc/bridge_process_test.ts",
        "apps/rooms/test/irc/server_test.ts",
    },
};

const archive_files: []const []const u8 = &.{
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
            if (std.mem.eql(u8, file, "apps/rooms/test/bundle/browser_bundle_test.ts")) batch.step.dependOn(ctx.wasm_install);
            if (std.mem.eql(u8, file, "apps/rooms/test/web_server/serve_test.ts")) batch.step.dependOn(ctx.browser_assets);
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
