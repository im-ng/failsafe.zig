const std = @import("std");
const failsafe = @import("failsafe");

const CallCtx = struct { calls: usize = 0 };

fn flaky(ctx: *CallCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    if (ctx.calls < 3) {
        return .{ .fail = .{ .code = error.Boom } };
    }
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const fallback_builder = try failsafe.fallback.Builder(i32)
        .initWithResult(allocator, -1);
    const fallback = try fallback_builder.build();
    const retry = try failsafe.retrypolicy.Builder(i32)
        .init(allocator)
        .withMaxRetries(2)
        .build();
    const breaker = try failsafe.circuitbreaker.Builder(i32)
        .init(allocator, clock.clock())
        .withFailureThreshold(1)
        .build();

    const policies = [_]failsafe.Policy(i32){ fallback, retry, breaker };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = CallCtx{};
    const outcome = try executor.get(flaky, .{&ctx});
    std.debug.print(
        "attempts={d}, outcome={any}\n",
        .{ ctx.calls, outcome },
    );
}
