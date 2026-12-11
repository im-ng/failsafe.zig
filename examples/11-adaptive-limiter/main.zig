// Topic: adaptive limiter (STATUS.md "Adaptive limiter"). Run with: zig build 11-adaptive-limiter.
// The limit starts at 20 and adapts from observed round-trip times.
const std = @import("std");
const failsafe = @import("failsafe");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var clock = failsafe.ManualClock{};
    var runtime = failsafe.Runtime.init(init.io, a, clock.clock(), 1);

    const limiter = try failsafe.adaptivelimiter.Builder(i32).init(a, clock.clock())
        .withLimits(1, 200, 20)
        .withRecentWindow(std.time.ns_per_s, 30 * std.time.ns_per_s, 50)
        .buildLimiter();
    defer {
        limiter.deinit();
        a.destroy(limiter);
    }

    // Drive the real acquisition path with one execution, as the executor does.
    const shared = try a.create(failsafe.execution.Shared(i32));
    shared.* = .{ .runtime = &runtime, .allocator = a, .start = clock.now_ns };
    const exec = try failsafe.Execution(i32).init(shared, a);
    var permit: failsafe.adaptivelimiter.Permit(i32) = undefined;
    if (try limiter.acquirePermitInto(exec, &permit)) |err| {
        std.debug.print("rejected by limit: {s}\n", .{@errorName(err.code)});
    } else {
        // The permit is held until the arena frees it; this example only shows
        // that an execution was admitted and what the current limit is.
        std.debug.print("admitted; limit = {d}, in flight = {d}\n", .{
            limiter.limitValue(),
            limiter.inflight(),
        });
    }
}
