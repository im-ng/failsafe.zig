// Recipe: retry plus fallback (docs/recipes.md "Retry plus fallback").
// Run with: zig build example-retry-fallback
// The fallback is outermost, so it only answers after every retry has failed.
const std = @import("std");
const failsafe = @import("failsafe");

// Stands in for a remote call that is down right now, so the run shows the
// fallback answering with its safe default.
fn remoteCall() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

const FallbackCtx = struct {
    value: i32 = -1,

    fn fallback(self: *FallbackCtx) failsafe.Outcome(i32) {
        return .{ .ok = self.value };
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(2)
        .build();
    defer retry.deinit(allocator);

    var fb_ctx = FallbackCtx{};
    const fallback_builder = try failsafe.fallback.Builder(i32)
        .initWithFunc(allocator, &fb_ctx, FallbackCtx.fallback);
    const fallback_policy = try fallback_builder.build();
    defer fallback_policy.deinit(allocator);

    // Fallback is outermost. It sees the final result after all retries.
    // The first policy in the list is the outermost one.
    const policies = [_]failsafe.Policy(i32){ fallback_policy, retry };
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.get(remoteCall, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("fallback value: {d}\n", .{value}),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
