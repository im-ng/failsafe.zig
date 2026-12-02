//! Rate limiter policy: controls execution rate using smooth or bursty permits.
//! Reservations may wait up to a configured maximum before failing.
const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Clock = @import("runtime.zig").Clock;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;
const ExecutionEvent = policy.ExecutionEvent;

/// Error returned when the rate limit would be exceeded.
pub const ErrExceeded = error.RateLimitExceeded;

const Smooth = struct {
    interval: i128,
    next_free: i128 = 0,
    start: i128,

    fn acquire(self: *Smooth, requested: i128, max_wait: i128, clock: Clock) i128 {
        const current = clock.now() - self.start;
        const requested_time = self.interval * requested;
        const next = if (current >= self.next_free)
            @divFloor(current, self.interval) * self.interval + requested_time
        else
            self.next_free + requested_time;
        const wait = @max(next - current - self.interval, 0);
        if (max_wait != -1 and wait > max_wait) return -1;
        self.next_free = next;
        return wait;
    }
};

const Bursty = struct {
    period: i128,
    period_permits: i64,
    available: i64,
    current_period: i64 = 0,
    start: i128,

    fn acquire(self: *Bursty, requested: i64, max_wait: i128, clock: Clock) i128 {
        const current = clock.now() - self.start;
        const new_period: i64 = @intCast(@divFloor(current, self.period));
        if (self.current_period < new_period) {
            const elapsed = new_period - self.current_period;
            const elapsed_permits = elapsed * self.period_permits;
            self.current_period = new_period;
            if (self.available < 0) {
                self.available += elapsed_permits;
            } else {
                self.available = self.period_permits;
            }
        }

        var wait: i128 = 0;
        if (requested > self.available) {
            const next_period_time = @as(i128, self.current_period + 1) * self.period;
            const deficit = requested - self.available;
            var additional_periods = @divFloor(deficit, self.period_permits);
            const additional_units = @rem(deficit, self.period_permits);
            if (additional_units == 0) additional_periods -= 1;
            wait = (next_period_time - current) + additional_periods * self.period;
            if (max_wait != -1 and wait > max_wait) return -1;
        }
        self.available -= requested;
        return wait;
    }
};

const Stats = union(enum) {
    smooth: Smooth,
    bursty: Bursty,

    fn acquire(self: *Stats, requested: i64, max_wait: i128, clock: Clock) i128 {
        return switch (self.*) {
            .smooth => |*s| s.acquire(requested, max_wait, clock),
            .bursty => |*s| s.acquire(requested, max_wait, clock),
        };
    }
};

/// Configuration for the rate limiter policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Clock used to measure elapsed time.
        clock: Clock,
        /// Maximum wait in nanoseconds for a permit.
        max_wait: i128 = 0,
        /// Listener notified when the rate limit is exceeded.
        on_exceeded: ?Listener(ExecutionEvent(T)) = null,
    };
}

pub fn RateLimiter(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T),
        mu: std.Io.Mutex = .init,
        stats: Stats,

        pub fn deinit(self: *RateLimiter(T)) void {
            _ = self;
        }

        /// Returns the wait time in nanoseconds, or -1 when max_wait would be exceeded.
        pub fn reserve(self: *RateLimiter(T), permits: i64, max_wait: i128) i128 {
            self.mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mu.unlock(std.Io.Threaded.global_single_threaded.io());
            return self.stats.acquire(permits, max_wait, self.config.clock);
        }

        pub fn acquirePermit(self: *RateLimiter(T), exec: *Execution(T), max_wait: i128) anyerror!?Failure {
            const wait = self.reserve(1, max_wait);
            if (wait == -1) return Failure.simple(ErrExceeded);
            if (exec.sleepOrCancel(exec.shared.runtime.io, wait)) |canceled| return canceled.failure;
            return null;
        }
    };
}

fn Hooks(comptime T: type) type {
    return struct {
        rl: *RateLimiter(T),

        fn pre(ctx: *anyopaque, exec: *Execution(T)) anyerror!?common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            if (try self.rl.acquirePermit(exec, self.rl.config.max_wait)) |err| {
                if (err.is(ErrExceeded)) {
                    if (self.rl.config.on_exceeded) |listener| {
                        listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(exec.shared.allocator, common.failureResult(T, ErrExceeded)) });
                    }
                }
                return common.failureResult(T, err.code);
            }
            return null;
        }
    };
}

const ExecCtx = struct {
    rl: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const rl: *RateLimiter(T) = @ptrCast(@alignCast(state.rl));
    const hooks = policy.Hooks(T){ .pre = Hooks(T).pre };
    const holder = try state.allocator.create(Hooks(T));
    holder.* = .{ .rl = rl };
    return policy.baseApply(T, state.allocator, holder, hooks, inner);
}

fn Impl(comptime T: type) type {
    return struct {
        rl: RateLimiter(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx);
            state.* = .{ .rl = &self.rl, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            allocator.destroy(@as(*Impl(T), @ptrCast(@alignCast(impl))));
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
        stats: Stats,

        pub fn initSmooth(allocator: std.mem.Allocator, clock: Clock, max_executions: i128, period: i128) Builder(T) {
            const interval = @divTrunc(period, max_executions);
            return .{
                .allocator = allocator,
                .config = .{ .clock = clock },
                .stats = .{ .smooth = .{ .interval = interval, .start = clock.now() } },
            };
        }

        pub fn initSmoothWithMaxRate(allocator: std.mem.Allocator, clock: Clock, max_rate: i128) Builder(T) {
            return .{
                .allocator = allocator,
                .config = .{ .clock = clock },
                .stats = .{ .smooth = .{ .interval = max_rate, .start = clock.now() } },
            };
        }

        pub fn initBursty(allocator: std.mem.Allocator, clock: Clock, max_executions: i64, period: i128) Builder(T) {
            return .{
                .allocator = allocator,
                .config = .{ .clock = clock },
                .stats = .{ .bursty = .{
                    .period = period,
                    .period_permits = max_executions,
                    .available = max_executions,
                    .start = clock.now(),
                } },
            };
        }

        pub fn withMaxWaitTime(self: Builder(T), max_wait: i128) Builder(T) {
            var copy = self;
            copy.config.max_wait = max_wait;
            return copy;
        }

        pub fn onRateLimitExceeded(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_exceeded = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Standalone limiter handle for code that reserves permits directly.
        pub fn buildLimiter(self: Builder(T)) anyerror!*RateLimiter(T) {
            const rl = try self.allocator.create(RateLimiter(T));
            rl.* = .{
                .allocator = self.allocator,
                .config = self.config,
                .stats = self.stats,
            };
            return rl;
        }

        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .rl = .{
                .allocator = self.allocator,
                .config = self.config,
                .stats = self.stats,
            } };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
