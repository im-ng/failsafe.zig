// Recipe: breaker plus bulkhead (docs/recipes.md "Breaker plus bulkhead").
// Run with: zig build example-breaker-bulkhead
// The breaker is outside the bulkhead, so open-circuit calls never take a permit.
const std = @import("std");
const failsafe = @import("failsafe");

// Stands in for a dependency that is down.
fn failingCall() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const breaker_policy = try failsafe.circuitbreaker.Builder(i32).init(allocator, clock.clock())
        .withFailureThreshold(3)
        .withDelay(30 * std.time.ns_per_s)
        .withSuccessThreshold(1)
        .build();
    defer breaker_policy.deinit(allocator);

    const bulkhead_policy = try failsafe.bulkhead.Builder(i32).init(allocator, 8)
        .withMaxWaitTime(100 * std.time.ns_per_ms)
        .build();
    defer bulkhead_policy.deinit(allocator);

    // Breaker first: blocked calls never consume a bulkhead permit.
    const policies = [_]failsafe.Policy(i32){ breaker_policy, bulkhead_policy };
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    // Three failures trip the breaker; the fourth call is rejected before it
    // ever reaches the dependency.
    var index: usize = 0;
    while (index < 4) : (index += 1) {
        const outcome = try executor.get(failingCall, .{});
        switch (outcome) {
            .ok => std.debug.print("call {d}: ok\n", .{index + 1}),
            .fail => |err| std.debug.print("call {d}: {s}\n", .{ index + 1, @errorName(err.code) }),
        }
    }
}
