// Topic: rate limiter (STATUS.md "Rate limiter"). Run with: zig build 06-rate-limiter.
// A smooth limiter spaces calls evenly: ten executions per second here.
const std = @import("std");
const failsafe = @import("failsafe");

fn ok() failsafe.Outcome(i32) {
    return .{ .ok = 1 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);

    const policy = try failsafe.ratelimiter.Builder(i32).initSmooth(allocator, clock.clock(), 10, std.time.ns_per_s)
        .withMaxWaitTime(10 * std.time.ns_per_ms)
        .build();
    defer policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.get(ok, .{});
    switch (outcome) {
        .ok => std.debug.print("call admitted by the smooth rate limiter\n", .{}),
        .fail => |err| std.debug.print("rejected: {s}\n", .{@errorName(err.code)}),
    }
}
