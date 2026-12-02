//! Executor: composes policies into a chain and runs user tasks synchronously
//! or asynchronously. Synchronous runs return an `Outcome`; async runs return an
//! `ExecutionResult` that can be awaited or canceled. Listeners observe start,
//! success, and failure events.

const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Outcome = @import("failure.zig").Outcome;
const zero = @import("failure.zig").zero;
const Runtime = @import("runtime.zig").Runtime;
const Shared = @import("execution.zig").Shared;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const Listener = policy.Listener;
const fire = policy.fire;
const ExecutionDoneEvent = policy.ExecutionDoneEvent;
const Fn = policy.Fn;

/// Type-erased task closure: a context pointer plus a call function.
pub fn TaskFn(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        call: *const fn (*anyopaque, ?*Execution(T)) Outcome(T),
    };
}

/// Holds the user function's arguments on the caller's stack for the duration
/// of one synchronous execution.
pub fn Task(comptime T: type, comptime function: anytype, comptime Args: type, comptime require_exec: bool) type {
    const info = @typeInfo(@TypeOf(function)).@"fn";
    const exec_type = *Execution(T);
    const exec_first = info.param_types.len > 0 and info.param_types[0] != null and info.param_types[0].? == exec_type;
    const exec_last = info.param_types.len > 0 and info.param_types[info.param_types.len - 1] != null and info.param_types[info.param_types.len - 1].? == exec_type;
    if (require_exec and !exec_first and !exec_last) @compileError("function must take *Execution(T) as a parameter");

    return struct {
        args: Args,

        pub fn taskFn(self: *@This()) TaskFn(T) {
            return .{ .ctx = @ptrCast(self), .call = call };
        }

        fn call(c: *anyopaque, exec: ?*Execution(T)) Outcome(T) {
            const self: *@This() = @ptrCast(@alignCast(c));
            if (exec_first) return @call(.auto, function, .{exec.?} ++ self.args);
            if (exec_last) return @call(.auto, function, self.args ++ .{exec.?});
            return @call(.auto, function, self.args);
        }
    };
}

/// Handle for a synchronous task result.
pub fn ExecutionResult(comptime T: type) type {
    return struct {
        state: *AsyncState(T),

        pub fn isDone(self: *ExecutionResult(T)) bool {
            return self.state.future.any_future == null;
        }

        pub fn await(self: *ExecutionResult(T)) Outcome(T) {
            const result = self.state.future.await(self.state.io);
            self.destroy();
            return result;
        }

        pub fn cancel(self: *ExecutionResult(T)) Outcome(T) {
            _ = self.state.exec.cancel(self.state.io, common.failureResult(T, error.ExecutionCanceled));
            _ = self.state.future.cancel(self.state.io);
            // Wait for the task to observe cancellation before freeing its arena.
            const task_result = self.state.future.await(self.state.io);
            self.destroy();
            return switch (task_result) {
                .ok => .{ .fail = .{ .code = error.ExecutionCanceled } },
                .fail => task_result,
            };
        }

        fn destroy(self: *ExecutionResult(T)) void {
            self.state.arena.deinit();
            self.state.allocator.destroy(self.state);
        }
    };
}

/// Internal async state: arena, I/O, executor copy, task, execution, and future.
pub fn AsyncState(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        io: std.Io,
        executor: Executor(T),
        task: TaskFn(T),
        exec: *Execution(T),
        future: std.Io.Future(Outcome(T)),
    };
}

fn runAsyncTask(comptime T: type, state: *AsyncState(T)) Outcome(T) {
    // Async tasks cannot propagate Zig errors through the future's result type,
    // so an execution-path allocation failure surfaces as a Failure instead.
    return state.executor.buildAndRun(state.task, state.arena.allocator(), state.exec) catch |err| {
        return .{ .fail = .{ .code = err } };
    };
}

/// Runs a user task through a chain of policies, synchronously or asynchronously.
pub fn Executor(comptime T: type) type {
    return struct {
        runtime: Runtime,
        policies: []const Policy(T),
        owns_policies: bool = false,
        on_done: ?Listener(ExecutionDoneEvent(T)) = null,
        on_success: ?Listener(ExecutionDoneEvent(T)) = null,
        on_failure: ?Listener(ExecutionDoneEvent(T)) = null,

        /// Creates an executor from a runtime and a slice of policies.
        pub fn init(runtime: Runtime, policies: []const Policy(T)) Executor(T) {
            return .{ .runtime = runtime, .policies = policies };
        }

        /// Frees the policy slice if this executor owns it.
        pub fn deinit(self: *Executor(T)) void {
            if (self.owns_policies) self.runtime.allocator.free(self.policies);
        }

        /// Adds an inner policy, returning a new Executor (like Go's Compose).
        /// The returned executor supersedes `self`: when `self` owned its policy
        /// list, the list is freed here so chained compose calls do not leak the
        /// intermediate arrays. Any earlier copy of `self` is invalidated by the
        /// free, so keep composing on the returned value.
        pub fn compose(self: Executor(T), inner: Policy(T)) anyerror!Executor(T) {
            const allocator = self.runtime.allocator;
            const next = try allocator.alloc(Policy(T), self.policies.len + 1);
            @memcpy(next[0..self.policies.len], self.policies);
            next[self.policies.len] = inner;
            if (self.owns_policies) allocator.free(self.policies);
            var copy = self;
            copy.policies = next;
            copy.owns_policies = true;
            return copy;
        }

        /// Registers a listener invoked when the execution finishes (success or failure).
        pub fn onDone(self: Executor(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionDoneEvent(T)) void) Executor(T) {
            var copy = self;
            copy.on_done = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Registers a listener invoked when the execution succeeds.
        pub fn onSuccess(self: Executor(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionDoneEvent(T)) void) Executor(T) {
            var copy = self;
            copy.on_success = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Registers a listener invoked when the execution fails.
        pub fn onFailure(self: Executor(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionDoneEvent(T)) void) Executor(T) {
            var copy = self;
            copy.on_failure = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Runs `function` synchronously, returning its `Outcome`.
        pub fn get(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!Outcome(T) {
            var task = Task(T, function, @TypeOf(args), false){ .args = args };
            return self.execute(task.taskFn());
        }

        /// Runs `function` synchronously; the function receives the `Execution(T)`.
        pub fn getWithExecution(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!Outcome(T) {
            var task = Task(T, function, @TypeOf(args), true){ .args = args };
            return self.execute(task.taskFn());
        }

        /// Runs `function` synchronously, returning the failure (or null on success).
        pub fn run(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!?Failure {
            return switch (try self.get(function, args)) {
                .ok => null,
                .fail => |err| err,
            };
        }

        /// Runs `function` synchronously with the `Execution(T)`, returning its failure.
        pub fn runWithExecution(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!?Failure {
            return switch (try self.getWithExecution(function, args)) {
                .ok => null,
                .fail => |err| err,
            };
        }

        fn taskCall(c: *anyopaque, exec: *Execution(T)) anyerror!common.PolicyResult(T) {
            const task: *TaskFn(T) = @ptrCast(@alignCast(c));
            const outcome = task.call(task.ctx, exec);
            exec.record();
            return switch (outcome) {
                .ok => |value| .{ .value = value, .done = true, .success = true, .success_all = true },
                .fail => |err| .{ .value = zero(T), .failure = err, .done = true, .success = true, .success_all = true },
            };
        }

        fn buildAndRun(self: *Executor(T), task: TaskFn(T), allocator: std.mem.Allocator, exec: *Execution(T)) anyerror!Outcome(T) {
            const task_copy = try allocator.create(TaskFn(T));
            task_copy.* = task;
            var chain = Fn(T){ .ctx = task_copy, .call = taskCall };

            var index = self.policies.len;
            while (index > 0) {
                index -= 1;
                const policy_executor = try self.policies[index].toExecutor(allocator);
                chain = try policy_executor.apply(chain);
            }

            const result = try chain.invoke(exec);
            const event = ExecutionDoneEvent(T){ .value = result.value, .failure = result.failure };
            if (result.success_all) {
                fire(ExecutionDoneEvent(T), self.on_success, event);
            } else if (self.on_failure) |listener| {
                listener.call(listener.ctx, event);
            }
            fire(ExecutionDoneEvent(T), self.on_done, event);

            if (result.failure) |err| return .{ .fail = err };
            return .{ .ok = result.value };
        }

        /// Builds the policy chain and executes it. Mirrors failsafe.Executor.execute.
        /// Allocation failures surface as `error.OutOfMemory`, never as a panic.
        pub fn execute(self: *Executor(T), task: TaskFn(T)) anyerror!Outcome(T) {
            var arena = std.heap.ArenaAllocator.init(self.runtime.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();

            const shared = try allocator.create(Shared(T));
            shared.* = .{ .runtime = &self.runtime, .allocator = allocator, .start = self.runtime.clock.now() };
            const exec = try Execution(T).init(shared, allocator);
            return self.buildAndRun(task, allocator, exec);
        }

        /// Serializes distinct RNG seeds for async execution copies. Without it,
        /// copies made from the same executor state would share identical RNG
        /// state and produce identical jitter sequences.
        var async_serial = std.atomic.Value(u64).init(0);

        fn startAsync(self: *Executor(T), comptime TaskType: type, task: TaskType) anyerror!ExecutionResult(T) {
            const allocator = self.runtime.allocator;
            const state = try allocator.create(AsyncState(T));
            errdefer allocator.destroy(state);
            state.* = .{
                .allocator = allocator,
                .arena = std.heap.ArenaAllocator.init(allocator),
                .io = self.runtime.io,
                .executor = self.*,
                .task = undefined,
                .exec = undefined,
                .future = undefined,
            };
            errdefer state.arena.deinit();
            // Reseed the runtime copy so concurrent executions do not produce
            // correlated jitter. The serial keeps the seed distinct even when two
            // copies are taken from the same executor state.
            const serial = async_serial.fetchAdd(1, .monotonic);
            state.executor.runtime.rng = std.Random.DefaultPrng.init(serial *% 0x9E3779B97F4A7C15);
            const arena = state.arena.allocator();
            const holder = try arena.create(TaskType);
            holder.* = task;
            state.task = .{ .ctx = holder, .call = TaskType.call };
            const shared = try arena.create(Shared(T));
            shared.* = .{ .runtime = &state.executor.runtime, .allocator = arena, .start = self.runtime.clock.now() };
            state.exec = try Execution(T).init(shared, arena);
            const Runner = struct {
                fn f(s: *AsyncState(T)) Outcome(T) {
                    return runAsyncTask(T, s);
                }
            };
            state.future = self.runtime.io.async(Runner.f, .{state});
            return .{ .state = state };
        }

        /// Runs `function` asynchronously, returning an awaitable `ExecutionResult`.
        pub fn getAsync(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!ExecutionResult(T) {
            const TaskType = Task(T, function, @TypeOf(args), false);
            return self.startAsync(TaskType, TaskType{ .args = args });
        }

        /// Alias for `getAsync`; runs `function` asynchronously.
        pub fn runAsync(self: *Executor(T), comptime function: anytype, args: anytype) anyerror!ExecutionResult(T) {
            return self.getAsync(function, args);
        }
    };
}
