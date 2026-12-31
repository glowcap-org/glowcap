//! One transition for both the exhaustive walk and longer fuzz histories.
const std = @import("std");
const Schedule = @import("fixture.zig").core.Schedule;

pub const Event = enum { commit_more, commit_less, refused_write, step_continues, step_finishes, step_refused, step_fails, prepare_fails };

pub const Model = struct {
    now: Schedule.Facts = .{ .revision = 1, .record_bytes = 8, .refused_for_room = 0, .could_orphan = 0, .running = false, .traces = true },
    plan: Schedule,
    /// The cycle under way has had a step commit since it last started over.
    advancing: bool = false,

    pub fn apply(self: *Model, event: Event) !bool {
        const before = self.*;
        switch (event) {
            .commit_more, .commit_less => {
                if (event == .commit_less and self.now.record_bytes == 0) return false;
                self.now.revision += 1;
                self.now.could_orphan += 1;
                if (event == .commit_more) self.now.record_bytes += 1 else self.now.record_bytes -= 1;
                // A commit ends every wait.
                try std.testing.expectEqual(dueWithoutWaits(self.plan, self.now), self.plan.due(self.now));
            },
            .refused_write => {
                self.now.refused_for_room += 1;
                // A refused write gave a refused smallest step no room.
                if (self.plan.waits == .room and self.plan.failed.revision == self.now.revision) try std.testing.expect(!self.plan.due(self.now));
                // It ends the wait of a step that failed for another cause.
                if (self.plan.waits == .write) try std.testing.expectEqual(dueWithoutWaits(self.plan, self.now), self.plan.due(self.now));
            },
            .prepare_fails => {
                if (!self.plan.due(self.now)) return false;
                const step = self.plan.nextStep(self.now);
                self.plan.failedPrepare(self.now);
                try std.testing.expect(!self.plan.due(self.now));
                // The step that could not be prepared is the one tried next.
                try std.testing.expectEqual(step, self.plan.nextStep(self.now));
            },
            .step_continues, .step_finishes, .step_refused, .step_fails => {
                if (!self.plan.due(self.now)) return false;
                if (event == .step_finishes and !self.now.running) return false;
                const step = self.plan.nextStep(self.now);
                try std.testing.expect(step >= 1 and step <= self.plan.work);
                // A cycle that is advancing keeps its step, whatever was
                // written beside it, so no outside write costs it its trace.
                if (before.advancing) try std.testing.expectEqual(before.plan.step, step);
                self.plan.began(self.now, step);
                switch (event) {
                    .step_continues, .step_finishes => {
                        self.now.revision += 1;
                        self.now.running = event == .step_continues;
                        self.now.traces = !self.now.running;
                        self.advancing = self.now.running;
                        self.plan.finishedStep(self.now);
                        if (!self.now.running) try std.testing.expectEqual(self.plan.work, self.plan.step);
                    },
                    .step_refused, .step_fails => {
                        // A cycle that was tracing starts over.
                        self.now.traces = true;
                        self.advancing = false;
                        self.plan.failedStep(self.now, if (event == .step_refused) .{ .room = step } else .other);
                        const retried = event == .step_refused and step > 1;
                        // Only a step that can be made smaller is tried
                        // again with nothing moved.
                        if (!retried) {
                            try std.testing.expect(!self.plan.due(self.now));
                            // Across every blocked history, more room
                            // can only lift a wait caused by capacity.
                            var resized = self.now;
                            resized.capacity_changed = true;
                            try std.testing.expectEqual(event == .step_refused, self.plan.due(resized));
                        }
                        if (retried) try std.testing.expectEqual(step / 2, self.plan.nextStep(self.now));
                    },
                    else => unreachable,
                }
            },
        }
        try std.testing.expect(self.plan.step >= 1 and self.plan.step <= self.plan.work);
        return true;
    }
};

fn dueWithoutWaits(plan: Schedule, now: Schedule.Facts) bool {
    var free = plan;
    free.waits = .nothing;
    return free.due(now);
}
