// Recipe: hedge a slow call (docs/recipes.md "Hedge a slow call").
// Run with: zig build example-hedge
// At 50 ms a second attempt starts; the first final result wins and the
// losing attempt is canceled.
const std = @import("std");
const failsafe = @import("failsafe");

// The first attempt is slow, so the hedge starts at 50 ms and wins before the
// original attempt can finish.
fn slowCall(exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
    const io = exec.shared.runtime.io;
    const delay_ns: i128 = if (exec.isHedge()) 50 * std.time.ns_per_ms else 300 * std.time.ns_per_ms;
    std.Io.sleep(io, .{ .nanoseconds = @intCast(delay_ns) }, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const clk = clock.clock();
    const runtime = failsafe.Runtime.init(io, allocator, clk, 42);

    const hedge = try failsafe.hedgepolicy.Builder(i32).init(allocator, clock.clock())
        .withDelay(50 * std.time.ns_per_ms)
        .withMaxHedges(1)
        .build();
    defer hedge.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){hedge};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const start = clk.now();
    const outcome = try executor.get(slowCall, .{});
    const elapsed_ms = @divFloor(clk.now() - start, std.time.ns_per_ms);

    switch (outcome) {
        .ok => |value| std.debug.print(
            "got {d} in {d} ms; a single slow attempt would have needed about 300 ms\n",
            .{ value, elapsed_ms },
        ),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
