//! Policy-chain plumbing for executions.
//! Provides type-erased closures, executors, listeners, and reusable failure
//! and abort condition bases shared by concrete policies.

const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Execution = @import("execution.zig").Execution;

/// Typed event listener: an opaque context plus a callback.
pub fn Listener(comptime E: type) type {
    return struct {
        /// Opaque context passed to the callback.
        ctx: *anyopaque,
        /// Callback invoked with the context and event.
        call: *const fn (*anyopaque, E) void,
    };
}

/// Invokes `listener` with `event` when a listener is present.
pub fn fire(comptime E: type, listener: ?Listener(E), event: E) void {
    if (listener) |l| l.call(l.ctx, event);
}

/// Event carrying the execution associated with a policy callback.
pub fn ExecutionEvent(comptime T: type) type {
    return struct { exec: *Execution(T) };
}

/// Event carrying the final value or failure of an execution.
pub fn ExecutionDoneEvent(comptime T: type) type {
    return struct { value: T, failure: ?Failure };
}

/// Event carrying an execution and its scheduled delay in nanoseconds.
pub fn ExecutionScheduledEvent(comptime T: type) type {
    return struct { exec: *Execution(T), delay: i128 };
}

/// A closure: context pointer + function pointer. Used for the nested policy chain.
/// Calls propagate `error.OutOfMemory` (and any hook errors) to the executor.
pub fn Fn(comptime T: type) type {
    return struct {
        /// Opaque state captured by the closure.
        ctx: *anyopaque,
        /// Closure implementation invoked with the state and execution.
        call: *const fn (*anyopaque, *Execution(T)) anyerror!common.PolicyResult(T),

        /// Invokes the closure on `exec`.
        pub fn invoke(self: Fn(T), exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            return self.call(self.ctx, exec);
        }
    };
}

/// Runtime side of a policy, created fresh for each execution.
pub fn PolicyExecutor(comptime T: type) type {
    return struct {
        /// Opaque runtime state owned by the policy.
        ctx: *anyopaque,
        /// Operations provided by the policy runtime.
        vtable: VTable,

        /// Operations of a policy executor.
        pub const VTable = struct {
            /// Wraps `inner` with this policy's runtime behavior.
            apply: *const fn (*anyopaque, Fn(T)) anyerror!Fn(T),
        };

        /// Applies this executor to `inner`, returning the wrapped closure.
        pub fn apply(self: PolicyExecutor(T), inner: Fn(T)) anyerror!Fn(T) {
            return self.vtable.apply(self.ctx, inner);
        }
    };
}

/// Type-erased policy value; policies are runtime values composed into an Executor.
pub fn Policy(comptime T: type) type {
    return struct {
        /// Opaque pointer to the concrete policy value.
        impl: *anyopaque,
        /// Operations for creating and destroying the policy.
        vtable: VTable,

        /// Operations of a type-erased policy.
        pub const VTable = struct {
            /// Creates a runtime executor for the policy.
            to_executor: *const fn (*anyopaque, std.mem.Allocator) anyerror!PolicyExecutor(T),
            /// Optional destructor for the policy value.
            destroy: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
        };

        /// Creates a `PolicyExecutor` using `allocator`.
        pub fn toExecutor(self: Policy(T), allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            return self.vtable.to_executor(self.impl, allocator);
        }

        /// Destroys the underlying policy value when a destructor exists.
        pub fn deinit(self: Policy(T), allocator: std.mem.Allocator) void {
            if (self.vtable.destroy) |destroy| destroy(self.impl, allocator);
        }
    };
}

/// Reusable failure-condition base, mirroring policy.BaseFailurePolicy.
pub fn FailurePolicy(comptime T: type) type {
    return struct {
        /// Error codes treated as failures.
        error_codes: []const anyerror = &.{},
        /// Failure type tags treated as failures.
        error_tags: []const *const anyopaque = &.{},
        /// Result value treated as a failure.
        result_value: ?T = null,
        /// Whether `result_value` is configured.
        has_result: bool = false,
        /// Custom predicate for detecting failures.
        predicate: ?*const fn (*anyopaque, T, ?Failure) bool = null,
        /// Opaque context passed to `predicate`.
        predicate_ctx: ?*anyopaque = null,
        /// Whether errors participate in the failure condition.
        errors_checked: bool = false,
        /// Number of configured failure conditions.
        condition_count: usize = 0,
        /// Listener notified when the result is a success.
        on_success: ?Listener(ExecutionEvent(T)) = null,
        /// Listener notified when the result is a failure.
        on_failure: ?Listener(ExecutionEvent(T)) = null,

        /// Treats the given error codes as failures.
        pub fn handleErrors(self: FailurePolicy(T), codes: []const anyerror) FailurePolicy(T) {
            var copy = self;
            copy.error_codes = codes;
            copy.errors_checked = true;
            copy.condition_count += 1;
            return copy;
        }

        /// Treats the given failure type tags as failures.
        pub fn handleErrorTypes(self: FailurePolicy(T), tags: []const *const anyopaque) FailurePolicy(T) {
            var copy = self;
            copy.error_tags = tags;
            copy.errors_checked = true;
            copy.condition_count += 1;
            return copy;
        }

        /// Treats `value` as a failure result.
        pub fn handleResult(self: FailurePolicy(T), value: T) FailurePolicy(T) {
            var copy = self;
            copy.result_value = value;
            copy.has_result = true;
            copy.condition_count += 1;
            return copy;
        }

        /// Uses `predicate` with `ctx` to detect failures.
        pub fn handleIf(self: FailurePolicy(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) FailurePolicy(T) {
            var copy = self;
            copy.predicate_ctx = ctx;
            copy.predicate = predicate;
            copy.errors_checked = true;
            copy.condition_count += 1;
            return copy;
        }

        /// Registers a success listener invoked with `ctx`.
        pub fn onSuccess(self: FailurePolicy(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) FailurePolicy(T) {
            var copy = self;
            copy.on_success = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Registers a failure listener invoked with `ctx`.
        pub fn onFailure(self: FailurePolicy(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) FailurePolicy(T) {
            var copy = self;
            copy.on_failure = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Returns whether a configured condition matches `value` or `failure`.
        pub fn matches(self: *const FailurePolicy(T), value: T, failure: ?Failure) bool {
            if (failure) |f| {
                for (self.error_codes) |code| if (f.is(code)) return true;
                for (self.error_tags) |tag| if (f.isType(tag)) return true;
            }
            if (self.has_result) {
                const expected = self.result_value.?;
                if (std.mem.eql(u8, std.mem.asBytes(&value), std.mem.asBytes(&expected))) return true;
            }
            if (self.predicate) |predicate| {
                var dummy: u8 = 0;
                if (predicate(self.predicate_ctx orelse @as(*anyopaque, @ptrCast(&dummy)), value, failure)) return true;
            }
            return false;
        }

        /// Returns whether the result should be classified as a failure.
        pub fn isFailure(self: *const FailurePolicy(T), value: T, failure: ?Failure) bool {
            if (self.condition_count == 0) return failure != null;
            if (self.matches(value, failure)) return true;
            return failure != null and !self.errors_checked;
        }
    };
}

/// Reusable abort-condition base, mirroring policy.BaseAbortablePolicy.
pub fn AbortPolicy(comptime T: type) type {
    return struct {
        /// Error codes that abort execution.
        error_codes: []const anyerror = &.{},
        /// Failure type tags that abort execution.
        error_tags: []const *const anyopaque = &.{},
        /// Result value that aborts execution.
        result_value: ?T = null,
        /// Whether `result_value` is configured.
        has_result: bool = false,
        /// Custom predicate for deciding whether to abort.
        predicate: ?*const fn (*anyopaque, T, ?Failure) bool = null,
        /// Opaque context passed to `predicate`.
        predicate_ctx: ?*anyopaque = null,

        /// Returns whether any abort condition is configured.
        pub fn configured(self: AbortPolicy(T)) bool {
            return self.error_codes.len > 0 or self.error_tags.len > 0 or self.has_result or self.predicate != null;
        }

        /// Aborts when the result equals `value`.
        pub fn abortOnResult(self: AbortPolicy(T), value: T) AbortPolicy(T) {
            var copy = self;
            copy.result_value = value;
            copy.has_result = true;
            return copy;
        }

        /// Aborts on the given error codes.
        pub fn abortOnErrors(self: AbortPolicy(T), codes: []const anyerror) AbortPolicy(T) {
            var copy = self;
            copy.error_codes = codes;
            return copy;
        }

        /// Aborts on the given failure type tags.
        pub fn abortOnErrorTypes(self: AbortPolicy(T), tags: []const *const anyopaque) AbortPolicy(T) {
            var copy = self;
            copy.error_tags = tags;
            return copy;
        }

        /// Uses `predicate` with `ctx` to decide whether to abort.
        pub fn abortIf(self: AbortPolicy(T), ctx: *anyopaque, predicate: *const fn (*anyopaque, T, ?Failure) bool) AbortPolicy(T) {
            var copy = self;
            copy.predicate_ctx = ctx;
            copy.predicate = predicate;
            return copy;
        }

        /// Returns whether execution should abort for this result.
        pub fn isAbortable(self: AbortPolicy(T), value: T, failure: ?Failure) bool {
            if (failure) |f| {
                for (self.error_codes) |code| if (f.is(code)) return true;
                for (self.error_tags) |tag| if (f.isType(tag)) return true;
            }
            if (self.has_result) {
                const expected = self.result_value.?;
                if (std.mem.eql(u8, std.mem.asBytes(&value), std.mem.asBytes(&expected))) return true;
            }
            if (self.predicate) |predicate| {
                var dummy: u8 = 0;
                return predicate(self.predicate_ctx orelse @as(*anyopaque, @ptrCast(&dummy)), value, failure);
            }
            return false;
        }
    };
}

/// postExecute of policy.BaseExecutor: classify via IsFailure and fire listeners.
pub fn basePost(comptime T: type, fp: *const FailurePolicy(T), exec: *Execution(T), result: common.PolicyResult(T)) anyerror!common.PolicyResult(T) {
    if (fp.isFailure(result.value, result.failure)) {
        const snapshot = try exec.copyWithResult(exec.shared.allocator, result);
        fire(ExecutionEvent(T), fp.on_failure, .{ .exec = snapshot });
        return result.withFailure();
    }
    const ok = result.withDone(true, true);
    const snapshot = try exec.copyWithResult(exec.shared.allocator, ok);
    fire(ExecutionEvent(T), fp.on_success, .{ .exec = snapshot });
    return ok;
}

/// Optional hooks customizing the pre/post steps of a policy application.
pub fn Hooks(comptime T: type) type {
    return struct {
        /// Hook run before the inner closure; a returned result short-circuits.
        pre: ?*const fn (*anyopaque, *Execution(T)) anyerror!?common.PolicyResult(T) = null,
        /// Hook transforming the inner closure's result.
        post: ?*const fn (*anyopaque, *Execution(T), common.PolicyResult(T)) anyerror!common.PolicyResult(T) = null,
        /// Failure policy used for classification when no post hook is set.
        failure_policy: ?*const FailurePolicy(T) = null,
    };
}

/// The default Apply template: PreExecute -> inner -> PostExecute.
pub fn baseApply(comptime T: type, allocator: std.mem.Allocator, ctx: *anyopaque, hooks: Hooks(T), inner: Fn(T)) anyerror!Fn(T) {
    const Ctx = struct {
        ctx: *anyopaque,
        hooks: Hooks(T),
        inner: Fn(T),

        fn call(c: *anyopaque, exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            const self: *@This() = @ptrCast(@alignCast(c));
            if (self.hooks.pre) |pre| {
                if (try pre(self.ctx, exec)) |short_circuit| return short_circuit;
            }
            const result = try self.inner.invoke(exec);
            if (self.hooks.post) |post| return post(self.ctx, exec, result);
            if (self.hooks.failure_policy) |fp| return basePost(T, fp, exec, result);
            return result;
        }
    };

    const state = try allocator.create(Ctx);
    state.* = .{ .ctx = ctx, .hooks = hooks, .inner = inner };
    return .{ .ctx = state, .call = Ctx.call };
}
