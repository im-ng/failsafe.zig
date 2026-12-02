//! Hedging policy: starts speculative attempts when a delay elapses without a final
//! result, cancels the losers, and returns the first abortable (final) result.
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
const budget_mod = @import("budget.zig");
const Budget = budget_mod.Budget;

/// Callback computing the hedge delay for an execution.
pub fn DelayFn(comptime T: type) type {
    return struct {
        /// Opaque state passed to the callback.
        ctx: *anyopaque,
        /// Returns the delay in nanoseconds before starting a hedge.
        call: *const fn (*anyopaque, *Execution(T)) i128,
    };
}

/// A bounded-sample moving percentile. We keep the last `capacity` durations and
/// sort a copy when we need the value.
const Quantile = struct {
    mu: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,
    samples: []i128,
    count: usize = 0,
    head: usize = 0,
    quantile: f64,
    threshold: usize,

    fn init(allocator: std.mem.Allocator, quantile: f64, age: usize, threshold: usize) Quantile {
        const samples = try allocator.alloc(i128, @max(1, age));
        @memset(samples, 0);
        return .{ .allocator = allocator, .samples = samples, .quantile = quantile, .threshold = threshold };
    }

    fn add(self: *Quantile, io: std.Io, duration: i128) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        self.samples[self.head] = duration;
        self.head = (self.head + 1) % self.samples.len;
        if (self.count < self.samples.len) self.count += 1;
    }

    fn value(self: *Quantile, io: std.Io) anyerror!i128 {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.count < self.threshold or self.count == 0) return -1;
        const copy = try self.allocator.alloc(i128, self.count);
        defer self.allocator.free(copy);
        @memcpy(copy, self.samples[0..self.count]);
        std.mem.sort(i128, copy, {}, comptime std.sort.asc(i128));
        const index = @min(self.count - 1, @as(usize, @intFromFloat(self.quantile * @as(f64, @floatFromInt(self.count - 1)))));
        return copy[index];
    }
};

/// Configuration for the hedge policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Clock used to measure hedge delays.
        clock: Clock,
        /// Fixed delay in nanoseconds before starting a hedge.
        delay: i128 = 0,
        /// Optional callback computing a dynamic delay.
        delay_func: ?DelayFn(T) = null,
        /// Optional adaptive delay derived from recent attempt durations.
        quantile: ?*Quantile = null,
        /// Maximum number of hedged attempts to start.
        max_hedges: usize = 1,
        /// Predicate deciding whether a result is final or can be hedged.
        abort_policy: policy.AbortPolicy(T) = .{},
        /// Optional budget limiting concurrent executions and hedges.
        budget: ?*Budget = null,
        /// Listener notified whenever a hedge is started.
        on_hedge: ?Listener(ExecutionEvent(T)) = null,
    };
}

fn ExecResult(comptime T: type) type {
    return struct {
        result: common.PolicyResult(T),
        attempt: usize,
        final: bool,
    };
}

var dummy_ctx: u8 = 0;

fn State(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: *Config(T),
        inner: policy.Fn(T),
        parent: *Execution(T),
        mu: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        results: std.ArrayList(ExecResult(T)),
        children: std.ArrayList(*Execution(T)),
        futures: std.ArrayList(std.Io.Future(void)),
        started: usize = 0,
        completed: usize = 0,
    };
}

fn alwaysAbort(comptime T: type) *const fn (*anyopaque, T, ?Failure) bool {
    const Wrapper = struct {
        fn f(_: *anyopaque, _: T, _: ?Failure) bool {
            return true;
        }
    };
    return Wrapper.f;
}

fn attempt(comptime T: type, state: *State(T), index: usize, child: *Execution(T)) void {
    const result = state.inner.invoke(child) catch |err| common.failureResult(T, err);
    const final = state.cfg.abort_policy.isAbortable(result.value, result.failure);
    state.mu.lockUncancelable(state.io);
    defer state.mu.unlock(state.io);
    if (state.cfg.quantile) |quantile| quantile.add(state.io, child.elapsedAttemptTime());
    state.results.append(state.allocator, .{ .result = result, .attempt = index, .final = final }) catch {};
    state.completed += 1;
    state.cond.broadcast(state.io);
}

/// Waits for a final result, or for the hedge delay to pass. Returns null when
/// we should start another hedge (or stop).
fn awaitResult(comptime T: type, state: *State(T), deadline: ?i128) ?usize {
    const io = state.io;
    const clock = state.cfg.clock;
    while (true) {
        state.mu.lockUncancelable(io);
        defer state.mu.unlock(io);

        var last_position: ?usize = null;
        for (state.results.items, 0..) |item, position| {
            last_position = position;
            if (item.final) return position;
        }
        if (state.parent.isCanceled()) return null;
        if (deadline) |limit| {
            if (clock.now() >= limit) return null;
        } else if (state.completed >= state.started) {
            return last_position;
        }

        // Keep time moving under a virtual clock. The real wait keeps the loop
        // from busy-spinning and lets attempt tasks publish results.
        if (clock.virtual) clock.sleep(io, std.time.ns_per_ms);
        state.cond.waitTimeout(io, &state.mu, .{ .duration = .{
            .raw = .{ .nanoseconds = std.time.ns_per_ms },
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
    }
}

fn hedgeLoop(comptime T: type, cfg: *Config(T), inner: policy.Fn(T), parent: *Execution(T)) anyerror!common.PolicyResult(T) {
    const io = parent.shared.runtime.io;
    const allocator = parent.shared.allocator;

    if (cfg.budget) |budget| budget.recordExecution();
    defer if (cfg.budget) |budget| budget.releaseExecution();

    var state = State(T){
        .allocator = allocator,
        .io = io,
        .cfg = cfg,
        .inner = inner,
        .parent = parent,
        .results = std.ArrayList(ExecResult(T)).empty,
        .children = std.ArrayList(*Execution(T)).empty,
        .futures = std.ArrayList(std.Io.Future(void)).empty,
    };
    defer {
        for (state.futures.items) |*future| {
            _ = future.cancel(io);
            _ = future.await(io);
        }
    }

    var index: usize = 0;
    while (true) {
        var child: *Execution(T) = undefined;
        var allowed = true;
        if (index == 0) {
            child = try parent.copyForCancellable(allocator);
        } else if (cfg.budget != null and !cfg.budget.?.tryAcquirePermit()) {
            cfg.budget.?.onExceeded(.hedge, parent.attempts());
            allowed = false;
            child = try parent.copyForCancellable(allocator);
        } else {
            child = try parent.copyForHedge(allocator);
            if (cfg.on_hedge) |listener| listener.call(listener.ctx, .{ .exec = child });
        }
        try state.children.append(allocator, child);

        var delay: i128 = 0;
        if (allowed) {
            delay = if (cfg.delay_func) |df| df.call(df.ctx, child) else if (cfg.quantile) |quantile| try quantile.value(io) else cfg.delay;
            const Runner = struct {
                fn f(s: *State(T), i: usize, exec: *Execution(T)) void {
                    attempt(T, s, i, exec);
                }
            };
            state.mu.lockUncancelable(io);
            state.started += 1;
            state.mu.unlock(io);
            try state.futures.append(allocator, io.async(Runner.f, .{ &state, index, child }));
        }

        const deadline: ?i128 = if (allowed and index < cfg.max_hedges and delay >= 0)
            cfg.clock.now() + delay
        else
            null;
        const winner = awaitResult(T, &state, deadline);

        if (state.parent.isCanceled()) {
            return state.parent.canceledResult(io) orelse common.failureResult(T, error.ExecutionCanceled);
        }
        if (winner) |position| {
            state.mu.lockUncancelable(io);
            const winning = state.results.items[position].result;
            const winning_attempt = state.results.items[position].attempt;
            state.mu.unlock(io);
            for (state.children.items, 0..) |exec, i| {
                if (i == winning_attempt) {
                    _ = exec.cancel(io, null);
                } else {
                    _ = exec.cancel(io, winning);
                }
            }
            return winning;
        }
        if (!allowed and state.completed >= state.started) {
            // Budget is out. We still return the last inflight result.
            state.mu.lockUncancelable(io);
            defer state.mu.unlock(io);
            if (state.results.items.len > 0) return state.results.items[state.results.items.len - 1].result;
        }
        index += 1;
    }
}

const ExecCtx = struct {
    cfg: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const cfg: *Config(T) = @ptrCast(@alignCast(state.cfg));
    const Chain = struct {
        cfg: *Config(T),
        inner: policy.Fn(T),

        fn call(c: *anyopaque, exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            const self: *@This() = @ptrCast(@alignCast(c));
            return hedgeLoop(T, self.cfg, self.inner, exec);
        }
    };
    const chain = try state.allocator.create(Chain);
    chain.* = .{ .cfg = cfg, .inner = inner };
    return .{ .ctx = chain, .call = Chain.call };
}

fn Impl(comptime T: type) type {
    return struct {
        cfg: Config(T),
        allocator: std.mem.Allocator,

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx);
            state.* = .{ .cfg = &self.cfg, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            if (self.cfg.quantile) |quantile| {
                allocator.free(quantile.samples);
                allocator.destroy(quantile);
            }
            allocator.destroy(self);
        }
    };
}

/// Returns the policy vtable used to build hedge policy executors.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Fluent builder for a hedge policy.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator used for internal state and copies of executions.
        allocator: std.mem.Allocator,
        /// Configuration being assembled.
        config: Config(T),

        /// Creates a builder using `allocator` and `clock`.
        pub fn init(allocator: std.mem.Allocator, clock: Clock) Builder(T) {
            return .{ .allocator = allocator, .config = .{
                .clock = clock,
                .abort_policy = (policy.AbortPolicy(T){}).abortIf(&dummy_ctx, alwaysAbort(T)),
            } };
        }

        /// Sets the fixed hedge delay in nanoseconds.
        pub fn withDelay(self: Builder(T), delay: i128) Builder(T) {
            var copy = self;
            copy.config.delay = delay;
            return copy;
        }

        /// Sets a callback that computes the hedge delay per execution.
        pub fn withDelayFunc(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, *Execution(T)) i128) Builder(T) {
            var copy = self;
            copy.config.delay_func = .{ .ctx = ctx, .call = call };
            return copy;
        }

        /// Sets the maximum number of hedged attempts to start.
        pub fn withMaxHedges(self: Builder(T), max: usize) Builder(T) {
            var copy = self;
            copy.config.max_hedges = max;
            return copy;
        }

        /// Uses the `quantile` of the last `age` durations as the delay, once `threshold` samples exist.
        pub fn withQuantileDelay(self: Builder(T), quantile: f64, age: usize, threshold: usize) Builder(T) {
            var copy = self;
            const q = try self.allocator.create(Quantile);
            q.* = Quantile.init(self.allocator, quantile, age, threshold);
            copy.config.quantile = q;
            return copy;
        }

        /// Attaches a budget that limits concurrent executions and hedges.
        pub fn withBudget(self: Builder(T), budget: *Budget) Builder(T) {
            var copy = self;
            copy.config.budget = budget;
            return copy;
        }

        /// Sets the predicate deciding whether a result is final and cancels other hedges.
        pub fn cancelIf(self: Builder(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) Builder(T) {
            var copy = self;
            copy.config.abort_policy = copy.config.abort_policy.abortIf(ctx, predicate);
            return copy;
        }

        /// Registers a listener called whenever a hedge attempt starts.
        pub fn onHedge(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_hedge = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured hedge policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .cfg = self.config, .allocator = self.allocator };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
