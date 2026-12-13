//! Compare Zig operations against tables evaluated from proven models.
//! Bend runs only in these opt-in proof steps.
const std = @import("std");
const execution = @import("execution.zig");

pub fn register(b: *std.Build, model: *std.Build.Module, session: *std.Build.Module) void {
    const policy = comparison(b, "loam-policy-proof", "Prove Loam policy intersection and attenuation", "test/loam/access/policy_laws", "bounds/table");
    policy.addAnonymousImport("policy", .{ .root_source_file = b.path("src/loam/access/core/policy.zig") });

    const listen = comparison(b, "ocapn-listen-proof", "Compare next listen claims and rollback with Bend", "test/engine/listen_laws", "table");
    listen.addImport("model", model);
    listen.addImport("session", session);
}

fn comparison(b: *std.Build, name: []const u8, comptime description: []const u8, comptime book: []const u8, comptime source: []const u8) *std.Build.Module {
    const step = b.step(name, description ++ " (run through .devcontainer/bin/tools.sh exec bend --)");
    const laws = execution.addSystemCommand(b, .{ .deterministic = 30 }, &.{"bend"});
    laws.addFileArg(b.path(book ++ "/PROOF.bend"));
    laws.addArg("--verdict");
    execution.showOutput(laws);
    step.dependOn(&laws.step);

    const table = execution.addSystemCommand(b, .{ .deterministic = 30 }, &.{"bend"});
    table.addFileArg(b.path(book ++ "/" ++ source ++ ".bend"));
    execution.showOutput(table);
    const native = b.createModule(.{
        .root_source_file = b.path(book ++ "/" ++ source ++ "_test.zig"),
        .target = b.graph.host,
    });
    native.addAnonymousImport("bend_table", .{ .root_source_file = table.captureStdOut(.{ .basename = name }) });
    step.dependOn(&execution.addZigTest(b, b.addTest(.{ .root_module = native }), .unit_test).step);
    return native;
}
