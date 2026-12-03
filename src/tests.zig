const std = @import("std");
const failsafe = @import("../failsafe.zig");
const retry = failsafe.retrypolicy;
const fallback = failsafe.fallback;
const timeout = failsafe.timeout;
const breaker = failsafe.circuitbreaker;

fn manualRuntime(clock: *failsafe.ManualClock, seed: u64) failsafe.Runtime {
    return failsafe.Runtime.init(std.Io.Threaded.global_single_threaded.io(), std.testing.allocator, clock.clock(), seed);
}

fn expectFailure(outcome: failsafe.Outcome(i32), code: anyerror) !void {
    switch (outcome) {
        .ok => return error.TestUnexpectedSuccess,
        .fail => |f| try std.testing.expect(f.is(code)),
    }
}

// ---------------------------------------------------------------- kernel

test "executor returns a successful value" {
    var clock = failsafe.ManualClock{};
    const runtime = manualRuntime(&clock, 1);
    var executor = failsafe.Executor(i32).init(runtime, &.{});
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 42 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(42, outcome.ok);
}

test "executor returns a failure" {
    var clock = failsafe.ManualClock{};
    const runtime = manualRuntime(&clock, 1);
    var executor = failsafe.Executor(i32).init(runtime, &.{});
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    try expectFailure(outcome, error.Boom);
}

test "executor passes an execution to the function" {
    var clock = failsafe.ManualClock{};
    const runtime = manualRuntime(&clock, 1);
    var executor = failsafe.Executor(i32).init(runtime, &.{});
    const outcome = try executor.getWithExecution(struct {
        fn fn_(exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
            return .{ .ok = @intCast(exec.attempts()) };
        }
    }.fn_, .{});
    try std.testing.expectEqual(1, outcome.ok);
}

const DoneCtx = struct {
    successes: usize = 0,
    failures: usize = 0,
    done: usize = 0,
};

fn onDone(ctx: *anyopaque, event: failsafe.ExecutionDoneEvent(i32)) void {
    const self: *DoneCtx = @ptrCast(@alignCast(ctx));
    self.done += 1;
    if (event.failure == null) self.successes += 1 else self.failures += 1;
}

test "executor listeners observe outcomes" {
    var clock = failsafe.ManualClock{};
    const runtime = manualRuntime(&clock, 1);
    var ctx = DoneCtx{};
    var executor = failsafe.Executor(i32).init(runtime, &.{})
        .onDone(@ptrCast(&ctx), onDone);
    _ = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(1, ctx.done);
    try std.testing.expectEqual(1, ctx.successes);
}

// ---------------------------------------------------------------- retry

const RetryCtx = struct {
    attempts: usize = 0,
    fail_times: usize = 0,
    delays: [8]i128 = undefined,
    delay_count: usize = 0,
    schedule_ctx: *RetryCtx = undefined,
};

fn flaky(ctx: *RetryCtx) failsafe.Outcome(i32) {
    ctx.attempts += 1;
    if (ctx.attempts <= ctx.fail_times) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 42 };
}

fn recordDelay(ctx: *anyopaque, event: retry.RetryScheduledEvent(i32)) void {
    const self: *RetryCtx = @ptrCast(@alignCast(ctx));
    self.delays[self.delay_count] = event.delay;
    self.delay_count += 1;
}

test "retry succeeds on third attempt and applies backoff" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryCtx{ .fail_times = 2 };
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(3)
        .withBackoff(std.time.ns_per_ms, 10 * std.time.ns_per_ms)
        .onRetryScheduled(@ptrCast(&ctx), recordDelay)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(flaky, .{&ctx});
    try std.testing.expectEqual(42, outcome.ok);
    try std.testing.expectEqual(3, ctx.attempts);
    try std.testing.expectEqual(2, ctx.delay_count);
    try std.testing.expectEqual(std.time.ns_per_ms, ctx.delays[0]);
    try std.testing.expectEqual(2 * std.time.ns_per_ms, ctx.delays[1]);
}

test "retry reports ExceededError after default two retries" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryCtx{ .fail_times = 100 };
    const policy = try retry.Builder(i32).init(allocator).build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(flaky, .{&ctx});
    try expectFailure(outcome, retry.ErrRetriesExceeded);
    try std.testing.expectEqual(3, ctx.attempts);
}

test "backoff sequence is capped at maxDelay" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryCtx{ .fail_times = 100 };
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(6)
        .withBackoffFactor(2 * std.time.ns_per_s, 30 * std.time.ns_per_s, 2)
        .onRetryScheduled(@ptrCast(&ctx), recordDelay)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = try executor.get(flaky, .{&ctx});
    const expected = [_]i128{ 2, 4, 8, 16, 30, 30 };
    try std.testing.expectEqual(expected.len, ctx.delay_count);
    for (expected, 0..) |seconds, index| {
        try std.testing.expectEqual(seconds * std.time.ns_per_s, ctx.delays[index]);
    }
}

const AbortCtx = struct { attempts: usize = 0 };

fn abortingFn(ctx: *AbortCtx) failsafe.Outcome(i32) {
    ctx.attempts += 1;
    return .{ .fail = .{ .code = error.Fatal } };
}

test "abort condition stops retries" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = AbortCtx{};
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(5)
        .abortOnErrors(&.{error.Fatal})
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(abortingFn, .{&ctx});
    try expectFailure(outcome, error.Fatal);
    try std.testing.expectEqual(1, ctx.attempts);
}

// ---------------------------------------------------------------- fallback

const FallbackCtx = struct {
    calls: usize = 0,
    cancel_in_fn: bool = false,
    fn_ctx: *FallbackCtx = undefined,
};

fn fallbackFn(ctx: *FallbackCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    return .{ .ok = 7 };
}

const CancelCtx = struct { attempts_marker: usize = 0 };

test "fallback replaces the failure and restores success" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = FallbackCtx{};
    var source = RetryCtx{ .fail_times = 1 };
    var done = DoneCtx{};
    const fb_builder = try fallback.Builder(i32).initWithFunc(allocator, &ctx, fallbackFn);
    const policy = try fb_builder.build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies)
        .onSuccess(@ptrCast(&done), onDone);
    const outcome = try executor.get(flaky, .{&source});
    try std.testing.expectEqual(7, outcome.ok);
    try std.testing.expectEqual(1, ctx.calls);
    try std.testing.expectEqual(1, done.successes);
}

test "fallback with a static result frees its context" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var source = RetryCtx{ .fail_times = 1 };
    const fb_builder = try fallback.Builder(i32).initWithResult(allocator, 99);
    const policy = try fb_builder.build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(flaky, .{&source});
    try std.testing.expectEqual(99, outcome.ok);
}

test "fallback is skipped when the execution is canceled" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var fb_ctx = FallbackCtx{};
    var cancel_ctx = CancelCtx{};
    const fb_builder = try fallback.Builder(i32).initWithFunc(allocator, &fb_ctx, fallbackFn);
    const policy = try fb_builder.build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(struct {
        fn fn_(ctx: *CancelCtx, exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
            ctx.attempts_marker = 1;
            _ = exec.cancel(exec.shared.runtime.io, null);
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{&cancel_ctx});
    try expectFailure(outcome, error.ExecutionCanceled);
    try std.testing.expectEqual(0, fb_ctx.calls);
}

// ---------------------------------------------------------------- timeout

const SleepCtx = struct { sleep_ns: i128, io: std.Io };

fn sleepy(ctx: *SleepCtx) failsafe.Outcome(i32) {
    // A canceled task still returns its function result; cancellation is visible
    // on the Execution we were handed.
    std.Io.sleep(ctx.io, .{ .nanoseconds = @intCast(ctx.sleep_ns) }, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
    return .{ .ok = 1 };
}

test "timeout interrupts a slow function" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    const policy = try timeout.Builder(i32).init(allocator, 5 * std.time.ns_per_ms).build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = SleepCtx{ .sleep_ns = 200 * std.time.ns_per_ms, .io = io };
    const outcome = try executor.get(sleepy, .{&ctx});
    try expectFailure(outcome, timeout.ErrExceeded);
}

test "timeout cancels a retry during its delay" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);

    const rp = try retry.Builder(i32).init(allocator)
        .withMaxRetries(20)
        .withDelay(5 * std.time.ns_per_s)
        .build();
    defer rp.deinit(allocator);
    const tp = try timeout.Builder(i32).init(allocator, 20 * std.time.ns_per_ms).build();
    defer tp.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){ tp, rp };
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const before = std.Io.Timestamp.now(io, .awake);
    var ctx = RetryCtx{ .fail_times = 100 };
    const outcome = try executor.get(flaky, .{&ctx});
    const elapsed = std.Io.Timestamp.durationTo(before, std.Io.Timestamp.now(io, .awake));

    try expectFailure(outcome, timeout.ErrExceeded);
    try std.testing.expect(elapsed.nanoseconds < std.time.ns_per_s);
    try std.testing.expectEqual(1, ctx.attempts);
}

test "timeout passes a fast successful function through" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    const policy = try timeout.Builder(i32).init(allocator, 500 * std.time.ns_per_ms).build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 9 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(9, outcome.ok);
}

// ---------------------------------------------------------------- circuit breaker

const BreakerCtx = struct { fail: bool = true, attempts: usize = 0 };

fn breakerFn(ctx: *BreakerCtx) failsafe.Outcome(i32) {
    ctx.attempts += 1;
    if (ctx.fail) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 5 };
}

test "circuit breaker opens and blocks subsequent attempts" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = BreakerCtx{};
    const policy = try breaker.Builder(i32).init(allocator, clock.clock())
        .withFailureThreshold(2)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = try executor.get(breakerFn, .{&ctx});
    _ = try executor.get(breakerFn, .{&ctx});
    try std.testing.expectEqual(2, ctx.attempts);
    const blocked = try executor.get(breakerFn, .{&ctx});
    try expectFailure(blocked, breaker.ErrOpen);
    try std.testing.expectEqual(2, ctx.attempts);
}

test "circuit breaker recovers through half-open" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = BreakerCtx{};
    const policy = try breaker.Builder(i32).init(allocator, clock.clock())
        .withFailureThreshold(1)
        .withDelay(0)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = try executor.get(breakerFn, .{&ctx}); // opens
    ctx.fail = false;
    const recovered = try executor.get(breakerFn, .{&ctx}); // half-open -> success -> closed
    try std.testing.expectEqual(5, recovered.ok);
    const after = try executor.get(breakerFn, .{&ctx});
    try std.testing.expectEqual(5, after.ok);
    try std.testing.expectEqual(3, ctx.attempts);
}

test "composition order is observable: retry outside breaker" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryCtx{ .fail_times = 2 };
    const rp = try retry.Builder(i32).init(allocator).withMaxRetries(1).build();
    defer rp.deinit(allocator);
    const cp = try breaker.Builder(i32).init(allocator, clock.clock()).withFailureThreshold(1).build();
    defer cp.deinit(allocator);

    const outer = [_]failsafe.Policy(i32){ rp, cp };
    var executor = failsafe.Executor(i32).init(runtime, &outer);
    const outcome = try executor.get(flaky, .{&ctx});
    try expectFailure(outcome, retry.ErrRetriesExceeded);
    try std.testing.expectEqual(1, ctx.attempts);
}

test "composition order is observable: breaker outside retry" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryCtx{ .fail_times = 2 };
    const rp = try retry.Builder(i32).init(allocator).withMaxRetries(2).build();
    defer rp.deinit(allocator);
    const cp = try breaker.Builder(i32).init(allocator, clock.clock()).withFailureThreshold(1).build();
    defer cp.deinit(allocator);

    const inner = [_]failsafe.Policy(i32){ cp, rp };
    var executor = failsafe.Executor(i32).init(runtime, &inner);
    const outcome = try executor.get(flaky, .{&ctx});
    try std.testing.expectEqual(42, outcome.ok);
    try std.testing.expectEqual(3, ctx.attempts);
}

test "handleErrors limits which failures are retried" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = AbortCtx{};
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(3)
        .handleErrors(&.{error.Boom})
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(abortingFn, .{&ctx});
    try expectFailure(outcome, error.Fatal);
    try std.testing.expectEqual(1, ctx.attempts);
}

test "async execution returns a result" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    var executor = failsafe.Executor(i32).init(runtime, &.{});
    var result = try executor.getAsync(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 11 };
        }
    }.fn_, .{});
    const outcome = result.await();
    try std.testing.expectEqual(11, outcome.ok);
}

test "async execution can be canceled" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    var executor = failsafe.Executor(i32).init(runtime, &.{});
    var ctx = SleepCtx{ .sleep_ns = 2 * std.time.ns_per_s, .io = io };
    var result = try executor.getAsync(sleepy, .{&ctx});
    const outcome = result.cancel();
    try expectFailure(outcome, error.ExecutionCanceled);
}

test "circuit breaker is safe under concurrent executions" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 7);
    const policy = try breaker.Builder(i32).init(allocator, clock.clock())
        .withFailureThreshold(1000)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var results: [32]failsafe.ExecutionResult(i32) = undefined;
    for (&results) |*result| {
        result.* = try executor.getAsync(struct {
            fn fn_() failsafe.Outcome(i32) {
                return .{ .ok = 1 };
            }
        }.fn_, .{});
    }
    for (&results) |*result| {
        const outcome = result.await();
        try std.testing.expectEqual(1, outcome.ok);
    }
}

// ---------------------------------------------------------------- HTTP integration

test "HTTP retry policy classifies status codes" {
    try std.testing.expect(failsafe.failsafehttp.isRetriableStatus(.too_many_requests));
    try std.testing.expect(failsafe.failsafehttp.isRetriableStatus(.internal_server_error));
    try std.testing.expect(!failsafe.failsafehttp.isRetriableStatus(.not_implemented));
    try std.testing.expect(!failsafe.failsafehttp.isRetriableStatus(.not_found));
    try std.testing.expect(!failsafe.failsafehttp.isRetriableStatus(.ok));
}

const HttpCtx = struct {
    calls: usize = 0,
    delay: i128 = -1,
};

fn flakyHttp(ctx: *HttpCtx) failsafe.Outcome(failsafe.failsafehttp.HttpResult) {
    ctx.calls += 1;
    if (ctx.calls < 3) {
        return .{ .fail = failsafe.failsafehttp.failureFor(.service_unavailable, null) };
    }
    return .{ .ok = .{ .status = .ok } };
}

fn recordHttpDelay(ctx: *anyopaque, event: failsafe.retrypolicy.RetryScheduledEvent(failsafe.failsafehttp.HttpResult)) void {
    const self: *HttpCtx = @ptrCast(@alignCast(ctx));
    self.delay = event.delay;
}

test "HTTP retry policy retries 5xx responses" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = HttpCtx{};
    const policy = try failsafe.failsafehttp.retryBuilder(allocator, 0)
        .onRetryScheduled(@ptrCast(&ctx), recordHttpDelay)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(failsafe.failsafehttp.HttpResult){policy};
    var executor = failsafe.Executor(failsafe.failsafehttp.HttpResult).init(runtime, &policies);
    const outcome = try executor.get(flakyHttp, .{&ctx});
    try std.testing.expectEqual(@as(u16, 200), @backingInt(outcome.ok.status));
    try std.testing.expectEqual(@as(usize, 3), ctx.calls);
}

const RetryAfterCtx = struct { calls: usize = 0, delay: i128 = -1 };

fn retryAfterFn(ctx: *RetryAfterCtx) failsafe.Outcome(failsafe.failsafehttp.HttpResult) {
    ctx.calls += 1;
    if (ctx.calls == 1) {
        return .{ .fail = failsafe.failsafehttp.failureFor(.too_many_requests, 5 * std.time.ns_per_ms) };
    }
    return .{ .ok = .{ .status = .ok } };
}

fn recordRetryAfter(ctx: *anyopaque, event: failsafe.retrypolicy.RetryScheduledEvent(failsafe.failsafehttp.HttpResult)) void {
    const self: *RetryAfterCtx = @ptrCast(@alignCast(ctx));
    self.delay = event.delay;
}

test "HTTP retry delay uses Retry-After" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var ctx = RetryAfterCtx{};
    const policy = try failsafe.failsafehttp.retryBuilder(allocator, 0)
        .onRetryScheduled(@ptrCast(&ctx), recordRetryAfter)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(failsafe.failsafehttp.HttpResult){policy};
    var executor = failsafe.Executor(failsafe.failsafehttp.HttpResult).init(runtime, &policies);
    _ = try executor.get(retryAfterFn, .{&ctx});
    try std.testing.expectEqual(5 * std.time.ns_per_ms, ctx.delay);
}

// ---------------------------------------------------------------- priority

test "level tracker returns the level at a quantile" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tracker = try failsafe.priority.LevelTracker.init(allocator, 4);
    defer tracker.deinit();
    tracker.record(io, 0);
    tracker.record(io, 1);
    tracker.record(io, 2);
    tracker.record(io, 3);
    try std.testing.expectEqual(@as(u16, 1), tracker.getLevel(io, 0.5));
}

test "usage tracker gives heavy users a lower level" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tracker = failsafe.priority.UsageTracker.init(allocator, clock.clock(), 60 * std.time.ns_per_s, 10);
    defer tracker.deinit();
    try tracker.recordUsage(io, "heavy", 100);
    try tracker.recordUsage(io, "light", 1);
    const heavy = tracker.getLevel(io, "heavy", .medium);
    const light = tracker.getLevel(io, "light", .medium);
    try std.testing.expect(heavy < light);
}

const RateCtx = struct { rate: f64 = 0.5 };

fn fixedRate(ctx: *anyopaque) f64 {
    const self: *RateCtx = @ptrCast(@alignCast(ctx));
    return self.rate;
}

const ThresholdCtx = struct { calls: usize = 0 };

fn onThreshold(ctx: *anyopaque, _: failsafe.priority.ThresholdChangedEvent) void {
    const self: *ThresholdCtx = @ptrCast(@alignCast(ctx));
    self.calls += 1;
}

test "prioritizer calibrates a threshold from registered stats" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var levels = try failsafe.priority.LevelTracker.init(allocator, 100);
    defer levels.deinit();
    var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
    defer prioritizer.deinit();
    var rate = RateCtx{};
    var changed = ThresholdCtx{};
    try prioritizer.register(.{ .ctx = @ptrCast(&rate), .compute = fixedRate });
    prioritizer.onThresholdChanged(@ptrCast(&changed), onThreshold);
    var index: usize = 0;
    while (index < 10) : (index += 1) prioritizer.recordLevel(@intCast(index));

    prioritizer.calibrate();
    try std.testing.expect(prioritizer.rejectionRate() > 0);
    try std.testing.expect(prioritizer.rejectionThreshold() > 0);
    try std.testing.expectEqual(@as(usize, 1), changed.calls);
}

test "prioritized throttler uses the rejection threshold" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var levels = try failsafe.priority.LevelTracker.init(allocator, 2);
    defer levels.deinit();
    var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
    defer prioritizer.deinit();
    var rate = RateCtx{ .rate = 1 };
    try prioritizer.register(.{ .ctx = @ptrCast(&rate), .compute = fixedRate });
    prioritizer.recordLevel(10);
    prioritizer.recordLevel(20);
    prioritizer.calibrate();

    const throttler = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
        .withPrioritizer(&prioritizer)
        .withMaxRejectionRate(1)
        .buildThrottler();
    defer {
        throttler.deinit();
        allocator.destroy(throttler);
    }
    var runtime = manualRuntime(&clock, 1);
    try std.testing.expect(throttler.acquirePermitWithLevel(&runtime, 10) != null);
    try std.testing.expect(throttler.acquirePermitWithLevel(&runtime, 20) == null);
}

// ---------------------------------------------------------------- adaptive limiter

const LimitCtx = struct { changes: usize = 0 };

fn onLimitChanged(ctx: *anyopaque, _: failsafe.adaptivelimiter.LimitChangedEvent) void {
    const self: *LimitCtx = @ptrCast(@alignCast(ctx));
    self.changes += 1;
}

test "adaptive limiter raises the limit on stable samples" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    var ctx = LimitCtx{};
    const limiter = try failsafe.adaptivelimiter.Builder(i32).init(allocator, clock.clock())
        .withLimits(1, 200, 20)
        .withMaxLimitFactor(50)
        .withRecentWindow(0, 30 * std.time.ns_per_s, 2)
        .onLimitChanged(@ptrCast(&ctx), onLimitChanged)
        .buildLimiter();
    defer {
        limiter.deinit();
        allocator.destroy(limiter);
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    clock.advance(std.time.ns_per_ms);
    try limiter.recordSample(io, std.time.ns_per_ms, 1);
    clock.advance(std.time.ns_per_ms);
    try limiter.recordSample(io, std.time.ns_per_ms, 1);
    try std.testing.expect(limiter.limitValue() > 20);
    try std.testing.expect(ctx.changes > 0);
}

test "adaptive limiter rejects executions beyond the initial limit" {
    var clock = failsafe.ManualClock{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = manualRuntime(&clock, 1);

    // Drive the limiter directly through the same acquisition path the executor uses.
    // With a fixed limit and no queueing (max_wait defaults to 0) only `initial_limit`
    // permits may be held at once and further attempts are rejected immediately, so this
    // is deterministic and does not depend on thread scheduling or real time.
    var limiter = try failsafe.adaptivelimiter.Builder(i32).init(allocator, clock.clock())
        .withLimits(2, 2, 2)
        .buildLimiter();
    defer {
        limiter.deinit();
        allocator.destroy(limiter);
    }

    const shared = try allocator.create(failsafe.execution.Shared(i32));
    shared.* = .{ .runtime = &runtime, .allocator = allocator, .start = clock.now_ns };

    var accepted: usize = 0;
    var exceeded: usize = 0;
    for (0..6) |_| {
        const exec = try failsafe.Execution(i32).init(shared, allocator);
        var permit: failsafe.adaptivelimiter.Permit(i32) = undefined;
        if (try limiter.acquirePermitInto(exec, &permit)) |_| {
            exceeded += 1;
        } else {
            accepted += 1;
        }
    }
    // Exactly `initial_limit` permits are held and the rest are rejected; the limiter
    // keeps reporting them as in flight and rejects every further attempt.
    try std.testing.expectEqual(@as(usize, 2), accepted);
    try std.testing.expect(exceeded > 0);
    try std.testing.expectEqual(@as(usize, 2), limiter.inflight());

    // While the two permits remain held, a further attempt is still rejected.
    const exec2 = try failsafe.Execution(i32).init(shared, allocator);
    var extra: failsafe.adaptivelimiter.Permit(i32) = undefined;
    try std.testing.expect((try limiter.acquirePermitInto(exec2, &extra)) != null);
}

const LevelCtx = struct { value: u16 = 10 };

fn fixedLevel(ctx: *anyopaque, _: *failsafe.Execution(i32)) u16 {
    const self: *LevelCtx = @ptrCast(@alignCast(ctx));
    return self.value;
}

test "prioritized limiter rejects levels below the threshold" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    const io = runtime.io;
    var levels = try failsafe.priority.LevelTracker.init(allocator, 2);
    defer levels.deinit();
    var prioritizer = failsafe.priority.Prioritizer.init(allocator, io, &levels);
    defer prioritizer.deinit();
    var rate = RateCtx{ .rate = 1 };
    try prioritizer.register(.{ .ctx = @ptrCast(&rate), .compute = fixedRate });
    prioritizer.recordLevel(10);
    prioritizer.recordLevel(20);
    prioritizer.calibrate();

    var level_ctx = LevelCtx{};
    const policy = try failsafe.adaptivelimiter.Builder(i32).init(allocator, clock.clock())
        .withPrioritizer(&prioritizer)
        .withLevelFn(@ptrCast(&level_ctx), fixedLevel)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const blocked = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    try expectFailure(blocked, failsafe.adaptivelimiter.ErrExceeded);

    level_ctx.value = 20;
    const allowed = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(1, allowed.ok);
}

// ---------------------------------------------------------------- adaptive throttler

test "adaptive throttler computes the SRE rejection rate" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const throttler = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
        .withFailureRateThreshold(0.1, 0, 60 * std.time.ns_per_s)
        .withMaxRejectionRate(1)
        .buildThrottler();
    defer {
        throttler.deinit();
        allocator.destroy(throttler);
    }
    var index: usize = 0;
    while (index < 90) : (index += 1) throttler.recordSuccess(std.Io.Threaded.global_single_threaded.io());
    index = 0;
    while (index < 30) : (index += 1) throttler.recordFailure(std.Io.Threaded.global_single_threaded.io());
    const rate = throttler.rejectionRate();
    try std.testing.expect(@abs(rate - 20.0 / 121.0) < 0.001);
}

test "adaptive throttler waits for the execution threshold" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const throttler = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
        .withFailureRateThreshold(0.1, 10, 60 * std.time.ns_per_s)
        .buildThrottler();
    defer {
        throttler.deinit();
        allocator.destroy(throttler);
    }
    throttler.recordFailure(std.Io.Threaded.global_single_threaded.io());
    var runtime = manualRuntime(&clock, 1);
    var index: usize = 0;
    while (index < 20) : (index += 1) {
        try std.testing.expect(throttler.acquirePermit(&runtime) == null);
    }
}

test "adaptive throttler rejects some executions under failures" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 7);
    const policy = try failsafe.adaptivethrottler.Builder(i32).init(allocator, clock.clock())
        .withFailureRateThreshold(0.1, 1, 60 * std.time.ns_per_s)
        .withMaxRejectionRate(1)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var rejected: usize = 0;
    var index: usize = 0;
    while (index < 40) : (index += 1) {
        const outcome = try executor.get(struct {
            fn fn_() failsafe.Outcome(i32) {
                return .{ .fail = .{ .code = error.Boom } };
            }
        }.fn_, .{});
        switch (outcome) {
            .ok => {},
            .fail => |f| if (f.is(failsafe.adaptivethrottler.ErrExceeded)) {
                rejected += 1;
            },
        }
    }
    try std.testing.expect(rejected > 0);
}

// ---------------------------------------------------------------- cache

const CacheCtx = struct {
    calls: usize = 0,
    hits: usize = 0,
    misses: usize = 0,
    cached: usize = 0,
};

fn cachedFn(ctx: *CacheCtx) failsafe.Outcome(i32) {
    ctx.calls += 1;
    return .{ .ok = 42 };
}

fn onCacheHit(ctx: *anyopaque, event: failsafe.ExecutionDoneEvent(i32)) void {
    const self: *CacheCtx = @ptrCast(@alignCast(ctx));
    self.hits += 1;
    _ = event;
}

fn onCacheMiss(ctx: *anyopaque, event: failsafe.ExecutionEvent(i32)) void {
    const self: *CacheCtx = @ptrCast(@alignCast(ctx));
    self.misses += 1;
    _ = event;
}

fn onResultCached(ctx: *anyopaque, event: failsafe.ExecutionEvent(i32)) void {
    const self: *CacheCtx = @ptrCast(@alignCast(ctx));
    self.cached += 1;
    _ = event;
}

fn cacheOnlyZero(_: *anyopaque, value: i32, _: ?failsafe.Failure) bool {
    return value == 0;
}

test "cache hit short-circuits the inner function" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
    defer store.deinit();
    var ctx = CacheCtx{};
    const policy = try failsafe.cachepolicy.Builder(i32).init(allocator, store.cache())
        .withKey("connection")
        .onCacheHit(@ptrCast(&ctx), onCacheHit)
        .onCacheMiss(@ptrCast(&ctx), onCacheMiss)
        .onResultCached(@ptrCast(&ctx), onResultCached)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const first = try executor.get(cachedFn, .{&ctx});
    const second = try executor.get(cachedFn, .{&ctx});
    try std.testing.expectEqual(42, first.ok);
    try std.testing.expectEqual(42, second.ok);
    try std.testing.expectEqual(1, ctx.calls);
    try std.testing.expectEqual(1, ctx.hits);
    try std.testing.expectEqual(1, ctx.misses);
    try std.testing.expectEqual(1, ctx.cached);
}

test "cacheIf controls which results are cached" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var store = failsafe.cachepolicy.StringCache(i32).init(allocator);
    defer store.deinit();
    var ctx = CacheCtx{};
    const cache_builder = failsafe.cachepolicy.Builder(i32).init(allocator, store.cache());
    const cache_builder2 = try cache_builder.cacheIf(@ptrCast(&ctx), cacheOnlyZero);
    const policy = try cache_builder2.withKey("k").build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    _ = try executor.get(cachedFn, .{&ctx});
    _ = try executor.get(cachedFn, .{&ctx});
    try std.testing.expectEqual(2, ctx.calls);
    try std.testing.expectEqual(@as(?i32, null), store.cache().get("k"));
}

// ---------------------------------------------------------------- hedge

const HedgeCtx = struct {
    io: std.Io,
    hedges_started: usize = 0,
};

fn hedgeFn(ctx: *HedgeCtx, exec: *failsafe.Execution(i32)) failsafe.Outcome(i32) {
    const is_hedge = exec.isHedge();
    const sleep_ns: i128 = if (is_hedge) 10 * std.time.ns_per_ms else 300 * std.time.ns_per_ms;
    std.Io.sleep(ctx.io, .{ .nanoseconds = @intCast(sleep_ns) }, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
    return .{ .ok = if (is_hedge) 2 else 1 };
}

fn countHedge(ctx: *anyopaque, _: failsafe.ExecutionEvent(i32)) void {
    const self: *HedgeCtx = @ptrCast(@alignCast(ctx));
    self.hedges_started += 1;
}

test "hedge returns the fastest result and cancels the loser" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    var ctx = HedgeCtx{ .io = io };
    const policy = try failsafe.hedgepolicy.Builder(i32).init(allocator, clock.clock())
        .withDelay(20 * std.time.ns_per_ms)
        .withMaxHedges(1)
        .onHedge(@ptrCast(&ctx), countHedge)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    const outcome = try executor.getWithExecution(hedgeFn, .{&ctx});
    try std.testing.expectEqual(2, outcome.ok);
    try std.testing.expectEqual(1, ctx.hedges_started);
}

test "budget exhaustion does not fail a hedged execution" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);

    const budget = try failsafe.budget.Builder.init()
        .withMinConcurrency(0)
        .withMaxRate(0)
        .build(allocator);
    defer allocator.destroy(budget);
    _ = budget.tryAcquirePermit(); // makes the next permit exceed the rate

    const policy = try failsafe.hedgepolicy.Builder(i32).init(allocator, clock.clock())
        .withDelay(10 * std.time.ns_per_ms)
        .withBudget(budget)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    var ctx = HedgeCtx{ .io = io };
    const outcome = try executor.getWithExecution(hedgeFn, .{&ctx});
    try std.testing.expectEqual(1, outcome.ok);
    try std.testing.expectEqual(0, ctx.hedges_started);
}

// ---------------------------------------------------------------- bulkhead

test "bulkhead semaphore caps concurrent permits" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bh = try failsafe.bulkhead.Builder(i32).init(allocator, 2).buildBulkhead();
    defer {
        bh.deinit();
        allocator.destroy(bh);
    }
    try std.testing.expect(bh.tryAcquirePermit());
    try std.testing.expect(bh.tryAcquirePermit());
    try std.testing.expect(!bh.tryAcquirePermit());
    bh.releasePermit(io);
    try std.testing.expect(bh.tryAcquirePermit());
}

test "bulkhead policy rejects an execution when full" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    const policy = try failsafe.bulkhead.Builder(i32).init(allocator, 1).build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var ctx = SleepCtx{ .sleep_ns = 300 * std.time.ns_per_ms, .io = io };
    var first = try executor.getAsync(sleepy, .{&ctx});
    try std.Io.sleep(io, .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake);

    const blocked = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    try expectFailure(blocked, failsafe.bulkhead.ErrFull);
    _ = first.await();
}

test "bulkhead queues an execution until a permit is released" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    const policy = try failsafe.bulkhead.Builder(i32).init(allocator, 1)
        .withMaxWaitTime(2 * std.time.ns_per_s)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var ctx = SleepCtx{ .sleep_ns = 150 * std.time.ns_per_ms, .io = io };
    var first = try executor.getAsync(sleepy, .{&ctx});
    try std.Io.sleep(io, .{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake);

    const before = std.Io.Timestamp.now(io, .awake);
    const queued = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 2 };
        }
    }.fn_, .{});
    const elapsed = std.Io.Timestamp.durationTo(before, std.Io.Timestamp.now(io, .awake));

    try std.testing.expectEqual(2, queued.ok);
    try std.testing.expect(elapsed.nanoseconds > 50 * std.time.ns_per_ms);
    _ = first.await();
}

// ---------------------------------------------------------------- rate limiter

test "smooth rate limiter reserves increasing waits" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const rl = try failsafe.ratelimiter.Builder(i32)
        .initSmooth(allocator, clock.clock(), 2, std.time.ns_per_s)
        .buildLimiter();
    defer allocator.destroy(rl);
    try std.testing.expectEqual(@as(i128, 0), rl.reserve(1, -1));
    try std.testing.expectEqual(@as(i128, 500 * std.time.ns_per_ms), rl.reserve(1, -1));
    try std.testing.expectEqual(@as(i128, std.time.ns_per_s), rl.reserve(1, -1));
    try std.testing.expectEqual(@as(i128, -1), rl.reserve(1, 10 * std.time.ns_per_ms));
}

test "bursty rate limiter allows a deficit and computes waits" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const rl = try failsafe.ratelimiter.Builder(i32)
        .initBursty(allocator, clock.clock(), 2, std.time.ns_per_s)
        .buildLimiter();
    defer allocator.destroy(rl);
    const expected = [_]i128{ 0, 0, 1, 1, 2, 2, 3 };
    for (expected) |seconds| {
        try std.testing.expectEqual(seconds * std.time.ns_per_s, rl.reserve(1, -1));
    }
}

test "rate limiter policy rejects an execution when exceeded" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    const policy = try failsafe.ratelimiter.Builder(i32)
        .initBursty(allocator, clock.clock(), 1, std.time.ns_per_s)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const okay = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(1, okay.ok);
    const blocked = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 2 };
        }
    }.fn_, .{});
    try expectFailure(blocked, failsafe.ratelimiter.ErrExceeded);
}

test "budget rate tracks retries against executions" {
    const budget = try failsafe.budget.Builder.init().withMinConcurrency(1).withMaxRate(0.4).build(std.testing.allocator);
    defer std.testing.allocator.destroy(budget);
    budget.recordExecution(); // primary
    try std.testing.expect(budget.tryAcquirePermit());
    try std.testing.expectEqual(0.5, budget.rate());
    try std.testing.expect(!budget.tryAcquirePermit());
    budget.releasePermit();
}

// ------------------------------------------------------- regression pins

/// Shared by the async-seed test: records each `OnRetryScheduled` delay in an
/// atomic slot, because two in-flight executions interleave their events.
const JitterCtx = struct {
    index: std.atomic.Value(usize) = .init(0),
    delays: [2]i128 = .{ 0, 0 },

    fn onScheduled(ctx: *anyopaque, event: retry.RetryScheduledEvent(i32)) void {
        const self: *JitterCtx = @ptrCast(@alignCast(ctx));
        const slot = self.index.fetchAdd(1, .monotonic);
        if (slot < self.delays.len) self.delays[slot] = event.delay;
    }
};

fn failAlways() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
}

test "compose frees superseded policy lists" {
    var clock = failsafe.ManualClock{};
    const runtime = manualRuntime(&clock, 1);
    const retry_policy = try retry.Builder(i32).init(std.testing.allocator).build();
    defer retry_policy.deinit(std.testing.allocator);
    const breaker_policy = try breaker.Builder(i32).init(std.testing.allocator, clock.clock()).build();
    defer breaker_policy.deinit(std.testing.allocator);

    var executor = failsafe.Executor(i32).init(runtime, &.{});
    executor = try executor.compose(retry_policy);
    executor = try executor.compose(breaker_policy);
    defer executor.deinit();

    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 7 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(7, outcome.ok);
}

test "concurrent async executions get distinct jitter seeds" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.ManualClock{};
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);

    var jctx = JitterCtx{};
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(1)
        .withDelay(std.time.ns_per_ms)
        .withJitter(std.time.ns_per_ms)
        .onRetryScheduled(@ptrCast(&jctx), JitterCtx.onScheduled)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);

    var results: [2]failsafe.ExecutionResult(i32) = undefined;
    results[0] = try executor.getAsync(failAlways, .{});
    results[1] = try executor.getAsync(failAlways, .{});
    _ = results[0].await();
    _ = results[1].await();

    try std.testing.expectEqual(2, jctx.index.load(.monotonic));
    // Identical seed copies would schedule identical delays.
    try std.testing.expect(jctx.delays[0] != jctx.delays[1]);
}

fn oomProbe(allocator: std.mem.Allocator, io: std.Io) anyerror!void {
    var clock = failsafe.ManualClock{};
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    const policy = try retry.Builder(i32).init(allocator)
        .withMaxRetries(1)
        .withDelay(std.time.ns_per_ms)
        .withJitter(std.time.ns_per_ms)
        .build();
    defer policy.deinit(allocator);
    const policies = [_]failsafe.Policy(i32){policy};
    var executor = failsafe.Executor(i32).init(runtime, &policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    // Retries are exhausted, so the failure is the policy's ErrRetriesExceeded.
    try expectFailure(outcome, retry.ErrRetriesExceeded);
}

test "allocation failures surface as error.OutOfMemory, never a panic or leak" {
    // Runs the probe once to count allocations, then once more with each
    // allocation forced to fail. Every failure must reach the test as
    // error.OutOfMemory and free everything it allocated.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomProbe, .{
        std.Io.Threaded.global_single_threaded.io(),
    });
}

// ---------------------------------------------------------------- config

const TestEnv = std.StringHashMap([]const u8);

fn mapEnv(map: *TestEnv) failsafe.config.EnvSource {
    return failsafe.config.mapEnvSource(map);
}

test "config builds a retry policy from json" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    const json =
        \\[
        \\  {"type": "retry", "max_retries": 1, "delay_ms": 10}
        \\]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, null);
    defer loaded.deinit();
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    // One retry is configured, so the chain ends with RetriesExceeded.
    try expectFailure(outcome, retry.ErrRetriesExceeded);
}

test "config applies environment overrides" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    var env_map = TestEnv.init(allocator);
    defer env_map.deinit();
    try env_map.put("FAILSAFE_RETRY_RETURN_LAST_FAILURE", "true");
    const json =
        \\[
        \\  {"type": "retry", "max_retries": 5}
        \\]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, mapEnv(&env_map));
    defer loaded.deinit();
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    // The override returns the last failure instead of RetriesExceeded.
    try expectFailure(outcome, error.Boom);
}

test "config builds a fallback with an error code" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    const json =
        \\[{"type": "fallback", "error_code": "BudgetExceeded"}]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, null);
    defer loaded.deinit();
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    // The fallback replaces the failure with the configured code.
    try expectFailure(outcome, failsafe.budget.ErrExceeded);
}

test "config builds a fallback with a value" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    const runtime = manualRuntime(&clock, 1);
    const json =
        \\[{"type": "fallback", "value": 42}]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, null);
    defer loaded.deinit();
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .fail = .{ .code = error.Boom } };
        }
    }.fn_, .{});
    // The fallback replaces the failure with the configured value.
    try std.testing.expectEqual(@as(i32, 42), outcome.ok);
}

test "config builds a timeout policy from json" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const json =
        \\[{"type": "timeout", "time_limit_ms": 5000}]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, null);
    defer loaded.deinit();
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 7 };
        }
    }.fn_, .{});
    try std.testing.expectEqual(@as(i32, 7), outcome.ok);
}

test "config builds a core policy chain from json" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var clock = failsafe.RealClock{ .io = io };
    const json =
        \\[
        \\  {"type": "bulkhead", "max_concurrency": 2},
        \\  {"type": "ratelimiter", "mode": "smooth", "max_executions": 10, "period_ms": 1000},
        \\  {"type": "circuitbreaker", "failure_rate": 0.5, "failure_rate_execution_threshold": 5, "failure_rate_period_ms": 60000, "delay_ms": 1000},
        \\  {"type": "hedge", "max_hedges": 1, "delay_ms": 1000000000},
        \\  {"type": "fallback", "value": 7}
        \\]
    ;
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, null);
    defer loaded.deinit();
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 1);
    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    const outcome = try executor.get(struct {
        fn fn_() failsafe.Outcome(i32) {
            return .{ .ok = 1 };
        }
    }.fn_, .{});
    // A succeeding call passes through every policy untouched.
    try std.testing.expectEqual(@as(i32, 1), outcome.ok);
}

test "config rejects unknown policy types" {
    var clock = failsafe.ManualClock{};
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnknownPolicyType, failsafe.config.load(i32, allocator, clock.clock(), "[{\"type\": \"nope\"}]", null));
}
