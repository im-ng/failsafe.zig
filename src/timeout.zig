//! Timeout policy: cancels an execution that exceeds a configured time limit.
//! A side timer races the wrapped function and cancels it when time runs out.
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
const ExecutionDoneEvent = policy.ExecutionDoneEvent;

/// Error returned when an execution exceeds its time limit.
pub const ErrExceeded = error.TimeoutExceeded;

/// Configuration for the timeout policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Maximum allowed execution time in nanoseconds.
        time_limit: i128,
        /// Classifies which errors count as timeout failures.
        failure_policy: policy.FailurePolicy(T),
        /// Listener notified when the time limit is exceeded.
        on_exceeded: ?Listener(ExecutionDoneEvent(T)) = null,
    };
}

fn Timer(comptime T: type) type {
    return struct {
        rt: *Runtime,
        limit: i128,
        exec: *Execution(T),
        result: common.PolicyResult(T),
        on_exceeded: ?Listener(ExecutionDoneEvent(T)),

        fn run(self: Timer(T)) void {
            self.rt.clock.sleep(self.rt.io, self.limit);
            if (self.exec.cancel(self.rt.io, self.result)) {
                if (self.on_exceeded) |listener| {
                    listener.call(listener.ctx, .{ .value = zero(T), .failure = self.result.failure });
                }
            }
        }
    };
}

fn timeoutLoop(comptime T: type, cfg: *const Config(T), inner: policy.Fn(T), exec: *Execution(T)) anyerror!common.PolicyResult(T) {
    const io = exec.shared.runtime.io;
    const allocator = exec.shared.allocator;
    const child = try exec.copyForCancellable(allocator);

    const timer = Timer(T){
        .rt = exec.shared.runtime,
        .limit = cfg.time_limit,
        .exec = child,
        .result = common.failureResult(T, ErrExceeded),
        .on_exceeded = cfg.on_exceeded,
    };
    var future = io.async(Timer(T).run, .{timer});

    const inner_result = try inner.invoke(child);
    defer _ = future.cancel(io);

    var result = inner_result;
    if (child.isCanceled()) {
        if (child.canceledResult(io)) |canceled| result = canceled;
    }
    _ = child.cancel(io, null);
    return try policy.basePost(T, &cfg.failure_policy, child, result);
}

fn Impl(comptime T: type) type {
    return struct {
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
            allocator.destroy(@as(*Impl(T), @ptrCast(@alignCast(impl))));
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
            return timeoutLoop(T, &self.impl.config, self.inner, exec);
        }
    };
    const chain = try state.allocator.create(Chain);
    chain.* = .{ .impl = state.impl, .inner = inner };
    return .{ .ctx = chain, .call = Chain.call };
}

/// Returns the policy virtual table implementing timeout behavior.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Builder for constructing timeout policies.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator used for policy state.
        allocator: std.mem.Allocator,
        /// Timeout configuration being assembled.
        config: Config(T),

        /// Creates a builder with the given time limit in nanoseconds.
        pub fn init(allocator: std.mem.Allocator, time_limit: i128) Builder(T) {
            return .{
                .allocator = allocator,
                .config = .{
                    .time_limit = time_limit,
                    // Only ErrExceeded is a timeout failure; other errors pass through.
                    .failure_policy = (policy.FailurePolicy(T){}).handleErrors(&.{ErrExceeded}),
                },
            };
        }

        /// Registers a listener called when the time limit is exceeded.
        pub fn onTimeoutExceeded(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionDoneEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_exceeded = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured timeout policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .config = self.config };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
