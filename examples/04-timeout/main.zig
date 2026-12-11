// Recipe: timeout around a slow call (docs/recipes.md "Timeout around a slow call").
// Run with: zig build example-timeout
// The timeout cancels the execution at the deadline; it cannot kill a thread,
// so the user function observes cancellation through the Execution.
const std = @import("std");
const failsafe = @import("failsafe");

// Stands in for work that would run past the deadline. The sleep is cut short
// when the timeout policy cancels this execution.
fn slowCall(exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
    const io = exec.shared.runtime.io;
    std.Io.sleep(io, .{ .nanoseconds = 1 * std.time.ns_per_s }, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
    if (exec.isCanceled()) return .{ .fail = .{ .code = error.ExecutionCanceled } };
    return .{ .ok = 1 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const timeout_policy = try failsafe.timeout.Builder(i32).init(allocator, 200 * std.time.ns_per_ms).build();
    defer timeout_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){timeout_policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.getWithExecution(slowCall, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("finished within the deadline: {d}\n", .{value}),
        .fail => |err| std.debug.print("gave up: {s}\n", .{@errorName(err.code)}),
    }
}
