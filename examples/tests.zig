const std = @import("std");
const failsafe = @import("failsafe");

test "examples package links the failsafe module" {
    const outcome = failsafe.success(i32, 42);
    try std.testing.expectEqual(@as(i32, 42), outcome.ok);
}

test "examples package can build a policy" {
    const allocator = std.testing.allocator;
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(1)
        .build();
    defer retry.deinit(allocator);
}
