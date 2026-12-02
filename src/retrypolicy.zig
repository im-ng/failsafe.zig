//! Retry policy: re-runs a failing operation with backoff, jitter, and abort conditions.
//! A retry can be bounded by a maximum retry count, a total duration, a custom delay
//! function, or a shared `Budget`. Listeners fire on abort, schedule, attempt, and
//! exhaustion.

const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const zero = @import("failure.zig").zero;
const Execution = @import("execution.zig").Execution;
const Runtime = @import("runtime.zig").Runtime;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;
const budget_mod = @import("budget.zig");
const Budget = budget_mod.Budget;

/// Error returned when retries are exhausted and the last failure is not returned.
pub const ErrRetriesExceeded = error.RetriesExceeded;
/// Opaque tag identifying `ExceededInfo` in a `Failure.detail`.
pub const ExceededTag = struct {};

/// Carries the final value and failure when retries are exceeded.
pub fn ExceededInfo(comptime T: type) type {
    return struct { value: T, failure: ?Failure };
}

/// Type-erased delay function returning the next backoff in nanoseconds.
pub fn DelayFn(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, *Execution(T)) i128,
    };
}

/// Event delivered to retry listeners; exposes the current execution.
pub fn RetryEvent(comptime T: type) type {
    return struct { exec: *Execution(T) };
}

/// Event delivered before a retry sleeps; carries the computed delay.
pub fn RetryScheduledEvent(comptime T: type) type {
    return struct { exec: *Execution(T), delay: i128 };
}

/// Tunable retry parameters assembled by the `Builder`.
pub fn Config(comptime T: type) type {
    return struct {
        /// Decides which results count as failures.
        failure_policy: policy.FailurePolicy(T) = .{},
        /// Decides whether to stop retrying for a given result.
        abort_policy: policy.AbortPolicy(T) = .{},
        /// Maximum number of retries (negative or zero disables retries).
        max_retries: i64 = 2,
        /// Maximum total elapsed time before giving up, in nanoseconds.
        max_duration: i128 = 0,
        /// Fixed delay between attempts, in nanoseconds.
        delay: i128 = 0,
        /// Upper bound on computed backoff delay, in nanoseconds.
        max_delay: i128 = 0,
        /// Multiplier applied to the previous delay when backing off.
        delay_factor: f64 = 2,
        /// Lower bound for uniform random delays.
        delay_min: i128 = 0,
        /// Upper bound for uniform random delays.
        delay_max: i128 = 0,
        /// Custom delay function; overrides `delay`/`delay_min`/`delay_max`.
        delay_func: ?DelayFn(T) = null,
        /// Symmetric jitter added to/subtracted from the delay.
        jitter: i128 = 0,
        /// Fractional jitter scaled by the delay.
        jitter_factor: f64 = 0,
        /// If true, return the last failure instead of `ErrRetriesExceeded`.
        return_last_failure: bool = false,
        /// Optional budget limiting total retries/executions.
        budget: ?*Budget = null,
        /// Listener invoked when an attempt is aborted.
        on_abort: ?Listener(RetryEvent(T)) = null,
        /// Listener invoked when a retry is scheduled (with delay).
        on_retry_scheduled: ?Listener(RetryScheduledEvent(T)) = null,
        /// Listener invoked just before a retry attempt.
        on_retry: ?Listener(RetryEvent(T)) = null,
        /// Listener invoked when the retry budget is exhausted.
        on_retries_exceeded: ?Listener(RetryEvent(T)) = null,
    };
}

fn applyJitter(cfg: anytype, runtime: *Runtime, delay: i128) i128 {
    if (cfg.jitter != 0) {
        const r = runtime.random().float(f64);
        const value = @as(f64, @floatFromInt(delay)) + (1 - 2 * r) * @as(f64, @floatFromInt(cfg.jitter));
        return @intFromFloat(value);
    }
    if (cfg.jitter_factor != 0) {
        const r = runtime.random().float(f64);
        const value = @as(f64, @floatFromInt(delay)) * (1 + (1 - 2 * r) * cfg.jitter_factor);
        return @intFromFloat(value);
    }
    return delay;
}

fn retryLoop(comptime T: type, cfg: *const Config(T), inner: policy.Fn(T), exec: *Execution(T)) anyerror!common.PolicyResult(T) {
    const io = exec.shared.runtime.io;
    const allocator = exec.shared.allocator;
    var failed_attempts: u64 = 0;
    var retries_exceeded = false;
    var last_delay: i128 = 0;
    var is_retry = false;

    if (cfg.budget) |b| b.recordExecution();
    defer if (cfg.budget) |b| b.releaseExecution();

    while (true) {
        if (is_retry) {
            if (cfg.budget) |b| b.releasePermit();
        }
        var result = try inner.invoke(exec);
        if (exec.canceledResult(io)) |canceled| return canceled;
        if (retries_exceeded) return result;

        result = try policy.basePost(T, &cfg.failure_policy, exec, result);
        if (result.success) return result;

        failed_attempts += 1;
        const attempts_exceeded = cfg.max_retries >= 0 and failed_attempts > @as(u64, @intCast(cfg.max_retries));
        const duration_exceeded = cfg.max_duration != 0 and exec.elapsedTime() > cfg.max_duration;
        retries_exceeded = attempts_exceeded or duration_exceeded;
        const abortable = cfg.abort_policy.isAbortable(result.value, result.failure);
        const should_retry = !abortable and !retries_exceeded;
        const done = abortable or !should_retry;

        if (abortable) {
            if (cfg.on_abort) |listener| listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(allocator, result) });
        }
        if (retries_exceeded and !abortable) {
            if (cfg.on_retries_exceeded) |listener| listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(allocator, result) });
        }
        if (retries_exceeded and !cfg.return_last_failure) {
            const info = try allocator.create(ExceededInfo(T));
            info.* = .{ .value = result.value, .failure = result.failure };
            return .{
                .value = zero(T),
                .failure = .{ .code = ErrRetriesExceeded, .tag = &ExceededTag, .detail = info },
                .done = true,
            };
        }
        result = result.withDone(done, false);
        if (result.done) return result;

        if (exec.recordResult(io, result)) |canceled| return canceled;

        var delay: i128 = -1;
        if (cfg.delay_func) |df| delay = df.call(df.ctx, exec);
        if (delay == -1) {
            if (cfg.delay != 0) {
                if (last_delay != 0 and cfg.max_delay != 0) {
                    const value = @as(f64, @floatFromInt(last_delay)) * cfg.delay_factor;
                    last_delay = @intFromFloat(@min(value, @as(f64, @floatFromInt(cfg.max_delay))));
                } else {
                    last_delay = cfg.delay;
                }
                delay = last_delay;
            } else if (cfg.delay_min != 0 and cfg.delay_max != 0) {
                const r = exec.shared.runtime.random().float(f64);
                delay = @intFromFloat(r * @as(f64, @floatFromInt(cfg.delay_max - cfg.delay_min)) + @as(f64, @floatFromInt(cfg.delay_min)));
            } else {
                delay = 0;
            }
        }
        if (delay != 0) delay = applyJitter(cfg, &exec.shared.runtime.*, delay);
        if (cfg.max_duration != 0) {
            delay = @min(delay, cfg.max_duration - exec.elapsedTime());
            delay = @max(0, delay);
        }

        if (cfg.on_retry_scheduled) |listener| {
            listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(allocator, result), .delay = delay });
        }
        if (exec.sleepOrCancel(io, delay)) |canceled| return canceled;
        if (exec.initializeRetry(io)) |canceled| return canceled;

        if (cfg.budget) |b| {
            if (!b.tryAcquirePermit()) {
                b.onExceeded(.retry, exec.attempts());
                return common.failureResult(T, budget_mod.ErrExceeded);
            }
        }
        if (cfg.on_retry) |listener| listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(allocator, result) });
        is_retry = true;
    }
}

fn Impl(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx(T));
            state.* = .{ .impl = self, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            allocator.destroy(self);
        }
    };
}

fn ExecCtx(comptime T: type) type {
    return struct { impl: *Impl(T), allocator: std.mem.Allocator };
}

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx(T) = @ptrCast(@alignCast(ctx));
    const Chain = struct {
        impl: *Impl(T),
        inner: policy.Fn(T),

        fn call(c: *anyopaque, exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            const self: *@This() = @ptrCast(@alignCast(c));
            return retryLoop(T, &self.impl.config, self.inner, exec);
        }
    };
    const chain = try state.allocator.create(Chain);
    chain.* = .{ .impl = state.impl, .inner = inner };
    return .{ .ctx = chain, .call = Chain.call };
}

/// Returns the policy virtual table implementing retry behavior.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{
        .to_executor = Impl(T).toExecutor,
        .destroy = Impl(T).destroy,
    };
}

/// Fluent builder for retry policies.
pub fn Builder(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T) = .{},

        /// Creates a builder backed by `allocator`.
        pub fn init(allocator: std.mem.Allocator) Builder(T) {
            return .{ .allocator = allocator };
        }
        /// Sets the maximum number of retries.
        pub fn withMaxRetries(self: Builder(T), max: i64) Builder(T) {
            var copy = self;
            copy.config.max_retries = max;
            return copy;
        }
        /// Sets the maximum number of attempts (retries + 1).
        pub fn withMaxAttempts(self: Builder(T), attempts: i64) Builder(T) {
            return self.withMaxRetries(attempts - 1);
        }
        /// Sets the maximum total elapsed duration in nanoseconds.
        pub fn withMaxDuration(self: Builder(T), duration: i128) Builder(T) {
            var copy = self;
            copy.config.max_duration = duration;
            return copy;
        }
        /// Uses a fixed delay between attempts, in nanoseconds.
        pub fn withDelay(self: Builder(T), delay: i128) Builder(T) {
            var copy = self;
            copy.config.delay = delay;
            copy.config.delay_min = 0;
            copy.config.delay_max = 0;
            return copy;
        }
        /// Uses an exponentially growing backoff capped at `max_delay`.
        pub fn withBackoff(self: Builder(T), delay: i128, max_delay: i128) Builder(T) {
            var copy = self.withDelay(delay);
            copy.config.max_delay = max_delay;
            copy.config.delay_factor = 2;
            return copy;
        }
        /// Like `withBackoff` but with an explicit growth factor.
        pub fn withBackoffFactor(self: Builder(T), delay: i128, max_delay: i128, factor: f64) Builder(T) {
            var copy = self.withDelay(delay);
            copy.config.max_delay = max_delay;
            copy.config.delay_factor = factor;
            return copy;
        }
        /// Uses a uniformly random delay in `[min, max]` nanoseconds.
        pub fn withRandomDelay(self: Builder(T), min: i128, max: i128) Builder(T) {
            var copy = self;
            copy.config.delay_min = min;
            copy.config.delay_max = max;
            copy.config.delay = 0;
            copy.config.max_delay = 0;
            return copy;
        }
        /// Adds a fixed symmetric jitter of `jitter` nanoseconds.
        pub fn withJitter(self: Builder(T), jitter: i128) Builder(T) {
            var copy = self;
            copy.config.jitter = jitter;
            return copy;
        }
        /// Adds a fractional jitter scaled by the computed delay.
        pub fn withJitterFactor(self: Builder(T), factor: f64) Builder(T) {
            var copy = self;
            copy.config.jitter_factor = factor;
            return copy;
        }
        /// Uses a custom function to compute the delay before each retry.
        pub fn withDelayFunc(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, *Execution(T)) i128) Builder(T) {
            var copy = self;
            copy.config.delay_func = .{ .ctx = ctx, .call = call };
            return copy;
        }
        /// Returns the last failure instead of `ErrRetriesExceeded` on exhaustion.
        pub fn returnLastFailure(self: Builder(T)) Builder(T) {
            var copy = self;
            copy.config.return_last_failure = true;
            return copy;
        }
        /// Attaches a shared budget and aborts when it is exceeded.
        pub fn withBudget(self: Builder(T), budget: *Budget) Builder(T) {
            var copy = self;
            copy.config.budget = budget;
            copy.config.abort_policy = copy.config.abort_policy.abortOnErrors(&.{budget_mod.ErrExceeded});
            return copy;
        }
        /// Stops retrying when any of `codes` is encountered.
        pub fn abortOnErrors(self: Builder(T), codes: []const anyerror) Builder(T) {
            var copy = self;
            copy.config.abort_policy = copy.config.abort_policy.abortOnErrors(codes);
            return copy;
        }
        /// Stops retrying when `predicate(value, failure)` returns true.
        pub fn abortIf(self: Builder(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) Builder(T) {
            var copy = self;
            copy.config.abort_policy = copy.config.abort_policy.abortIf(ctx, predicate);
            return copy;
        }
        /// Treats the given error codes as failures to retry.
        pub fn handleErrors(self: Builder(T), codes: []const anyerror) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleErrors(codes);
            return copy;
        }
        /// Treats the given value as a failure to retry.
        pub fn handleResult(self: Builder(T), value: T) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleResult(value);
            return copy;
        }
        /// Treats a result as a failure when `predicate(value, failure)` is true.
        pub fn handleIf(self: Builder(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleIf(ctx, predicate);
            return copy;
        }
        /// Registers a listener invoked just before each retry attempt.
        pub fn onRetry(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, RetryEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_retry = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener invoked when a retry is scheduled.
        pub fn onRetryScheduled(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, RetryScheduledEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_retry_scheduled = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener invoked when retries are exhausted.
        pub fn onRetriesExceeded(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, RetryEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_retries_exceeded = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener invoked when an attempt is aborted.
        pub fn onAbort(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, RetryEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_abort = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured retry policy, allocating its inner state.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const allocator = self.allocator;
            const impl = try allocator.create(Impl(T));
            impl.* = .{ .allocator = allocator, .config = self.config };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
