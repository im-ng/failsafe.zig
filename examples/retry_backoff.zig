// Recipe: retry with backoff (docs/recipes.md "Retry with backoff").
// Run with: zig build example-retry-backoff
// Keep the builder options in sync with docs/recipes.md and docs_examples.zig.
const std = @import("std");
const failsafe = @import("failsafe");

// A module-level counter keeps the call site identical to the recipe snippet
// (`executor.get(flaky, .{})`). This example runs one task at a time.
var attempts: usize = 0;

fn flaky() failsafe.Outcome(i32) {
    attempts += 1;
    if (attempts < 3) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    // Delays are 10, 20, and 40 ms, each with up to 5 ms of jitter.
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(3)
        .withBackoff(10 * std.time.ns_per_ms, 1 * std.time.ns_per_s)
        .withJitter(5 * std.time.ns_per_ms)
        .build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.get(flaky, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("recovered {d} after {d} attempts\n", .{ value, attempts }),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
