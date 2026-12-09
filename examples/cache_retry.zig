// Recipe: cache plus retry (docs/recipes.md "Cache plus retry").
// Run with: zig build example-cache-retry
// The cache is outside the retry chain, so a hit skips retries entirely.
const std = @import("std");
const failsafe = @import("failsafe");

const CallCtx = struct { calls: usize = 0 };

fn loadUser(ctx: *CallCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
    defer store.deinit();

    const cache_policy = try failsafe.cachepolicy.Builder(i32).init(allocator, store.cache())
        .withKey("user:42")
        .build();
    defer cache_policy.deinit(allocator);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator).withMaxRetries(2).build();
    defer retry.deinit(allocator);

    // Cache outside retry: a hit skips the retry chain entirely.
    const policies = [_]failsafe.Policy(i32){ cache_policy, retry };
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var ctx = CallCtx{};
    _ = try executor.get(loadUser, .{&ctx});
    _ = try executor.get(loadUser, .{&ctx});
    // The second call hits the cache, so the backend ran only once.
    std.debug.print("two calls made {d} backend request(s)\n", .{ctx.calls});
}
