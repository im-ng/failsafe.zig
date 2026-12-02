//! Adaptive throttling policy: rejects a share of traffic that grows with the
//! observed failure rate, optionally using priority levels to shed low-priority work.
const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Clock = @import("runtime.zig").Clock;
const Runtime = @import("runtime.zig").Runtime;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;
const ExecutionEvent = policy.ExecutionEvent;
const priority = @import("priority.zig");

/// Error code returned when the failure-rate rejection limit is exceeded.
pub const ErrExceeded = error.FailureRateExceeded;

const Buckets = struct {
    allocator: std.mem.Allocator,
    clock: Clock,
    successes: []u64,
    failures: []u64,
    bucket_ns: i128,
    head: usize = 0,
    head_time: i128,

    fn init(allocator: std.mem.Allocator, clock: Clock, period: i128) anyerror!Buckets {
        const successes = try allocator.alloc(u64, 10);
        const failures = try allocator.alloc(u64, 10);
        @memset(successes, 0);
        @memset(failures, 0);
        const bucket_ns = @max(1, @divTrunc(period, 10));
        const now = clock.now();
        return .{
            .allocator = allocator,
            .clock = clock,
            .successes = successes,
            .failures = failures,
            .bucket_ns = bucket_ns,
            .head_time = @divFloor(now, bucket_ns) * bucket_ns,
        };
    }

    fn deinit(self: *Buckets) void {
        self.allocator.free(self.successes);
        self.allocator.free(self.failures);
    }

    fn expire(self: *Buckets) void {
        const now = self.clock.now();
        if (now < self.head_time) return;
        const steps = @min(self.successes.len, @as(usize, @intCast(@divFloor(now - self.head_time, self.bucket_ns))));
        var index: usize = 0;
        while (index < steps) : (index += 1) {
            self.successes[self.head] = 0;
            self.failures[self.head] = 0;
            self.head = (self.head + 1) % self.successes.len;
            self.head_time += self.bucket_ns;
        }
    }

    fn record(self: *Buckets, success: bool) void {
        self.expire();
        if (success) {
            self.successes[self.head] += 1;
        } else {
            self.failures[self.head] += 1;
        }
    }

    fn counts(self: *Buckets) struct { executions: u64, successes: u64 } {
        self.expire();
        var total_successes: u64 = 0;
        var total_failures: u64 = 0;
        for (self.successes, self.failures) |s, f| {
            total_successes += s;
            total_failures += f;
        }
        return .{ .executions = total_successes + total_failures, .successes = total_successes };
    }
};

/// Callback computing the priority level of an execution.
pub fn LevelFn(comptime T: type) type {
    return struct {
        /// Opaque state passed to the callback.
        ctx: *anyopaque,
        /// Returns the priority level used for admission decisions.
        call: *const fn (*anyopaque, *Execution(T)) u16,
    };
}

/// Configuration for the adaptive throttler.
pub fn Config(comptime T: type) type {
    return struct {
        /// Clock used to age failure-rate buckets.
        clock: Clock,
        /// Optional prioritizer used to derive rejection thresholds from levels.
        prioritizer: ?*priority.Prioritizer = null,
        /// Optional callback computing an execution's priority level.
        level_fn: ?LevelFn(T) = null,
        /// Policy classifying results as failures.
        failure_policy: policy.FailurePolicy(T) = .{},
        /// Failure rate above which traffic starts being rejected.
        failure_rate_threshold: f64 = 0.1,
        /// Minimum number of executions before throttling begins.
        execution_threshold: u64 = 0,
        /// Sliding window in nanoseconds over which failures are counted.
        thresholding_period: i128 = 60 * std.time.ns_per_s,
        /// Upper bound on the fraction of traffic rejected.
        max_rejection_rate: f64 = 0.9,
        /// Listener called when an execution is rejected.
        on_exceeded: ?Listener(ExecutionEvent(T)) = null,
    };
}

/// SRE-style admission control: reject more traffic as the failure rate rises.
pub fn AdaptiveThrottler(comptime T: type) type {
    return struct {
        /// Allocator for the failure-rate buckets.
        allocator: std.mem.Allocator,
        /// Throttler configuration.
        config: Config(T),
        /// Guards the buckets and rejection rate.
        mu: std.Io.Mutex = .init,
        /// Sliding buckets of successes and failures.
        buckets: Buckets,
        /// Most recently computed fraction of traffic to reject.
        rejection_rate: f64 = 0,

        /// Creates a throttler with bucket storage allocated from `allocator`.
        pub fn init(allocator: std.mem.Allocator, config: Config(T)) anyerror!AdaptiveThrottler(T) {
            return .{
                .allocator = allocator,
                .config = config,
                .buckets = try Buckets.init(allocator, config.clock, config.thresholding_period),
            };
        }

        /// Frees the failure-rate buckets.
        pub fn deinit(self: *AdaptiveThrottler(T)) void {
            self.buckets.deinit();
        }

        /// Computes the rejection fraction implied by the current failure counts.
        pub fn computeRejectionRate(self: *AdaptiveThrottler(T)) f64 {
            const counts = self.buckets.counts();
            const success_threshold = 1 - self.config.failure_rate_threshold;
            const max_allowed: f64 = if (success_threshold == 0) 0 else @as(f64, @floatFromInt(counts.successes)) / success_threshold;
            const excess = @max(0.0, @as(f64, @floatFromInt(counts.executions)) - max_allowed);
            const rate = excess / (@as(f64, @floatFromInt(counts.executions)) + 1);
            return @min(rate, self.config.max_rejection_rate);
        }

        /// Refreshes and returns the current rejection fraction.
        pub fn rejectionRate(self: *AdaptiveThrottler(T)) f64 {
            self.mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mu.unlock(std.Io.Threaded.global_single_threaded.io());
            self.rejection_rate = self.computeRejectionRate();
            return self.rejection_rate;
        }

        /// Attempts admission at level zero; returns a failure when rejected.
        pub fn acquirePermit(self: *AdaptiveThrottler(T), rt: *Runtime) ?Failure {
            return self.acquirePermitWithLevel(rt, 0);
        }

        /// Attempts admission at `level`; returns `ErrExceeded` when rejected.
        pub fn acquirePermitWithLevel(self: *AdaptiveThrottler(T), rt: *Runtime, level: u16) ?Failure {
            if (self.config.prioritizer) |prioritizer| {
                const threshold = prioritizer.rejectionThreshold();
                if (level >= threshold or rt.random().float(f64) < 1 - self.config.max_rejection_rate) {
                    prioritizer.recordLevel(level);
                    return null;
                }
                return Failure.simple(ErrExceeded);
            }
            self.mu.lockUncancelable(rt.io);
            defer self.mu.unlock(rt.io);
            const counts = self.buckets.counts();
            if (counts.executions < self.config.execution_threshold) return null;
            self.rejection_rate = self.computeRejectionRate();
            if (self.rejection_rate == 0) return null;
            if (self.rejection_rate >= 1 or self.rejection_rate >= rt.random().float(f64)) {
                return Failure.simple(ErrExceeded);
            }
            return null;
        }

        /// Records one successful execution in the current bucket.
        pub fn recordSuccess(self: *AdaptiveThrottler(T), io: std.Io) void {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.buckets.record(true);
        }

        /// Records one failed execution in the current bucket.
        pub fn recordFailure(self: *AdaptiveThrottler(T), io: std.Io) void {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.buckets.record(false);
        }

        /// Classifies a result with the failure policy and records it.
        pub fn recordResult(self: *AdaptiveThrottler(T), io: std.Io, result: common.PolicyResult(T)) void {
            if (self.config.failure_policy.isFailure(result.value, result.failure)) {
                self.recordFailure(io);
            } else {
                self.recordSuccess(io);
            }
        }
    };
}

fn Hooks(comptime T: type) type {
    return struct {
        throttler: *AdaptiveThrottler(T),

        fn pre(ctx: *anyopaque, exec: *Execution(T)) anyerror!?common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            var level: u16 = 0;
            if (self.throttler.config.level_fn) |level_fn| {
                level = level_fn.call(level_fn.ctx, exec);
            }
            if (self.throttler.acquirePermitWithLevel(exec.shared.runtime, level)) |err| {
                if (err.is(ErrExceeded)) {
                    if (self.throttler.config.on_exceeded) |listener| {
                        listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(exec.shared.allocator, common.failureResult(T, ErrExceeded)) });
                    }
                }
                return common.failureResult(T, err.code);
            }
            return null;
        }

        fn post(ctx: *anyopaque, exec: *Execution(T), result: common.PolicyResult(T)) anyerror!common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            const cfg = &self.throttler.config;
            const classified = try policy.basePost(T, &cfg.failure_policy, exec, result);
            self.throttler.recordResult(exec.shared.runtime.io, classified);
            return classified;
        }
    };
}

const ExecCtx = struct {
    throttler: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const throttler: *AdaptiveThrottler(T) = @ptrCast(@alignCast(state.throttler));
    const holder = try state.allocator.create(Hooks(T));
    holder.* = .{ .throttler = throttler };
    return policy.baseApply(T, state.allocator, holder, .{
        .pre = Hooks(T).pre,
        .post = Hooks(T).post,
    }, inner);
}

fn Impl(comptime T: type) type {
    return struct {
        throttler: AdaptiveThrottler(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx);
            state.* = .{ .throttler = &self.throttler, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            self.throttler.deinit();
            allocator.destroy(self);
        }
    };
}

/// Returns the policy vtable used to build adaptive throttler executors.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Fluent builder for an adaptive throttler.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator for the throttler and its buckets.
        allocator: std.mem.Allocator,
        /// Configuration being assembled.
        config: Config(T),

        /// Creates a builder using `allocator` and `clock`.
        pub fn init(allocator: std.mem.Allocator, clock: Clock) Builder(T) {
            return .{ .allocator = allocator, .config = .{ .clock = clock } };
        }

        /// Sets the failure rate threshold, minimum sample count, and window in nanoseconds.
        pub fn withFailureRateThreshold(self: Builder(T), rate: f64, execution_threshold: u64, period: i128) Builder(T) {
            var copy = self;
            copy.config.failure_rate_threshold = rate;
            copy.config.execution_threshold = execution_threshold;
            copy.config.thresholding_period = period;
            return copy;
        }

        /// Caps the fraction of traffic that may be rejected.
        pub fn withMaxRejectionRate(self: Builder(T), rate: f64) Builder(T) {
            var copy = self;
            copy.config.max_rejection_rate = rate;
            return copy;
        }

        /// Treats the listed error codes as failures.
        pub fn handleErrors(self: Builder(T), codes: []const anyerror) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleErrors(codes);
            return copy;
        }

        /// Uses `prioritizer` to derive rejection thresholds from priority levels.
        pub fn withPrioritizer(self: Builder(T), prioritizer: *priority.Prioritizer) Builder(T) {
            var copy = self;
            copy.config.prioritizer = prioritizer;
            return copy;
        }

        /// Sets a callback computing an execution's priority level.
        pub fn withLevelFn(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, *Execution(T)) u16) Builder(T) {
            var copy = self;
            copy.config.level_fn = .{ .ctx = ctx, .call = call };
            return copy;
        }

        /// Registers a listener called when an execution is rejected.
        pub fn onRateLimitExceeded(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_exceeded = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured adaptive throttler policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .throttler = try AdaptiveThrottler(T).init(self.allocator, self.config) };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }

        /// Standalone handle for direct permit management.
        pub fn buildThrottler(self: Builder(T)) anyerror!*AdaptiveThrottler(T) {
            const throttler = try self.allocator.create(AdaptiveThrottler(T));
            throttler.* = try AdaptiveThrottler(T).init(self.allocator, self.config);
            return throttler;
        }
    };
}
