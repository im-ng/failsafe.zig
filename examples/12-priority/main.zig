// Topic: priority (STATUS.md "Priority"). Run with: zig build 12-priority.
// A Prioritizer turns registered rejection rates into a level threshold.
const std = @import("std");
const failsafe = @import("failsafe");

const RateCtx = struct { rate: f64 = 1 };

fn fixedRate(ctx: *anyopaque) f64 {
    const self: *RateCtx = @ptrCast(@alignCast(ctx));
    return self.rate;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.ManualClock{};
    _ = &clock;
    var levels = try failsafe.priority.LevelTracker.init(allocator, 1000);
    defer levels.deinit();
    var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
    defer prioritizer.deinit();

    var rate = RateCtx{};
    try prioritizer.register(.{ .ctx = @ptrCast(&rate), .compute = fixedRate });
    prioritizer.recordLevel(10);
    prioritizer.recordLevel(20);
    prioritizer.calibrate();

    std.debug.print("rejection rate: {d:.2}, threshold: {d}\n", .{
        prioritizer.rejectionRate(),
        prioritizer.rejectionThreshold(),
    });
}
