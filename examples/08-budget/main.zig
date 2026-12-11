// Topic: budget (STATUS.md "Budget"). Run with: zig build 08-budget.
// The budget caps the share of executions that may spend retries.
const std = @import("std");
const failsafe = @import("failsafe");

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
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);

    const budget = try failsafe.budget.Builder.init()
        .withMaxRate(0.2)
        .withMinConcurrency(3)
        .build(allocator);
    defer allocator.destroy(budget);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(3)
        .withBudget(budget)
        .build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.get(flaky, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("recovered {d} in {d} attempts\n", .{ value, attempts }),
        .fail => |err| std.debug.print("budget stopped retries: {s}\n", .{@errorName(err.code)}),
    }
    // Min concurrency keeps the first few executions below the rate cap.
    std.debug.print("budget rate: {d:.2}\n", .{budget.rate()});
}
