//! The byte-fed Host contract in glowcap_host.h. Classify refusals only,
//! after OK and WOULD_BLOCK. A recorded abort takes precedence over this
//! fallback. Only taking output has a prefix buffer or an unowed last frame.
const std = @import("std");
const c = @import("c_abi");
const Buffer = std.ArrayList(u8);

// A future discriminant must fail in the native error type, never park.
const host = @import("c_abi_host");
const pending = .{ host.GLOWCAP_LIFECYCLE_ACTIVE, host.GLOWCAP_LIFECYCLE_FINISHING, host.GLOWCAP_LIFECYCLE_TERMINATING };

const Action = enum { misuse, memory, recheck };
const Rule = struct { code: i32, action: Action, take_only: bool = false };
const rules = [_]Rule{
    .{ .code = c.GLOWCAP_ERR_INVALID_ARGUMENT, .action = .misuse },
    .{ .code = c.GLOWCAP_ERR_NULL_POINTER, .action = .misuse },
    .{ .code = c.GLOWCAP_ERR_BUFFER_TOO_SMALL, .action = .misuse, .take_only = true },
    .{ .code = c.GLOWCAP_ERR_INTERNAL, .action = .memory },
    .{ .code = c.GLOWCAP_ERR_CLOSED, .action = .recheck, .take_only = true },
};

pub fn rust(out: *Buffer, a: std.mem.Allocator) !void {
    try out.print(a, "\npub const fn lifecycle_pending(state: u32) -> bool {{\n\tstate == {d} || state == {d} || state == {d}\n}}\n", pending);
    try out.appendSlice(a, "\n#[derive(Clone, Copy, Debug, Eq, PartialEq)]\n" ++
        "pub enum PumpRefusal {\n\tMisuse,\n\tMemory,\n\tRecheck,\n\tEnded,\n}\n" ++
        "pub const fn pump_refusal(code: i32, taking: bool) -> PumpRefusal {\n\tmatch code {\n");
    for (rules) |rule| {
        const name = @tagName(rule.action);
        try out.print(a, "\t\t{d}{s} => PumpRefusal::{c}{s},\n", .{
            rule.code, if (rule.take_only) " if taking" else "", std.ascii.toUpper(name[0]), name[1..],
        });
    }
    try out.appendSlice(a, "\t\t_ => PumpRefusal::Ended,\n\t}\n}\n");
}

pub fn python(out: *Buffer, a: std.mem.Allocator) !void {
    try out.print(a, "\nPENDING_LIFECYCLES = ({d}, {d}, {d})\n", pending);
    try out.appendSlice(a, "\n\ndef pump_refusal(code: int, *, taking: bool) -> str:\n");
    for (rules) |rule| try out.print(a, "    if {s}code == {d}:\n        return \"{s}\"\n", .{
        if (rule.take_only) "taking and " else "", rule.code, @tagName(rule.action),
    });
    try out.appendSlice(a, "    return \"ended\"\n");
}

pub fn typescript(out: *Buffer, a: std.mem.Allocator) !void {
    try out.print(a, "\nexport function lifecyclePending(state: number): boolean {{\n    return state === {d} || state === {d} || state === {d};\n}}\n", pending);
    try out.appendSlice(a,
        \\
        \\/** Fallback for a refused feed or take with no recorded abort. */
        \\export function pumpRefusal(code: number, taking: boolean): "misuse" | "memory" | "recheck" | "ended" {
        \\
    );
    for (rules) |rule| try out.print(a, "    if ({s}code === {d}) return \"{s}\";\n", .{
        if (rule.take_only) "taking && " else "", rule.code, @tagName(rule.action),
    });
    try out.appendSlice(a, "    return \"ended\";\n}\n");
}

pub fn racket(out: *Buffer, a: std.mem.Allocator) !void {
    try out.print(a, "\n(provide lifecycle-pending?)\n(define (lifecycle-pending? state)\n  (or (= state {d}) (= state {d}) (= state {d})))\n", pending);
    try out.appendSlice(a, "\n(provide pump-refusal)\n(define (pump-refusal code taking?)\n  (cond\n");
    for (rules) |rule| try out.print(a, "    [{s}(= code {d}){s} '{s}]\n", .{
        if (rule.take_only) "(and taking? " else "", rule.code, if (rule.take_only) ")" else "", @tagName(rule.action),
    });
    try out.appendSlice(a, "    [else 'ended]))\n");
}
