//! Validate the scalar shape of GlowcapDriverFailure before reading borrowed
//! names. The caller supplies the expected primary code (OK for a pending
//! listener stop). Release ownership always comes from the original result.
const std = @import("std");
const Buffer = std.ArrayList(u8);
const Language = enum { rust, typescript, python, racket, swift };

pub fn emit(out: *Buffer, a: std.mem.Allocator, comptime lang: Language) !void {
    try out.appendSlice(a, switch (lang) {
        .swift =>
        \\
        \\func driverFailureProblem(
        \\    _ code: Int32, _ primary: Int32, _ named: Bool, _ secondary: Int32,
        \\    _ count: UInt32, _ described: Bool, _ carrier: Bool
        \\) -> String? {
        \\    let OK = GLOWCAP_OK
        \\
        ,
        .rust => "\npub const fn driver_failure_problem(\n\tcode: i32,\n\tprimary: i32,\n\tnamed: bool,\n\tsecondary: i32,\n\tcount: u32,\n\tdescribed: bool,\n\tcarrier: bool,\n) -> Option<&'static str> {\n",
        .typescript => "\nexport function driverFailureProblem(\n    code: number, primary: number, named: boolean, secondary: number, count: number, described: boolean, carrier: boolean,\n): string | null {\n",
        .python => "\n\ndef driver_failure_problem(\n    code: int, primary: int, named: bool, secondary: int, count: int, described: bool, carrier: bool\n) -> str | None:\n",
        .racket => "\n(provide driver-failure-problem)\n(define (driver-failure-problem code primary named secondary count described carrier)\n  (cond\n",
    });
    const op = Conditions(lang);
    const success = comptime op.both(op.equal("code", "OK"), op.group(op.any(.{
        op.different("primary", "OK"), "named",     op.different("secondary", "OK"),
        op.different("count", "0"),    "described", "carrier",
    })));
    const primary = comptime op.any(.{
        op.different("primary", "code"),
        op.both(op.different("code", "OK"), op.negate("named")),
    });
    const counted = comptime op.different("count", "0");
    const secondary = comptime op.any(.{
        op.different(counted, op.different("secondary", "OK")),
        op.different(counted, "described"),
    });
    const guard = switch (lang) {
        .swift => "    if {s} {{ return \"{s}\" }}\n",
        .rust => "\tif {s} {{\n\t\treturn Some(\"{s}\");\n\t}}\n",
        .typescript => "    if ({s}) return \"{s}\";\n",
        .python => "    if {s}:\n        return \"{s}\"\n",
        .racket => "    [{s}\n     \"{s}\"]\n",
    };
    try out.print(a, guard, .{ success, "returned success with failure data" });
    try out.print(a, guard, .{ primary, "returned an inconsistent failure record" });
    try out.print(a, guard, .{ secondary, "returned an inconsistent secondary failure" });
    try out.appendSlice(a, switch (lang) {
        .swift => "    return nil\n}\n",
        .rust => "\tNone\n}\n",
        .typescript => "    return null;\n}\n",
        .python => "    return None\n",
        .racket => "    [else #f]))\n",
    });
    try emitCarrierDetail(out, a, lang);
}

// Only a record with a carrier phase reaches this check. A present alert
// or engine code may be zero. An absent one must be zero.
fn emitCarrierDetail(out: *Buffer, a: std.mem.Allocator, comptime lang: Language) !void {
    const driver = @import("c_abi_driver");
    const alert = driver.GLOWCAP_CARRIER_DETAIL_PEER_ALERT;
    const engine = driver.GLOWCAP_CARRIER_DETAIL_ENGINE_CODE;
    const op = Conditions(lang);
    const invalid = comptime op.any(.{
        op.different(op.mask(alert | engine), "flags"),
        if (lang == .racket) "(> alert 255)" else "(alert > 255)",
        op.both(op.equal(op.mask(alert), "0"), op.different("alert", "0")),
        op.both(op.equal(op.mask(engine), "0"), op.different("engine", "0")),
    });
    try out.print(a, switch (lang) {
        .rust => "\npub const fn invalid_carrier_detail(flags: u32, alert: u32, engine: i32) -> bool {{\n\t{s}\n}}\n",
        .swift => "\nfunc invalidCarrierDetail(_ flags: UInt32, _ alert: UInt32, _ engine: Int32) -> Bool {{\n    {s}\n}}\n",
        .typescript => "\nexport function invalidCarrierDetail(flags: number, alert: number, engine: number): boolean {{\n    return {s};\n}}\n",
        .python => "\n\ndef invalid_carrier_detail(flags: int, alert: int, engine: int) -> bool:\n    return {s}\n",
        .racket => "\n(provide invalid-carrier-detail?)\n(define (invalid-carrier-detail? flags alert engine)\n  {s})\n",
    }, .{invalid});
}

fn Conditions(comptime lang: Language) type {
    return struct {
        const Text = []const u8;

        fn equal(comptime x: Text, comptime y: Text) Text {
            return switch (lang) {
                .racket => "(equal? " ++ x ++ " " ++ y ++ ")",
                .typescript => "(" ++ x ++ " === " ++ y ++ ")",
                else => "(" ++ x ++ " == " ++ y ++ ")",
            };
        }

        fn different(comptime x: Text, comptime y: Text) Text {
            return switch (lang) {
                .racket => negate(equal(x, y)),
                .typescript => "(" ++ x ++ " !== " ++ y ++ ")",
                else => "(" ++ x ++ " != " ++ y ++ ")",
            };
        }

        fn negate(comptime x: Text) Text {
            return switch (lang) {
                .racket => "(not " ++ x ++ ")",
                .python => "not " ++ x,
                else => "!" ++ x,
            };
        }

        fn mask(comptime bits: u32) Text {
            return std.fmt.comptimePrint(if (lang == .racket) "(bitwise-and flags {d})" else "(flags & {d})", .{bits});
        }

        fn group(comptime x: Text) Text {
            return if (lang == .racket) x else "(" ++ x ++ ")";
        }

        fn both(comptime x: Text, comptime y: Text) Text {
            if (lang == .racket) return "(and " ++ x ++ " " ++ y ++ ")";
            return x ++ (if (lang == .python) " and " else " && ") ++ y;
        }

        fn any(comptime terms: anytype) Text {
            comptime var result: Text = if (lang == .racket) "(or" else "";
            inline for (terms, 0..) |term, i| {
                if (lang == .racket) {
                    result = result ++ " ";
                } else if (i != 0) {
                    result = result ++ (if (lang == .python) " or " else " || ");
                }
                result = result ++ term;
            }
            return if (lang == .racket) result ++ ")" else result;
        }
    };
}
