//! Fallback policy: substitutes a value, error, or computed result when the
//! inner execution fails. The fallback runs once the failure policy classifies
//! a result as a failure, and an optional listener observes the outcome.

const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Outcome = @import("failure.zig").Outcome;
const zero = @import("failure.zig").zero;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;

/// Type-erased fallback function producing an `Outcome` for a failed execution.
pub fn FallbackFn(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, *Execution(T)) Outcome(T),
    };
}

/// Event delivered after the fallback runs; carries the resulting value/failure.
pub fn FallbackEvent(comptime T: type) type {
    return struct { exec: *Execution(T), value: T, failure: ?Failure };
}

/// Fallback configuration assembled by the `Builder`.
pub fn Config(comptime T: type) type {
    return struct {
        /// Decides which results trigger the fallback.
        failure_policy: policy.FailurePolicy(T) = .{},
        /// The fallback used when a failure is detected.
        fallback_fn: FallbackFn(T),
        /// Listener invoked after the fallback produces a result.
        on_fallback_executed: ?Listener(FallbackEvent(T)) = null,
        /// Optional cleanup for the fallback context on policy destruction.
        destroy_ctx: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    };
}

fn ResultFallback(comptime T: type) type {
    return struct {
        value: T,
        fn call(ctx: *anyopaque, _: *Execution(T)) Outcome(T) {
            const self: *ResultFallback(T) = @ptrCast(@alignCast(ctx));
            return .{ .ok = self.value };
        }
    };
}

fn ErrorFallback(comptime T: type) type {
    return struct {
        code: anyerror,
        fn call(ctx: *anyopaque, _: *Execution(T)) Outcome(T) {
            const self: *ErrorFallback(T) = @ptrCast(@alignCast(ctx));
            return .{ .fail = .{ .code = self.code } };
        }
    };
}

fn fallbackLoop(comptime T: type, cfg: *const Config(T), inner: policy.Fn(T), exec: *Execution(T)) anyerror!common.PolicyResult(T) {
    const io = exec.shared.runtime.io;
    const allocator = exec.shared.allocator;
    var result = try inner.invoke(exec);
    result = try policy.basePost(T, &cfg.failure_policy, exec, result);
    if (result.success) return result;

    if (exec.canceledResult(io)) |canceled| return canceled;
    const snapshot = try exec.copyWithResult(allocator, result);
    const outcome = cfg.fallback_fn.call(cfg.fallback_fn.ctx, snapshot);
    if (exec.canceledResult(io)) |canceled| return canceled;

    const value: T = switch (outcome) {
        .ok => |v| v,
        .fail => zero(T),
    };
    const failure: ?Failure = switch (outcome) {
        .ok => null,
        .fail => |f| f,
    };
    if (cfg.on_fallback_executed) |listener| {
        listener.call(listener.ctx, .{ .exec = snapshot, .value = value, .failure = failure });
    }
    const success = !cfg.failure_policy.isFailure(value, failure);
    return .{ .value = value, .failure = failure, .done = true, .success = success, .success_all = success };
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
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            if (self.config.destroy_ctx) |destroy_ctx| destroy_ctx(self.config.fallback_fn.ctx, allocator);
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
            return fallbackLoop(T, &self.impl.config, self.inner, exec);
        }
    };
    const chain = try state.allocator.create(Chain);
    chain.* = .{ .impl = state.impl, .inner = inner };
    return .{ .ctx = chain, .call = Chain.call };
}

fn destroyResultCtx(comptime T: type) *const fn (*anyopaque, std.mem.Allocator) void {
    const Wrapper = struct {
        fn f(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            allocator.destroy(@as(*ResultFallback(T), @ptrCast(@alignCast(ptr))));
        }
    };
    return Wrapper.f;
}

fn destroyErrorCtx(comptime T: type) *const fn (*anyopaque, std.mem.Allocator) void {
    const Wrapper = struct {
        fn f(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            allocator.destroy(@as(*ErrorFallback(T), @ptrCast(@alignCast(ptr))));
        }
    };
    return Wrapper.f;
}

/// Returns the policy virtual table implementing fallback behavior.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Fluent builder for fallback policies.
pub fn Builder(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: Config(T),

        /// Builds a fallback that returns a fixed `value` on failure.
        pub fn initWithResult(allocator: std.mem.Allocator, value: T) anyerror!Builder(T) {
            const ctx = try allocator.create(ResultFallback(T));
            ctx.* = .{ .value = value };
            return .{ .allocator = allocator, .config = .{
                .fallback_fn = .{ .ctx = ctx, .call = ResultFallback(T).call },
                .destroy_ctx = destroyResultCtx(T),
            } };
        }

        /// Builds a fallback that returns a fixed error `code` on failure.
        pub fn initWithError(allocator: std.mem.Allocator, code: anyerror) anyerror!Builder(T) {
            const ctx = try allocator.create(ErrorFallback(T));
            ctx.* = .{ .code = code };
            return .{ .allocator = allocator, .config = .{
                .fallback_fn = .{ .ctx = ctx, .call = ErrorFallback(T).call },
                .destroy_ctx = destroyErrorCtx(T),
            } };
        }

        /// `function` may take either (ctx) or (ctx, *Execution(T)).
        pub fn initWithFunc(allocator: std.mem.Allocator, ctx: anytype, comptime function: anytype) anyerror!Builder(T) {
            const Ctx = @TypeOf(ctx);
            const Wrapper = struct {
                fn call(c: *anyopaque, exec: *Execution(T)) Outcome(T) {
                    const typed: Ctx = @ptrCast(@alignCast(c));
                    const info = @typeInfo(@TypeOf(function)).@"fn";
                    if (info.param_types.len == 2) return function(typed, exec);
                    return function(typed);
                }
            };
            return .{ .allocator = allocator, .config = .{
                .fallback_fn = .{ .ctx = @ptrCast(ctx), .call = Wrapper.call },
            } };
        }

        /// Treats the given error codes as failures that trigger the fallback.
        pub fn handleErrors(self: Builder(T), codes: []const anyerror) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleErrors(codes);
            return copy;
        }
        /// Treats the given value as a failure that triggers the fallback.
        pub fn handleResult(self: Builder(T), value: T) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleResult(value);
            return copy;
        }
        /// Triggers the fallback when `predicate(value, failure)` is true.
        pub fn handleIf(self: Builder(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) Builder(T) {
            var copy = self;
            copy.config.failure_policy = copy.config.failure_policy.handleIf(ctx, predicate);
            return copy;
        }
        /// Registers a listener invoked after the fallback produces a result.
        pub fn onFallbackExecuted(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, FallbackEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_fallback_executed = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured fallback policy.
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
