//! Adaptive concurrency limiter: adjusts the number of in-flight permits from
//! observed RTTs and throughput correlations, with optional waiting and priority levels.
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

pub const ErrExceeded = error.LimitExceeded;
pub const ErrWaitExceeded = error.WaitExceeded;

const MovingAverage = struct {
    age: f64,
    warmup: u32,
    value: f64 = 0,
    count: u32 = 0,

    fn init(age: u32, warmup: u32) MovingAverage {
        return .{ .age = @floatFromInt(age), .warmup = warmup };
    }

    fn add(self: *MovingAverage, sample: f64) f64 {
        self.count += 1;
        if (self.count <= self.warmup) {
            self.value += (sample - self.value) / @as(f64, @floatFromInt(self.count));
        } else {
            const factor = 2 / (self.age + 1);
            self.value += (sample - self.value) * factor;
        }
        return self.value;
    }
};

const MovingMedian = struct {
    allocator: std.mem.Allocator,
    samples: []f64,
    head: usize = 0,
    count: usize = 0,

    fn init(allocator: std.mem.Allocator, size: usize) anyerror!MovingMedian {
        const samples = try allocator.alloc(f64, @max(1, size));
        @memset(samples, 0);
        return .{ .allocator = allocator, .samples = samples };
    }

    fn deinit(self: *MovingMedian) void {
        self.allocator.free(self.samples);
    }

    fn add(self: *MovingMedian, sample: f64) anyerror!f64 {
        self.samples[self.head] = sample;
        self.head = (self.head + 1) % self.samples.len;
        if (self.count < self.samples.len) self.count += 1;
        if (self.count < self.samples.len - 1) return sample;
        const copy = try self.allocator.alloc(f64, self.count);
        defer self.allocator.free(copy);
        @memcpy(copy, self.samples[0..self.count]);
        std.mem.sort(f64, copy, {}, comptime std.sort.asc(f64));
        return copy[copy.len / 2];
    }
};

/// Bounded sample of recent values. Stands in for upstream's t-digest.
const QuantileSample = struct {
    allocator: std.mem.Allocator,
    samples: []i128,
    head: usize = 0,
    count: usize = 0,
    min_value: i128 = std.math.maxInt(i128),
    max_inflight: u64 = 0,

    fn init(allocator: std.mem.Allocator, capacity: usize) anyerror!QuantileSample {
        const samples = try allocator.alloc(i128, @max(1, capacity));
        @memset(samples, 0);
        return .{ .allocator = allocator, .samples = samples };
    }

    fn deinit(self: *QuantileSample) void {
        self.allocator.free(self.samples);
    }

    fn add(self: *QuantileSample, value: i128, inflight: u64) void {
        self.samples[self.head] = value;
        self.head = (self.head + 1) % self.samples.len;
        if (self.count < self.samples.len) self.count += 1;
        self.min_value = @min(self.min_value, value);
        self.max_inflight = @max(self.max_inflight, inflight);
    }

    fn quantile(self: *QuantileSample, q: f64) anyerror!f64 {
        const copy = try self.allocator.alloc(i128, self.count);
        defer self.allocator.free(copy);
        @memcpy(copy, self.samples[0..self.count]);
        std.mem.sort(i128, copy, {}, comptime std.sort.asc(i128));
        const index = @min(copy.len - 1, @as(usize, @intFromFloat(q * @as(f64, @floatFromInt(copy.len - 1)))));
        return @floatFromInt(copy[index]);
    }

    fn reset(self: *QuantileSample) void {
        self.count = 0;
        self.head = 0;
        self.min_value = std.math.maxInt(i128);
        self.max_inflight = 0;
    }
};

const Correlation = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    xs: []f64,
    ys: []f64,
    count: usize = 0,
    head: usize = 0,

    fn init(allocator: std.mem.Allocator, capacity: usize) anyerror!Correlation {
        const xs = try allocator.alloc(f64, capacity);
        const ys = try allocator.alloc(f64, capacity);
        @memset(xs, 0);
        @memset(ys, 0);
        return .{ .allocator = allocator, .capacity = capacity, .xs = xs, .ys = ys };
    }

    fn deinit(self: *Correlation) void {
        self.allocator.free(self.xs);
        self.allocator.free(self.ys);
    }

    fn add(self: *Correlation, x: f64, y: f64) f64 {
        if (self.count == self.capacity) {
            _ = self.xs[self.head];
            _ = self.ys[self.head];
            self.head = (self.head + 1) % self.capacity;
        } else {
            self.count += 1;
        }
        self.xs[self.head] = x;
        self.ys[self.head] = y;
        self.head = (self.head + 1) % self.capacity;

        if (self.count < 4) return 0;
        var sum_x: f64 = 0;
        var sum_y: f64 = 0;
        var index: usize = 0;
        while (index < self.count) : (index += 1) {
            sum_x += self.xs[index];
            sum_y += self.ys[index];
        }
        const mean_x = sum_x / @as(f64, @floatFromInt(self.count));
        const mean_y = sum_y / @as(f64, @floatFromInt(self.count));
        var cov: f64 = 0;
        var var_x: f64 = 0;
        var var_y: f64 = 0;
        index = 0;
        while (index < self.count) : (index += 1) {
            const dx = self.xs[index] - mean_x;
            const dy = self.ys[index] - mean_y;
            cov += dx * dy;
            var_x += dx * dx;
            var_y += dy * dy;
        }
        if (var_x == 0 or var_y == 0) return 0;
        const cv = @sqrt(var_x / @as(f64, @floatFromInt(self.count))) / @abs(mean_x);
        if (cv < 0.01) return 0;
        return @max(-1.0, @min(1.0, cov / @sqrt(var_x * var_y)));
    }
};

fn log10Step(comptime_factor: comptime_int, limit: i64) i64 {
    if (limit < 100) return comptime_factor;
    if (limit < 1000) return 2 * comptime_factor;
    return comptime_factor * @as(i64, @intFromFloat(@log10(@as(f64, @floatFromInt(limit)))));
}

const Waiter = struct {
    granted: bool = false,
};

fn Semaphore(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        mu: std.Io.Mutex = .init,
        size: usize,
        used: usize = 0,
        queue: std.ArrayList(*Waiter) = .empty,

        fn init(allocator: std.mem.Allocator, size: usize) Semaphore(T) {
            return .{ .allocator = allocator, .size = size };
        }

        fn deinit(self: *Semaphore(T)) void {
            self.queue.deinit(self.allocator);
        }

        fn isFull(self: *Semaphore(T)) bool {
            return self.used >= self.size;
        }

        fn tryAcquire(self: *Semaphore(T), io: std.Io) bool {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.used < self.size and self.queue.items.len == 0) {
                self.used += 1;
                return true;
            }
            return false;
        }

        fn acquire(self: *Semaphore(T), exec: *Execution(T), max_wait: i128) anyerror!bool {
            const io = exec.shared.runtime.io;
            const clock = exec.shared.runtime.clock;
            const deadline: ?i128 = if (max_wait > 0) clock.now() + max_wait else if (max_wait == 0) clock.now() else null;

            self.mu.lockUncancelable(io);
            if (self.used < self.size and self.queue.items.len == 0) {
                self.used += 1;
                self.mu.unlock(io);
                return true;
            }
            if (deadline != null and clock.now() >= deadline.?) {
                self.mu.unlock(io);
                return false;
            }
            const waiter = try exec.shared.allocator.create(Waiter);
            waiter.* = .{};
            try self.queue.append(self.allocator, waiter);
            self.mu.unlock(io);

            while (true) {
                self.mu.lockUncancelable(io);
                const granted = waiter.granted;
                self.mu.unlock(io);
                if (granted) return true;
                if (exec.isCanceled()) {
                    self.mu.lockUncancelable(io);
                    self.removeWaiter(waiter);
                    self.mu.unlock(io);
                    return false;
                }
                const now = clock.now();
                if (deadline) |limit| {
                    if (now >= limit) {
                        self.mu.lockUncancelable(io);
                        self.removeWaiter(waiter);
                        self.mu.unlock(io);
                        return false;
                    }
                }
                exec.cancellation.wait(io, 1_000_000);
            }
        }

        fn removeWaiter(self: *Semaphore(T), waiter: *Waiter) void {
            for (self.queue.items, 0..) |item, index| {
                if (item == waiter) {
                    _ = self.queue.orderedRemove(index);
                    return;
                }
            }
        }

        fn release(self: *Semaphore(T), io: std.Io) void {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.queue.items.len > 0) {
                const waiter = self.queue.orderedRemove(0);
                waiter.granted = true;
            } else if (self.used > 0) {
                self.used -= 1;
            }
        }

        fn setSize(self: *Semaphore(T), io: std.Io, new_size: usize) void {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            self.size = new_size;
            while (self.used < self.size and self.queue.items.len > 0) {
                self.queue.orderedRemove(0).granted = true;
                self.used += 1;
            }
        }
    };
}

pub const LimitChangedEvent = struct { old: usize, new: usize };

pub fn LevelFn(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, *Execution(T)) u16,
    };
}

pub fn Config(comptime T: type) type {
    return struct {
        clock: Clock,
        prioritizer: ?*priority.Prioritizer = null,
        level_fn: ?LevelFn(T) = null,
        min_limit: usize = 1,
        max_limit: usize = 200,
        initial_limit: usize = 20,
        max_limit_factor: f64 = 5,
        max_limit_decay: f64 = 0,
        min_limit_factor: f64 = 1,
        recent_min_duration: i128 = std.time.ns_per_s,
        recent_max_duration: i128 = 30 * std.time.ns_per_s,
        recent_min_samples: usize = 50,
        recent_quantile: f64 = 0.9,
        baseline_age: u32 = 10,
        correlation_size: usize = 50,
        queueing_initial_factor: f64 = 0,
        queueing_max_factor: f64 = 0,
        max_wait: i128 = 0,
        failure_policy: policy.FailurePolicy(T) = .{},
        on_exceeded: ?Listener(ExecutionEvent(T)) = null,
        on_limit_changed: ?Listener(LimitChangedEvent) = null,
    };
}

pub fn Permit(comptime T: type) type {
    return struct {
        limiter: *AdaptiveLimiter(T),
        io: std.Io,
        start: i128,
        recorded: bool = false,

        pub fn record(self: *Permit(T)) anyerror!void {
            if (self.recorded) return;
            self.recorded = true;
            try self.limiter.finish(self.io, self.start, false);
        }

        pub fn drop(self: *Permit(T)) anyerror!void {
            if (self.recorded) return;
            self.recorded = true;
            try self.limiter.finish(self.io, self.start, true);
        }
    };
}

pub fn AdaptiveLimiter(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T),
        mu: std.Io.Mutex = .init,
        semaphore: Semaphore(T),
        recent: QuantileSample,
        median: MovingMedian,
        smoothed: MovingAverage,
        baseline: MovingAverage,
        throughput_corr: Correlation,
        rtt_corr: Correlation,
        limit: f64,
        next_update: i128,

        pub fn init(allocator: std.mem.Allocator, config: Config(T)) anyerror!AdaptiveLimiter(T) {
            const now = config.clock.now();
            return .{
                .allocator = allocator,
                .config = config,
                .semaphore = Semaphore(T).init(allocator, config.initial_limit),
                .recent = try QuantileSample.init(allocator, @max(config.recent_min_samples, 1000)),
                .median = try MovingMedian.init(allocator, 5),
                .smoothed = MovingAverage.init(5, 10),
                .baseline = MovingAverage.init(config.baseline_age, 10),
                .throughput_corr = try Correlation.init(allocator, config.correlation_size),
                .rtt_corr = try Correlation.init(allocator, config.correlation_size),
                .limit = @floatFromInt(config.initial_limit),
                .next_update = now,
            };
        }

        pub fn deinit(self: *AdaptiveLimiter(T)) void {
            self.semaphore.deinit();
            self.recent.deinit();
            self.median.deinit();
            self.throughput_corr.deinit();
            self.rtt_corr.deinit();
        }

        pub fn limitValue(self: *AdaptiveLimiter(T)) usize {
            self.mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mu.unlock(std.Io.Threaded.global_single_threaded.io());
            return self.semaphore.size;
        }

        pub fn inflight(self: *AdaptiveLimiter(T)) usize {
            self.mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mu.unlock(std.Io.Threaded.global_single_threaded.io());
            return self.semaphore.used;
        }

        fn computeMaxLimit(self: *AdaptiveLimiter(T), inflight_value: usize) f64 {
            var factor = self.config.max_limit_factor;
            if (self.config.max_limit_decay > 0 and inflight_value > 0) {
                factor -= self.config.max_limit_decay * @log10(@as(f64, @floatFromInt(inflight_value)));
                factor = @max(factor, self.config.min_limit_factor);
            }
            return @as(f64, @floatFromInt(inflight_value)) * factor;
        }

        fn updateLimit(self: *AdaptiveLimiter(T), io: std.Io, recent_rtt: f64, max_inflight: usize) void {
            const baseline = self.baseline.add(recent_rtt);
            const gradient = baseline / recent_rtt;
            const queue_size = @ceil(self.limit * (1 - gradient));
            const throughput = @as(f64, @floatFromInt(max_inflight)) / (recent_rtt / 1e9);
            const throughput_corr = self.throughput_corr.add(@floatFromInt(max_inflight), throughput);
            const rtt_corr = self.rtt_corr.add(@floatFromInt(max_inflight), recent_rtt);
            const overloaded = self.semaphore.isFull();

            const alpha: f64 = @floatFromInt(log10Step(3, @intFromFloat(self.limit)));
            const beta: f64 = @floatFromInt(log10Step(6, @intFromFloat(self.limit)));
            var new_limit = self.limit;
            if (queue_size > beta) {
                new_limit -= @floatFromInt(log10Step(1, @intFromFloat(self.limit)));
            } else if (overloaded and throughput_corr < 0) {
                new_limit -= @floatFromInt(log10Step(1, @intFromFloat(self.limit)));
            } else if (overloaded and throughput_corr < 0.3 and rtt_corr > 0.5) {
                new_limit -= @floatFromInt(log10Step(1, @intFromFloat(self.limit)));
            } else if (overloaded and rtt_corr > 0.5) {
                new_limit -= @floatFromInt(log10Step(1, @intFromFloat(self.limit)));
            } else if (queue_size < alpha) {
                new_limit += @floatFromInt(log10Step(1, @intFromFloat(self.limit)));
            }

            const max_limit = @min(self.computeMaxLimit(max_inflight), @as(f64, @floatFromInt(self.config.max_limit)));
            if (new_limit > max_limit) new_limit = max_limit;
            if (new_limit < @as(f64, @floatFromInt(self.config.min_limit))) new_limit = @floatFromInt(self.config.min_limit);

            const old = self.semaphore.size;
            self.limit = new_limit;
            const new_size: usize = @intFromFloat(new_limit);
            self.semaphore.setSize(io, new_size);
            if (old != new_size) {
                if (self.config.on_limit_changed) |listener| {
                    listener.call(listener.ctx, .{ .old = old, .new = new_size });
                }
            }
        }

        /// Tests and manual integrations can feed an RTT sample directly.
        pub fn recordSample(self: *AdaptiveLimiter(T), io: std.Io, rtt: i128, inflight_count: u64) anyerror!void {
            try self.finishWithInflight(io, self.config.clock.now() - rtt, false, inflight_count);
        }

        fn finish(self: *AdaptiveLimiter(T), io: std.Io, start: i128, dropped: bool) anyerror!void {
            try self.finishWithInflight(io, start, dropped, @intCast(self.semaphore.used));
        }

        fn finishWithInflight(self: *AdaptiveLimiter(T), io: std.Io, start: i128, dropped: bool, inflight_count: u64) anyerror!void {
            const now = self.config.clock.now();
            const rtt = now - start;
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (!dropped) self.recent.add(rtt, inflight_count);

            if (now > self.next_update and self.recent.count >= self.config.recent_min_samples) {
                const quantile = try self.recent.quantile(self.config.recent_quantile);
                const filtered = try self.median.add(quantile);
                const smoothed = self.smoothed.add(filtered);
                const max_inflight = self.recent.max_inflight;
                self.updateLimit(io, smoothed, max_inflight);
                const min_window = @max(self.recent.min_value * 2, self.config.recent_min_duration);
                self.next_update = now + @min(min_window, self.config.recent_max_duration);
                self.recent.reset();
            }
            self.semaphore.release(io);
        }

        fn canAcquire(self: *AdaptiveLimiter(T), io: std.Io, level: u16) bool {
            if (self.config.prioritizer) |prioritizer| {
                if (level < prioritizer.rejectionThreshold()) return false;
                prioritizer.recordLevel(level);
            }
            if (self.config.queueing_initial_factor == 0) return true;
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (!self.semaphore.isFull()) return true;
            const threshold = @as(usize, @intFromFloat(@as(f64, @floatFromInt(self.semaphore.size)) * self.config.queueing_initial_factor));
            if (self.semaphore.queue.items.len < threshold) return true;
            return false;
        }

        /// Fills `out` with a permit. The caller records or drops it after the attempt.
        pub fn acquirePermitInto(self: *AdaptiveLimiter(T), exec: *Execution(T), out: *Permit(T)) anyerror!?Failure {
            return self.acquirePermitIntoWithLevel(exec, out, 0);
        }

        pub fn acquirePermitIntoWithLevel(self: *AdaptiveLimiter(T), exec: *Execution(T), out: *Permit(T), level: u16) anyerror!?Failure {
            const io = exec.shared.runtime.io;
            if (!self.canAcquire(io, level)) return Failure.simple(ErrExceeded);
            if (self.config.max_wait == -1) {
                if (!try self.semaphore.acquire(exec, -1)) {
                    if (exec.isCanceled()) return (exec.canceledResult(io) orelse common.failureResult(T, error.ExecutionCanceled)).failure;
                }
            } else if (!try self.semaphore.acquire(exec, self.config.max_wait)) {
                if (exec.isCanceled()) return (exec.canceledResult(io) orelse common.failureResult(T, error.ExecutionCanceled)).failure;
                return Failure.simple(ErrExceeded);
            }
            out.* = .{ .limiter = self, .io = io, .start = self.config.clock.now() };
            return null;
        }
    };
}

const ExecCtx = struct {
    limiter: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const limiter: *AdaptiveLimiter(T) = @ptrCast(@alignCast(state.limiter));
    const Chain = struct {
        limiter: *AdaptiveLimiter(T),
        inner: policy.Fn(T),

        fn call(c: *anyopaque, exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            const self: *@This() = @ptrCast(@alignCast(c));
            var level: u16 = 0;
            if (self.limiter.config.level_fn) |level_fn| {
                level = level_fn.call(level_fn.ctx, exec);
            }
            var permit: Permit(T) = undefined;
            if (try self.limiter.acquirePermitIntoWithLevel(exec, &permit, level)) |err| {
                if (err.is(ErrExceeded)) {
                    if (self.limiter.config.on_exceeded) |listener| {
                        listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(exec.shared.allocator, common.failureResult(T, ErrExceeded)) });
                    }
                }
                return common.failureResult(T, err.code);
            }
            const result = try self.inner.invoke(exec);
            if (exec.isCanceled()) {
                try permit.drop();
            } else {
                try permit.record();
            }
            return try policy.basePost(T, &self.limiter.config.failure_policy, exec, result);
        }
    };
    const chain = try state.allocator.create(Chain);
    chain.* = .{ .limiter = limiter, .inner = inner };
    return .{ .ctx = chain, .call = Chain.call };
}

fn Impl(comptime T: type) type {
    return struct {
        limiter: AdaptiveLimiter(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx);
            state.* = .{ .limiter = &self.limiter, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            self.limiter.deinit();
            allocator.destroy(self);
        }
    };
}

pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

pub fn Builder(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T),

        pub fn init(allocator: std.mem.Allocator, clock: Clock) Builder(T) {
            return .{ .allocator = allocator, .config = .{ .clock = clock } };
        }

        pub fn withLimits(self: Builder(T), min: usize, max: usize, initial: usize) Builder(T) {
            var copy = self;
            copy.config.min_limit = min;
            copy.config.max_limit = max;
            copy.config.initial_limit = initial;
            return copy;
        }

        pub fn withMaxLimitFactor(self: Builder(T), factor: f64) Builder(T) {
            var copy = self;
            copy.config.max_limit_factor = factor;
            return copy;
        }

        pub fn withRecentWindow(self: Builder(T), min_duration: i128, max_duration: i128, min_samples: usize) Builder(T) {
            var copy = self;
            copy.config.recent_min_duration = min_duration;
            copy.config.recent_max_duration = max_duration;
            copy.config.recent_min_samples = min_samples;
            return copy;
        }

        pub fn withQueueing(self: Builder(T), initial: f64, max: f64) Builder(T) {
            var copy = self;
            copy.config.queueing_initial_factor = initial;
            copy.config.queueing_max_factor = max;
            return copy;
        }

        pub fn withMaxWaitTime(self: Builder(T), max_wait: i128) Builder(T) {
            var copy = self;
            copy.config.max_wait = max_wait;
            return copy;
        }

        pub fn withPrioritizer(self: Builder(T), prioritizer: *priority.Prioritizer) Builder(T) {
            var copy = self;
            copy.config.prioritizer = prioritizer;
            return copy;
        }

        pub fn withLevelFn(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, *Execution(T)) u16) Builder(T) {
            var copy = self;
            copy.config.level_fn = .{ .ctx = ctx, .call = call };
            return copy;
        }

        pub fn onLimitChanged(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, LimitChangedEvent) void) Builder(T) {
            var copy = self;
            copy.config.on_limit_changed = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .limiter = try AdaptiveLimiter(T).init(self.allocator, self.config) };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }

        pub fn buildLimiter(self: Builder(T)) anyerror!*AdaptiveLimiter(T) {
            const limiter = try self.allocator.create(AdaptiveLimiter(T));
            limiter.* = try AdaptiveLimiter(T).init(self.allocator, self.config);
            return limiter;
        }
    };
}
