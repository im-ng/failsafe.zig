// Topic: adaptive throttler (STATUS.md "Adaptive throttler"). Run with: zig build 10-adaptive-throttler.
// The throttler derives a rejection probability from recent success/failure counts.
const std = @import("std");
const failsafe = @import("failsafe");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.ManualClock{};

    const throttler = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
        .withFailureRateThreshold(0.1, 10, 60 * std.time.ns_per_s)
        .withMaxRejectionRate(1)
        .buildThrottler();
    defer {
        throttler.deinit();
        allocator.destroy(throttler);
    }

    // Manual time keeps the window deterministic: 90 successes, 30 failures.
    var index: usize = 0;
    while (index < 90) : (index += 1) throttler.recordSuccess(io);
    index = 0;
    while (index < 30) : (index += 1) throttler.recordFailure(io);

    std.debug.print("rejection rate: {d:.3}\n", .{throttler.rejectionRate()});
}
