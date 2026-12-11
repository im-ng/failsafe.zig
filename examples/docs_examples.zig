// Compile-checked source for the snippets in docs/.
// Build with: zig build docs-examples
const std = @import("std");
const failsafe = @import("failsafe");

// ---------------------------------------------------------------- primer

fn Box(comptime T: type) type {
    return struct { value: T };
}

const IntBox = Box(i32);

const Err = error{ Boom, Closed };

fn primerFetch() Err!i32 {
    return error.Boom;
}

const Failure = struct {
    code: anyerror,
    cause: ?*const Failure = null,
    tag: ?*const anyopaque = null,
    detail: ?*const anyopaque = null,
};

fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, fail: Failure };
}

const IntOutcome = Outcome(i32);

fn userFetch() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

// Simplified shape, not the library type.
fn Policy(comptime T: type) type {
    _ = T;
    return struct {
        impl: *anyopaque,
        vtable: VTable,

        const VTable = struct {
            to_executor: *const fn (*anyopaque, std.mem.Allocator) void,
        };
    };
}

fn Listener(comptime E: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, E) void,
    };
}

// ---------------------------------------------------------------- shared helpers

const CallCtx = struct { calls: usize = 0 };

fn flaky(ctx: *CallCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    if (ctx.calls < 3) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 42 };
}

fn report(exec: *failsafe.Execution(i32), ctx: *CallCtx) failsafe.Outcome(i32) {
    _ = exec;
    return flaky(ctx);
}

const FallbackCtx = struct {
    value: i32 = -1,

    fn fallback(self: *FallbackCtx) failsafe.Outcome(i32) {
        return .{ .ok = self.value };
    }
};

fn loadFromRemote(_: *CallCtx) failsafe.Outcome(i32) {
    return .{ .ok = 7 };
}

fn fetchWithCancellation(exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
    if (exec.isCanceled()) return .{ .fail = .{ .code = error.ExecutionCanceled } };
    return .{ .ok = 1 };
}

fn perform(ctx: *failsafe.failsafehttp.FetchContext) failsafe.Outcome(failsafe.failsafehttp.HttpResult) {
    const result = failsafe.failsafehttp.fetch(ctx) catch |err| {
        return .{ .fail = .{ .code = err } };
    };
    const code: u16 = @backingInt(result.status);
    if (code >= 200 and code < 300) return .{ .ok = result };
    return .{ .fail = failsafe.failsafehttp.failureFor(result.status, result.retry_after_ns) };
}

fn makeRuntime(allocator: std.mem.Allocator, io: std.Io, clock: *failsafe.RealClock) failsafe.Runtime {
    return failsafe.Runtime.init(io, allocator, clock.clock(), 42);
}

// ---------------------------------------------------------------- recipes

fn retryRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(3)
        .withBackoff(10 * std.time.ns_per_ms, 1 * std.time.ns_per_s)
        .withJitter(5 * std.time.ns_per_ms)
        .build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = CallCtx{};
    const outcome = try executor.get(flaky, .{&ctx});
    _ = outcome;
}

fn retryFallbackRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(2)
        .build();
    defer retry.deinit(allocator);

    var fb_ctx = FallbackCtx{};
    const fallback_builder = try failsafe.fallback.Builder(i32)
        .initWithFunc(allocator, &fb_ctx, FallbackCtx.fallback);
    const fallback_policy = try fallback_builder.build();
    defer fallback_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){ fallback_policy, retry };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = CallCtx{};
    const outcome = try executor.get(loadFromRemote, .{&ctx});
    _ = outcome;
}

fn timeoutRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const timeout_policy = try failsafe.timeout.Builder(i32).init(allocator, 200 * std.time.ns_per_ms).build();
    defer timeout_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){timeout_policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.getWithExecution(fetchWithCancellation, .{});
    _ = outcome;
}

fn breakerBulkheadRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const breaker_policy = try failsafe.circuitbreaker.Builder(i32).init(allocator, runtime.clock)
        .withFailureThreshold(3)
        .withDelay(30 * std.time.ns_per_s)
        .withSuccessThreshold(1)
        .build();
    defer breaker_policy.deinit(allocator);

    const bulkhead_policy = try failsafe.bulkhead.Builder(i32).init(allocator, 8)
        .withMaxWaitTime(100 * std.time.ns_per_ms)
        .build();
    defer bulkhead_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){ breaker_policy, bulkhead_policy };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = &executor;
}

fn cacheRetryRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
    defer store.deinit();

    const cache_policy = try failsafe.cachepolicy.Builder(i32).init(allocator, store.cache())
        .withKey("user:42")
        .build();
    defer cache_policy.deinit(allocator);

    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator).withMaxRetries(2).build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){ cache_policy, retry };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = &executor;
}

fn httpRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) void {
    var client = std.http.Client{ .allocator = allocator, .io = runtime.io };
    defer client.deinit();
    const uri = std.Uri.parse("https://example.com/api") catch return;
    var ctx = failsafe.failsafehttp.FetchContext{ .client = &client, .uri = uri };

    const retry = try failsafe.failsafehttp.retryBuilder(allocator, 100 * std.time.ns_per_ms).build();
    defer retry.deinit(allocator);

    const policies = [_]failsafe.Policy(failsafe.failsafehttp.HttpResult){retry};
    var executor = failsafe.Executor(failsafe.failsafehttp.HttpResult).init(runtime, &policies);
    const outcome = try executor.get(perform, .{&ctx});
    _ = outcome;
}

fn hedgeRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const hedge = try failsafe.hedgepolicy.Builder(i32).init(allocator, runtime.clock)
        .withDelay(50 * std.time.ns_per_ms)
        .withMaxHedges(1)
        .build();
    defer hedge.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){hedge};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = CallCtx{};
    const outcome = try executor.get(flaky, .{&ctx});
    _ = outcome;
}

fn asyncRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator).build();
    defer retry.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){retry};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var results: [8]failsafe.ExecutionResult(i32) = undefined;
    var contexts: [8]CallCtx = undefined;
    for (&results, &contexts) |*result, *ctx| {
        ctx.* = .{};
        result.* = try executor.getAsync(flaky, .{ctx});
    }
    for (&results) |*result| {
        const outcome = result.await();
        _ = outcome;
    }
}

fn alwaysFails() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

fn walkthroughRetryFallback(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const retry = try failsafe.retrypolicy.Builder(i32).init(allocator)
        .withMaxRetries(1)
        .build();
    defer retry.deinit(allocator);

    const fallback_builder = try failsafe.fallback.Builder(i32)
        .initWithResult(allocator, 99);
    const fallback_policy = try fallback_builder.build();
    defer fallback_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){ fallback_policy, retry };
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(alwaysFails, .{});
    _ = outcome; // .ok == 99
}

fn walkthroughBreaker(allocator: std.mem.Allocator, runtime: failsafe.Runtime) anyerror!void {
    const breaker_policy = try failsafe.circuitbreaker.Builder(i32).init(allocator, runtime.clock)
        .withFailureThreshold(1)
        .withDelay(0)
        .withSuccessThreshold(1)
        .build();
    defer breaker_policy.deinit(allocator);

    const policies = [_]failsafe.Policy(i32){breaker_policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = try executor.get(alwaysFails, .{}); // opens

    var calls: usize = 0;
    _ = &calls;
}

fn cooperative(exec: *failsafe.Execution(i32), io: std.Io, delay: i128) failsafe.Outcome(i32) {
    if (exec.sleepOrCancel(io, delay)) |canceled| {
        return .{ .fail = canceled.failure.? };
    }
    return .{ .ok = 1 };
}

fn breakerClassification(allocator: std.mem.Allocator, clock: failsafe.Clock) anyerror!void {
    const breaker = try failsafe.circuitbreaker.Builder(i32).init(allocator, clock)
        .handleErrors(&.{ error.Timeout, error.ConnectionRefused })
        .build();
    defer breaker.deinit(allocator);
}

fn budgetSnippet(allocator: std.mem.Allocator) anyerror!void {
    const budget = try failsafe.budget.Builder.init()
        .withMaxRate(0.2)
        .withMinConcurrency(3)
        .build(allocator);
    defer allocator.destroy(budget);
}

fn adaptiveThrottlerSnippet(allocator: std.mem.Allocator, clock: failsafe.Clock) anyerror!void {
    const policy = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock)
        .withFailureRateThreshold(0.1, 1, 60 * std.time.ns_per_s)
        .withMaxRejectionRate(0.9)
        .build();
    defer policy.deinit(allocator);
}

fn adaptiveLimiterSnippet(allocator: std.mem.Allocator, clock: failsafe.Clock) anyerror!void {
    const policy = try failsafe.adaptivelimiter.Builder(i32).init(allocator, clock)
        .withLimits(1, 200, 20)
        .withRecentWindow(std.time.ns_per_s, 30 * std.time.ns_per_s, 50)
        .build();
    defer policy.deinit(allocator);
}

fn prioritySnippet(allocator: std.mem.Allocator, io: std.Io) anyerror!void {
    var levels = try failsafe.priority.LevelTracker.init(allocator, 1000);
    defer levels.deinit();
    var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
    defer prioritizer.deinit();
    prioritizer.calibrate();
}

fn rateLimiterSnippet(allocator: std.mem.Allocator, clock: failsafe.Clock) anyerror!void {
    const policy = try failsafe.ratelimiter.Builder(i32).initSmooth(allocator, clock, 10, std.time.ns_per_s)
        .withMaxWaitTime(10 * std.time.ns_per_ms)
        .build();
    defer policy.deinit(allocator);
}

fn configRecipe(allocator: std.mem.Allocator, runtime: failsafe.Runtime, clock: failsafe.Clock, environ_map: *std.process.Environ.Map) anyerror!void {
    const policies_json =
        \\[
        \\  {"type": "retry", "max_retries": 3, "delay_ms": 1, "max_delay_ms": 2},
        \\  {"type": "bulkhead", "max_concurrency": 4, "max_wait_ms": 100},
        \\  {"type": "fallback", "value": 0}
        \\]
    ;
    const env = failsafe.config.environMapSource(environ_map);
    var loaded = try failsafe.config.load(i32, allocator, clock, policies_json, env);
    defer loaded.deinit();

    const policies = loaded.policies;
    var executor = failsafe.Executor(i32).init(runtime, policies);
    defer executor.deinit();

    var ctx = CallCtx{};
    const outcome = try executor.get(flaky, .{&ctx});
    _ = outcome;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = makeRuntime(allocator, io, &clock);
    _ = &runtime;

    // Call the offline snippets so their bodies are analyzed *and* executed —
    // a drifting snippet fails the build instead of compiling silently.
    // The HTTP recipe is only referenced: it needs a live network to run.
    try retryRecipe(allocator, runtime);
    try retryFallbackRecipe(allocator, runtime);
    try timeoutRecipe(allocator, runtime);
    try breakerBulkheadRecipe(allocator, runtime);
    try cacheRetryRecipe(allocator, runtime);
    try hedgeRecipe(allocator, runtime);
    try asyncRecipe(allocator, runtime);
    try budgetSnippet(allocator);
    try adaptiveThrottlerSnippet(allocator, clock.clock());
    try adaptiveLimiterSnippet(allocator, clock.clock());
    try prioritySnippet(allocator, io);
    try rateLimiterSnippet(allocator, clock.clock());
    try configRecipe(allocator, runtime, clock.clock(), init.environ_map);
    try walkthroughRetryFallback(allocator, runtime);
    try walkthroughBreaker(allocator, runtime);
    try breakerClassification(allocator, clock.clock());
    _ = httpRecipe;
    _ = cooperative;
    _ = makeRuntime;

    _ = Box;
    _ = IntBox;
    _ = primerFetch;
    _ = IntOutcome;
    _ = userFetch;
    _ = report;
    _ = Policy;
    _ = Listener;
    _ = Failure;
}
