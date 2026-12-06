//! `CarriedError`: an error crosses between separately compiled archives by
//! name, and the reader recovers its own error from the name.
const std = @import("std");
const CarriedError = @import("glowcap").foundation.CarriedError;
const ErrorName = @import("glowcap").foundation.ErrorName;

// Stands for another archive's compilation, whose address is not this one's.
var other_compilation: u8 = 0;

test "carried error reads its own compilation's error from the ordinal" {
    const carried: CarriedError = .of(error.StaleCompletion);
    try std.testing.expectEqual(error.StaleCompletion, carried.local().?);
    try std.testing.expectEqualStrings("StaleCompletion", carried.name());
}

test "carried error from another compilation lands as the error its name says" {
    // The other compilation numbered StaleCompletion where this one numbers Busy.
    const carried: CarriedError = .{ .name_text = "StaleCompletion", .compilation = &other_compilation, .ordinal = @intFromError(error.Busy) };
    try std.testing.expectEqual(@as(?anyerror, null), carried.local());
    try std.testing.expectEqual(error.StaleCompletion, carried.within(error{ Busy, StaleCompletion }).?);
    try std.testing.expectEqual(@as(?error{Busy}, null), carried.within(error{Busy}));
}

test "carried error names its member of a set from either compilation" {
    const Set = error{ Busy, StaleCompletion };
    const here: CarriedError = .of(error.StaleCompletion);
    try std.testing.expectEqual(error.StaleCompletion, here.memberOf(Set).?);
    try std.testing.expectEqual(@as(?error{Busy}, null), here.memberOf(error{Busy}));
    const there: CarriedError = .{ .name_text = "StaleCompletion", .compilation = &other_compilation, .ordinal = @intFromError(error.Busy) };
    try std.testing.expectEqual(error.StaleCompletion, there.memberOf(Set).?);
    try std.testing.expectEqual(@as(?error{Busy}, null), there.memberOf(error{Busy}));
}

test "error name reads the error it was made from, and none reads null" {
    try std.testing.expectEqualStrings("StaleCompletion", ErrorName.of(error.StaleCompletion).name().?);
    try std.testing.expectEqual(@as(?[:0]const u8, null), ErrorName.none.name());
}
