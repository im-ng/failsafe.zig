// Recipe: run many calls at once (docs/recipes.md "Run many calls at once").
// Run with: zig build example-async
// getAsync does not block; each handle is awaited (or canceled) afterwards.
const std = @import("std");
const failsafe = @import("failsafe");

const CallCtx = struct { calls: usize = 0 };

// Each task owns its context, so the eight concurrent executions never share
// mutable state.
fn flaky(ctx: *CallCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    if (ctx.calls < 3) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(2)
        .build();
    defer retry.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const count = 8;
    var results: [count]failsafe.ExecutionResult(i32) = undefined;
    var contexts: [count]CallCtx = undefined;
    for (&results, &contexts) |*result, *ctx| {
        ctx.* = .{};
        result.* = try executor.getAsync(flaky, .{ctx});
    }

    var ok_count: usize = 0;
    var fail_count: usize = 0;
    for (&results) |*result| {
        switch (result.await()) {
            .ok => ok_count += 1,
            .fail => fail_count += 1,
        }
    }
    std.debug.print("{d} succeeded, {d} failed\n", .{ ok_count, fail_count });
}
