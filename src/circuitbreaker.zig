//! Circuit breaker policy: blocks calls to a failing service and probes recovery.
//! Outcomes are tracked in a counting or timed window; an open breaker probes
//! with limited trial executions in the half-open state.
const std = @import("std");
const common = @import("common.zig");
const Execution = @import("execution.zig").Execution;
const Clock = @import("runtime.zig").Clock;
const ns_per_s = @import("runtime.zig").ns_per_s;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;

/// Error returned when the breaker is open and blocks a call.
pub const ErrOpen = error.CircuitBreakerOpen;

/// Breaker states: closed (normal), open (blocked), half_open (probing).
pub const State = enum { closed, open, half_open };

/// Snapshot of recorded outcomes and their success/failure rates.
pub const Metrics = struct {
    /// Total number of recorded executions.
    executions: u64,
    /// Number of failed executions.
    failures: u64,
    /// Number of successful executions.
    successes: u64,
    /// Failure ratio between 0 and 1, rounded to two decimals.
    failure_rate: f64,
    /// Success ratio between 0 and 1, rounded to two decimals.
    success_rate: f64,
};

/// Event emitted whenever the breaker transitions between states.
pub const StateChangedEvent = struct {
    /// State before the transition.
    old: State,
    /// State after the transition.
    new: State,
    /// Metrics snapshot captured at the transition.
    metrics: Metrics,
};

fn roundRate(value: f64) f64 {
    return @round(value * 100) / 100;
}

const Counts = struct {
    successes: u64 = 0,
    failures: u64 = 0,

    fn executions(self: Counts) u64 {
        return self.successes + self.failures;
    }
    fn failureRate(self: Counts) f64 {
        const count = self.executions();
        if (count == 0) return 0;
        return roundRate(@as(f64, @floatFromInt(self.failures)) / @as(f64, @floatFromInt(count)));
    }
    fn successRate(self: Counts) f64 {
        const count = self.executions();
        if (count == 0) return 0;
        return roundRate(@as(f64, @floatFromInt(self.successes)) / @as(f64, @floatFromInt(count)));
    }
    fn reset(self: *Counts) void {
        self.* = .{};
    }
};

/// Circular counting window, equivalent to Go's bitset-backed countingStats.
const CountingStats = struct {
    allocator: std.mem.Allocator,
    results: []bool,
    head: usize = 0,
    filled: usize = 0,
    counts: Counts = .{},

    fn init(allocator: std.mem.Allocator, capacity: usize) anyerror!CountingStats {
        const results = try allocator.alloc(bool, @max(1, capacity));
        @memset(results, false);
        return .{ .allocator = allocator, .results = results };
    }
    fn deinit(self: *CountingStats) void {
        self.allocator.free(self.results);
    }
    fn reset(self: *CountingStats) void {
        @memset(self.results, false);
        self.head = 0;
        self.filled = 0;
        self.counts.reset();
    }
    fn record(self: *CountingStats, success: bool) void {
        if (self.filled == self.results.len) {
            if (self.results[self.head]) {
                self.counts.successes -= 1;
            } else {
                self.counts.failures -= 1;
            }
        } else {
            self.filled += 1;
        }
        self.results[self.head] = success;
        self.head = (self.head + 1) % self.results.len;
        if (success) self.counts.successes += 1 else self.counts.failures += 1;
    }
};

/// Ten-bucket sliding window over a configured period.
const TimedStats = struct {
    allocator: std.mem.Allocator,
    buckets: []Counts,
    bucket_ns: i128,
    head_index: usize = 0,
    head_time: i128,
    clock: Clock,

    fn init(allocator: std.mem.Allocator, period: i128, clock: Clock) anyerror!TimedStats {
        const buckets = try allocator.alloc(Counts, 10);
        for (buckets) |*bucket| bucket.* = .{};
        const bucket_ns = @max(1, @divTrunc(period, 10));
        const now = clock.now();
        return .{
            .allocator = allocator,
            .buckets = buckets,
            .bucket_ns = bucket_ns,
            .head_time = @divFloor(now, bucket_ns) * bucket_ns,
            .clock = clock,
        };
    }
    fn deinit(self: *TimedStats) void {
        self.allocator.free(self.buckets);
    }
    fn reset(self: *TimedStats) void {
        for (self.buckets) |*bucket| bucket.reset();
        self.head_index = 0;
        self.head_time = @divFloor(self.clock.now(), self.bucket_ns) * self.bucket_ns;
    }
    fn expire(self: *TimedStats) void {
        const now = self.clock.now();
        if (now < self.head_time) return;
        const steps = @min(self.buckets.len, @as(usize, @intCast(@divFloor(now - self.head_time, self.bucket_ns))));
        var index: usize = 0;
        while (index < steps) : (index += 1) {
            self.buckets[self.head_index].reset();
            self.head_index = (self.head_index + 1) % self.buckets.len;
            self.head_time += self.bucket_ns;
        }
    }
    fn record(self: *TimedStats, success: bool) void {
        self.expire();
        if (success) self.buckets[self.head_index].successes += 1 else self.buckets[self.head_index].failures += 1;
    }
    fn counts(self: *TimedStats) Counts {
        self.expire();
        var total = Counts{};
        for (self.buckets) |bucket| {
            total.successes += bucket.successes;
            total.failures += bucket.failures;
        }
        return total;
    }
};

const Stats = union(enum) {
    counting: CountingStats,
    timed: TimedStats,

    fn deinit(self: *Stats) void {
        switch (self.*) {
            .counting => |*s| s.deinit(),
            .timed => |*s| s.deinit(),
        }
    }
    fn reset(self: *Stats) void {
        switch (self.*) {
            .counting => |*s| s.reset(),
            .timed => |*s| s.reset(),
        }
    }
    fn record(self: *Stats, success: bool) void {
        switch (self.*) {
            .counting => |*s| s.record(success),
            .timed => |*s| s.record(success),
        }
    }
    fn counts(self: *Stats) Counts {
        return switch (self.*) {
            .counting => |*s| s.counts,
            .timed => |*s| s.counts(),
        };
    }
};

/// Callback that computes the open-state delay in nanoseconds.
pub const DelayFn = struct {
    /// Opaque user context passed to the callback.
    ctx: *anyopaque,
    /// Returns the delay in nanoseconds for the given context.
    call: *const fn (*anyopaque, ?*anyopaque) i128,
};

/// Configuration for the circuit breaker policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Classifies which errors count as failures.
        failure_policy: policy.FailurePolicy(T) = .{},
        /// Number of failures that opens the breaker.
        failure_threshold: u64 = 1,
        /// Size of the counting window used by failure thresholds.
        failure_threshold_capacity: u64 = 1,
        /// Minimum executions before a threshold can trigger.
        failure_execution_threshold: u64 = 0,
        /// Failure ratio that opens the breaker; 0 disables rate-based checks.
        failure_rate_threshold: f64 = 0,
        /// Window period in nanoseconds; 0 uses a counting window.
        failure_thresholding_period: i128 = 0,
        /// Successes in half-open needed to close the breaker.
        success_threshold: u64 = 1,
        /// Size of the half-open counting window.
        success_threshold_capacity: u64 = 0,
        /// Time in nanoseconds to remain open before probing.
        delay: i128 = 60 * ns_per_s,
        /// Lower bound for a randomized open delay.
        delay_min: i128 = 0,
        /// Upper bound for a randomized open delay.
        delay_max: i128 = 0,
        /// Absolute jitter in nanoseconds added to the delay.
        jitter: i128 = 0,
        /// Fractional jitter applied to the delay.
        jitter_factor: f64 = 0,
        /// Custom callback that computes the open-state delay.
        delay_func: ?DelayFn = null,
        /// Listener notified of any state transition.
        on_state_changed: ?Listener(StateChangedEvent) = null,
        /// Listener notified on transition to open.
        on_open: ?Listener(StateChangedEvent) = null,
        /// Listener notified on transition to half-open.
        on_half_open: ?Listener(StateChangedEvent) = null,
        /// Listener notified on transition to closed.
        on_close: ?Listener(StateChangedEvent) = null,
    };
}

/// Stateful circuit breaker tracking permits, outcomes, and state transitions.
pub fn CircuitBreaker(comptime T: type) type {
    return struct {
        /// Allocator for internal state.
        allocator: std.mem.Allocator,
        /// Active configuration.
        config: *Config(T),
        /// Guards concurrent access to breaker state.
        mu: std.Io.Mutex = .init,
        /// Clock used for timed windows and delays.
        clock: Clock,
        /// Current breaker state.
        state: State = .closed,
        /// Timestamp when the current state began.
        state_start: i128 = 0,
        /// Computed open-state delay in nanoseconds.
        delay_ns: i128 = 0,
        /// Outcome statistics while closed.
        stats_closed: Stats,
        /// Outcome statistics while half-open.
        stats_half: Stats,
        /// Whether half-open statistics are active.
        using_half: bool = false,
        /// Remaining trial permits in half-open.
        permitted: usize = 0,
        /// Metrics snapshot captured when the breaker opened.
        open_stats: ?Metrics = null,
        /// Frees the configuration when the breaker is destroyed.
        destroy_config: *const fn (*anyopaque, std.mem.Allocator) void,

        fn active(self: *CircuitBreaker(T)) *Stats {
            return if (self.using_half) &self.stats_half else &self.stats_closed;
        }

        fn metricsUnlocked(self: *CircuitBreaker(T)) Metrics {
            const source = if (self.open_stats != null and self.state == .open) null else self.active().counts();
            // While open, report the stats captured at open time.
            if (self.state == .open) {
                if (self.open_stats) |snapshot| return snapshot;
            }
            const counts = source orelse self.active().counts();
            return .{
                .executions = counts.executions(),
                .failures = counts.failures,
                .successes = counts.successes,
                .failure_rate = counts.failureRate(),
                .success_rate = counts.successRate(),
            };
        }

        fn computeDelay(self: *CircuitBreaker(T), rt: *@import("runtime.zig").Runtime) i128 {
            var delay: i128 = -1;
            if (self.configDelayFunc()) |df| delay = df.call(df.ctx, null);
            if (delay == -1) delay = self.configDelay();
            if (delay == -1) {
                if (self.configRandomDelay()) |range| {
                    const r = rt.random().float(f64);
                    delay = @intFromFloat(r * @as(f64, @floatFromInt(range[1] - range[0])) + @as(f64, @floatFromInt(range[0])));
                }
            }
            if (delay != 0) {
                const cfg = self.config;
                if (cfg.jitter != 0) {
                    const r = rt.random().float(f64);
                    delay += @intFromFloat((1 - 2 * r) * @as(f64, @floatFromInt(cfg.jitter)));
                } else if (cfg.jitter_factor != 0) {
                    const r = rt.random().float(f64);
                    delay = @intFromFloat(@as(f64, @floatFromInt(delay)) * (1 + (1 - 2 * r) * cfg.jitter_factor));
                }
            }
            return @max(0, delay);
        }

        fn configDelay(self: *CircuitBreaker(T)) i128 {
            return self.config.delay;
        }
        fn configDelayFunc(self: *CircuitBreaker(T)) ?DelayFn {
            return self.config.delay_func;
        }
        fn configRandomDelay(self: *CircuitBreaker(T)) ?[2]i128 {
            if (self.config.delay_min == 0 and self.config.delay_max == 0) return null;
            return .{ self.config.delay_min, self.config.delay_max };
        }

        fn transitionUnlocked(self: *CircuitBreaker(T), new_state: State, rt: *@import("runtime.zig").Runtime) ?StateChangedEvent {
            if (self.state == new_state) return null;
            const old = self.state;
            const snapshot = self.metricsUnlocked();
            switch (new_state) {
                .open => {
                    self.open_stats = snapshot;
                    self.state_start = self.clock.now();
                    self.delay_ns = self.computeDelay(rt);
                    self.using_half = false;
                },
                .half_open => {
                    self.stats_half.reset();
                    self.using_half = true;
                    self.permitted = @intCast(self.halfOpenCapacity());
                },
                .closed => {
                    self.stats_closed.reset();
                    self.using_half = false;
                    self.open_stats = null;
                },
            }
            self.state = new_state;
            return .{ .old = old, .new = new_state, .metrics = snapshot };
        }

        fn halfOpenCapacity(self: *CircuitBreaker(T)) u64 {
            const cfg = self.config;
            if (cfg.success_threshold_capacity != 0) return cfg.success_threshold_capacity;
            if (cfg.failure_execution_threshold != 0) return cfg.failure_execution_threshold;
            return cfg.failure_threshold_capacity;
        }

        fn fireTransition(self: *CircuitBreaker(T), event: StateChangedEvent) void {
            const cfg = self.config;
            if (cfg.on_state_changed) |listener| listener.call(listener.ctx, event);
            switch (event.new) {
                .open => if (cfg.on_open) |listener| listener.call(listener.ctx, event),
                .half_open => if (cfg.on_half_open) |listener| listener.call(listener.ctx, event),
                .closed => if (cfg.on_close) |listener| listener.call(listener.ctx, event),
            }
        }

        fn tryAcquirePermit(self: *CircuitBreaker(T), io: std.Io, rt: *@import("runtime.zig").Runtime) bool {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            switch (self.state) {
                .closed => return true,
                .half_open => {
                    if (self.permitted > 0) {
                        self.permitted -= 1;
                        return true;
                    }
                    return false;
                },
                .open => {
                    if (self.clock.now() - self.state_start < self.delay_ns) return false;
                    const event = self.transitionUnlocked(.half_open, rt);
                    if (event) |e| self.fireTransition(e);
                    if (self.permitted > 0) {
                        self.permitted -= 1;
                        return true;
                    }
                    return false;
                },
            }
        }

        fn record(self: *CircuitBreaker(T), io: std.Io, rt: *@import("runtime.zig").Runtime, success: bool) void {
            self.mu.lockUncancelable(io);
            const stats = self.active();
            stats.record(success);
            var event: ?StateChangedEvent = null;
            const cfg = self.config;
            switch (self.state) {
                .closed => {
                    const counts = stats.counts();
                    const executions_ok = cfg.failure_execution_threshold == 0 or counts.executions() >= cfg.failure_execution_threshold;
                    if (executions_ok) {
                        if ((cfg.failure_rate_threshold != 0 and counts.failureRate() >= cfg.failure_rate_threshold) or
                            (cfg.failure_rate_threshold == 0 and counts.failures >= cfg.failure_threshold))
                        {
                            event = self.transitionUnlocked(.open, rt);
                        }
                    }
                },
                .half_open => {
                    const counts = stats.counts();
                    var successes_exceeded = false;
                    var failures_exceeded = false;
                    if (cfg.success_threshold != 0) {
                        successes_exceeded = counts.successes >= cfg.success_threshold;
                        failures_exceeded = counts.failures > self.halfOpenCapacity() -| cfg.success_threshold;
                    } else if (cfg.failure_rate_threshold != 0) {
                        const executions_ok = counts.executions() >= cfg.failure_execution_threshold;
                        failures_exceeded = executions_ok and counts.failureRate() >= cfg.failure_rate_threshold;
                        successes_exceeded = executions_ok and counts.successRate() > 1 - cfg.failure_rate_threshold;
                    } else {
                        failures_exceeded = counts.failures >= cfg.failure_threshold;
                        successes_exceeded = counts.successes > cfg.failure_threshold_capacity -| cfg.failure_threshold;
                    }
                    if (successes_exceeded) {
                        event = self.transitionUnlocked(.closed, rt);
                    } else if (failures_exceeded) {
                        event = self.transitionUnlocked(.open, rt);
                    }
                    if (self.state == .half_open) self.permitted += 1;
                },
                .open => {},
            }
            self.mu.unlock(io);
            if (event) |e| self.fireTransition(e);
        }
    };
}

fn HooksFor(comptime T: type) type {
    return struct {
        cb: *CircuitBreaker(T),

        fn pre(ctx: *anyopaque, exec: *Execution(T)) anyerror!?common.PolicyResult(T) {
            const self: *HooksFor(T) = @ptrCast(@alignCast(ctx));
            const rt = exec.shared.runtime;
            if (!self.cb.tryAcquirePermit(rt.io, rt)) {
                return common.failureResult(T, ErrOpen);
            }
            return null;
        }

        fn post(ctx: *anyopaque, exec: *Execution(T), result: common.PolicyResult(T)) anyerror!common.PolicyResult(T) {
            const self: *HooksFor(T) = @ptrCast(@alignCast(ctx));
            const rt = exec.shared.runtime;
            const cb = self.cb;
            const cfg = cb.config;
            const classified = try policy.basePost(T, &cfg.failure_policy, exec, result);
            cb.record(rt.io, rt, classified.success);
            return classified;
        }
    };
}

fn BreakerCtx(comptime T: type) type {
    return struct {
        cb: *CircuitBreaker(T),
        allocator: std.mem.Allocator,
    };
}

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *BreakerCtx(T) = @ptrCast(@alignCast(ctx));
    const hooks = @import("policy.zig").Hooks(T){
        .pre = HooksFor(T).pre,
        .post = HooksFor(T).post,
    };
    const holder = try state.allocator.create(HooksFor(T));
    holder.* = .{ .cb = state.cb };
    return policy.baseApply(T, state.allocator, holder, hooks, inner);
}

fn Impl(comptime T: type) type {
    return struct {
        breaker: CircuitBreaker(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(BreakerCtx(T));
            state.* = .{ .cb = &self.breaker, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            self.breaker.stats_closed.deinit();
            self.breaker.stats_half.deinit();
            self.breaker.destroy_config(self.breaker.config, allocator);
            allocator.destroy(self);
        }
    };
}

fn destroyConfig(comptime T: type) *const fn (*anyopaque, std.mem.Allocator) void {
    const Wrapper = struct {
        fn f(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            allocator.destroy(@as(*Config(T), @ptrCast(@alignCast(ptr))));
        }
    };
    return Wrapper.f;
}

/// Returns the policy virtual table implementing circuit breaker behavior.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{
        .to_executor = Impl(T).toExecutor,
        .destroy = Impl(T).destroy,
    };
}

/// Builder for constructing circuit breaker policies.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator for policy state.
        allocator: std.mem.Allocator,
        /// Clock used for timing and delays.
        clock: Clock,
        /// Configuration being assembled.
        config: Config(T) = .{},

        /// Creates a builder with the given allocator and clock.
        pub fn init(allocator: std.mem.Allocator, clock: Clock) Builder(T) {
            return .{ .allocator = allocator, .clock = clock };
        }

        /// Sets the failure threshold and counting window capacity to the same value.
        pub fn withFailureThreshold(self: Builder(T), threshold: u64) Builder(T) {
            return self.withFailureThresholdRatio(threshold, threshold);
        }
        /// Sets the failure threshold and counting window capacity separately.
        pub fn withFailureThresholdRatio(self: Builder(T), threshold: u64, capacity: u64) Builder(T) {
            var copy = self;
            copy.config.failure_threshold = threshold;
            copy.config.failure_threshold_capacity = capacity;
            return copy;
        }
        /// Opens after `threshold` failures within `period` nanoseconds.
        pub fn withFailureThresholdPeriod(self: Builder(T), threshold: u64, period: i128) Builder(T) {
            var copy = self.withFailureThreshold(threshold);
            copy.config.failure_execution_threshold = threshold;
            copy.config.failure_thresholding_period = period;
            return copy;
        }
        /// Opens when the failure rate exceeds `rate` after `execution_threshold` executions in `period`.
        pub fn withFailureRateThreshold(self: Builder(T), rate: f64, execution_threshold: u64, period: i128) Builder(T) {
            var copy = self;
            copy.config.failure_rate_threshold = rate;
            copy.config.failure_execution_threshold = execution_threshold;
            copy.config.failure_thresholding_period = period;
            return copy;
        }
        /// Sets successes in half-open needed to close the breaker.
        pub fn withSuccessThreshold(self: Builder(T), threshold: u64) Builder(T) {
            var copy = self;
            copy.config.success_threshold = threshold;
            copy.config.success_threshold_capacity = threshold;
            return copy;
        }
        /// Sets a fixed open-state delay in nanoseconds.
        pub fn withDelay(self: Builder(T), delay: i128) Builder(T) {
            var copy = self;
            copy.config.delay = delay;
            copy.config.delay_min = 0;
            copy.config.delay_max = 0;
            return copy;
        }
        /// Sets a random open delay between `min` and `max` nanoseconds.
        pub fn withRandomDelay(self: Builder(T), min: i128, max: i128) Builder(T) {
            var copy = self;
            copy.config.delay_min = min;
            copy.config.delay_max = max;
            copy.config.delay = -1;
            return copy;
        }
        /// Adds up to `jitter` nanoseconds of random jitter to the delay.
        pub fn withJitter(self: Builder(T), jitter: i128) Builder(T) {
            var copy = self;
            copy.config.jitter = jitter;
            return copy;
        }
        /// Sets a custom callback that computes the open-state delay.
        pub fn withDelayFunc(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, ?*anyopaque) i128) Builder(T) {
            var copy = self;
            copy.config.delay_func = .{ .ctx = ctx, .call = call };
            return copy;
        }
        /// Treats the given error codes as failures.
        pub fn handleErrors(self: Builder(T), codes: []const anyerror) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleErrors(codes);
            return copy;
        }
        /// Registers a listener notified of any state transition.
        pub fn onStateChanged(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, StateChangedEvent) void) Builder(T) {
            var copy = self;
            copy.config.on_state_changed = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener notified on transition to open.
        pub fn onOpen(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, StateChangedEvent) void) Builder(T) {
            var copy = self;
            copy.config.on_open = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener notified on transition to closed.
        pub fn onClose(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, StateChangedEvent) void) Builder(T) {
            var copy = self;
            copy.config.on_close = .{ .ctx = ctx, .call = listener };
            return copy;
        }
        /// Registers a listener notified on transition to half-open.
        pub fn onHalfOpen(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, StateChangedEvent) void) Builder(T) {
            var copy = self;
            copy.config.on_half_open = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured circuit breaker policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const allocator = self.allocator;
            const config = try allocator.create(Config(T));
            config.* = self.config;
            const capacity: usize = @intCast(if (config.failure_execution_threshold != 0) config.failure_execution_threshold else config.failure_threshold_capacity);
            const closed_stats: Stats = if (config.failure_thresholding_period != 0)
                .{ .timed = try TimedStats.init(allocator, config.failure_thresholding_period, self.clock) }
            else
                .{ .counting = try CountingStats.init(allocator, capacity) };
            const half_capacity: usize = @intCast(self.halfCapacity(config));
            const impl = try allocator.create(Impl(T));
            impl.* = .{ .breaker = .{
                .allocator = allocator,
                .config = config,
                .clock = self.clock,
                .stats_closed = closed_stats,
                .stats_half = .{ .counting = try CountingStats.init(allocator, half_capacity) },
                .destroy_config = destroyConfig(T),
            } };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }

        fn halfCapacity(self: Builder(T), config: *const Config(T)) u64 {
            _ = self;
            if (config.success_threshold_capacity != 0) return config.success_threshold_capacity;
            if (config.failure_execution_threshold != 0) return config.failure_execution_threshold;
            return config.failure_threshold_capacity;
        }
    };
}
