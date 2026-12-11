const std = @import("std");
const failsafe = @import("failsafe");

fn flaky() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

const FallbackCtx = struct { value: i32 = -1 };

fn fallback(ctx: *FallbackCtx) failsafe.Outcome(i32) {
    return .{ .ok = ctx.value };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    // With(fallback, retry).Get(fn) == Fallback(Retry(fn)):
    // the retry policy runs first, then the fallback recovers the final failure.
    const retry_policy = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(2)
        .build();
    defer retry_policy.deinit(allocator);
    var fallback_ctx = FallbackCtx{};
    const fallback_builder = try failsafe.fallback.Builder(i32)
        .initWithFunc(allocator, &fallback_ctx, fallback);
    const fallback_policy = try fallback_builder.build();
    defer fallback_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){ fallback_policy, retry_policy };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    defer executor.deinit();

    const outcome = try executor.get(flaky, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("recovered value: {d}\n", .{value}),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
