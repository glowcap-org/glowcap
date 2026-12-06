//! Phase marks for the `profile-*` steps. A bench brackets each measured
//! phase, so callgrind collects inside phases only and writes one part per
//! phase, named by the phase. A build without valgrind client requests
//! compiles each mark to nothing, so the ordinary bench build pays no cost.
const std = @import("std");
const callgrind = std.valgrind.callgrind;

/// Whether this run is a profile: the build carries client requests and the
/// process runs under valgrind.
pub fn active() bool {
    return std.valgrind.runningOnValgrind() != 0;
}

/// Start collecting. Instrumentation stays off between phases, so setup and
/// teardown run at the uninstrumented speed.
pub fn begin() void {
    callgrind.startInstrumentation();
    callgrind.toggleCollect();
}

/// Turn collection on or off for the calling thread alone. Callgrind keeps
/// collection per thread, and `begin` and `end` turn it for their caller, so
/// a thread that serves a phase another thread marks turns its own with them.
pub fn toggleThread() void {
    callgrind.toggleCollect();
}

/// Stop collecting and write the phase's part, named `phase`.
pub fn end(phase: [*:0]const u8) void {
    callgrind.toggleCollect();
    callgrind.dumpStatsAt(phase);
    callgrind.stopInstrumentation();
}
