//! Cross-policy budget limiting retries and hedges relative to total executions.
//! Executions acquire and release permits; exceeding the configured rate invokes
//! an optional listener with an `ExceededEvent`.

const std = @import("std");

/// Error returned when an execution exceeds its budget.
pub const ErrExceeded = error.BudgetExceeded;

/// Kind of execution that exceeded the budget.
pub const ExecutionType = enum { retry, hedge };

/// Snapshot passed to the budget-exceeded listener.
pub const ExceededEvent = struct {
    /// Kind of execution that triggered the event.
    kind: ExecutionType,
    /// Number of attempts made.
    attempts: u64,
    /// Total executions observed.
    executions: u64,
    /// Current in-flight ratio.
    rate: f64,
};

/// Listener notified when the budget is exceeded.
pub const Listener = struct {
    /// Opaque context passed to the callback.
    ctx: *anyopaque,
    /// Callback invoked with the context and event.
    call: *const fn (*anyopaque, ExceededEvent) void,
};

/// A cross-policy budget limiting retries and hedges relative to total executions.
pub const Budget = struct {
    /// Maximum allowed in-flight ratio.
    max_rate: f64,
    /// In-flight count below which the rate cap is not enforced.
    min_concurrency: u32,
    /// Total number of recorded executions.
    executions: std.atomic.Value(i32) = .init(0),
    /// Number of currently in-flight executions.
    inflight: std.atomic.Value(i32) = .init(0),
    /// Listener notified when the budget is exceeded.
    on_exceeded: ?Listener = null,

    /// Returns the current in-flight to total-execution ratio.
    pub fn rate(self: *const Budget) f64 {
        const executions = self.executions.load(.monotonic);
        if (executions == 0) return 0;
        return @as(f64, @floatFromInt(self.inflight.load(.monotonic))) / @as(f64, @floatFromInt(executions));
    }

    /// Increments the total execution count.
    pub fn recordExecution(self: *Budget) void {
        _ = self.executions.fetchAdd(1, .monotonic);
    }

    /// Decrements the total execution count.
    pub fn releaseExecution(self: *Budget) void {
        _ = self.executions.fetchSub(1, .monotonic);
    }

    /// Attempts to acquire a permit, returning false when the rate cap applies.
    pub fn tryAcquirePermit(self: *Budget) bool {
        const budgeted = self.inflight.load(.monotonic);
        if (budgeted >= @as(i32, @intCast(self.min_concurrency)) and self.rate() > self.max_rate) return false;
        _ = self.inflight.fetchAdd(1, .monotonic);
        self.recordExecution();
        return true;
    }

    /// Releases a previously acquired permit.
    pub fn releasePermit(self: *Budget) void {
        _ = self.inflight.fetchSub(1, .monotonic);
        self.releaseExecution();
    }

    /// Notifies the listener that `kind` exceeded the budget after `attempts`.
    pub fn onExceeded(self: *Budget, kind: ExecutionType, attempts: u64) void {
        if (self.on_exceeded) |listener| {
            listener.call(listener.ctx, .{
                .kind = kind,
                .attempts = attempts,
                .executions = @intCast(@max(0, self.executions.load(.monotonic))),
                .rate = self.rate(),
            });
        }
    }
};

/// Fluent builder for `Budget` instances.
pub const Builder = struct {
    /// Maximum allowed in-flight ratio.
    max_rate: f64 = 0.2,
    /// In-flight count below which the rate cap is not enforced.
    min_concurrency: u32 = 3,
    /// Listener notified when the budget is exceeded.
    on_exceeded: ?Listener = null,

    /// Returns a builder with default settings.
    pub fn init() Builder {
        return .{};
    }

    /// Sets the maximum allowed in-flight ratio.
    pub fn withMaxRate(self: Builder, rate: f64) Builder {
        var copy = self;
        copy.max_rate = rate;
        return copy;
    }

    /// Sets the concurrency level below which the rate cap is not enforced.
    pub fn withMinConcurrency(self: Builder, min: u32) Builder {
        var copy = self;
        copy.min_concurrency = min;
        return copy;
    }

    /// Registers a budget-exceeded listener invoked with `ctx`.
    pub fn onBudgetExceeded(self: Builder, ctx: *anyopaque, listener: *const fn (*anyopaque, ExceededEvent) void) Builder {
        var copy = self;
        copy.on_exceeded = .{ .ctx = ctx, .call = listener };
        return copy;
    }

    /// Allocates and returns a `Budget` configured by this builder.
    pub fn build(self: Builder, allocator: std.mem.Allocator) anyerror!*Budget {
        const budget = try allocator.create(Budget);
        budget.* = .{
            .max_rate = self.max_rate,
            .min_concurrency = self.min_concurrency,
            .on_exceeded = self.on_exceeded,
        };
        return budget;
    }
};
