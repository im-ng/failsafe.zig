//! Execution: the per-attempt context threaded through all policies.
//! Execution copies share atomic counters via `Shared` but own independent
//! cancellation state, mirroring Go's child contexts for timeouts and hedges.

const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Runtime = @import("runtime.zig").Runtime;

/// State shared by all execution copies (counters, start time, last cancel result).
pub fn Shared(comptime T: type) type {
    return struct {
        /// Guards shared mutable state below.
        mu: std.Io.Mutex = .init,
        /// Environment (I/O, allocator, clock, RNG) for this execution.
        runtime: *Runtime,
        /// Arena owned by the current execution; all per-execution allocations use it.
        allocator: std.mem.Allocator,
        /// Wall-clock time when the execution started, in nanoseconds.
        start: i128,

        /// Number of attempts started (initial + retries).
        attempts: std.atomic.Value(u64) = .init(1),
        /// Number of retries performed so far.
        retries: std.atomic.Value(u64) = .init(0),
        /// Number of hedge attempts started so far.
        hedges: std.atomic.Value(u64) = .init(0),
        /// Number of executions that have completed.
        executions: std.atomic.Value(u64) = .init(0),

        /// Written by whichever execution copy cancels first; guarded by `mu`.
        canceled_result: ?common.PolicyResult(T) = null,
    };
}

/// Cancellation state of one execution copy. Copies made for timeout/hedges get a
/// fresh instance, exactly like Go's child contexts; listener snapshots share it.
pub fn Cancellation(comptime T: type) type {
    return struct {
        shared: *Shared(T),
        mu: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        /// 0 = running, 1 = canceled without result, 2 = canceled with result.
        state: std.atomic.Value(u8) = .init(0),

        /// Creates cancellation state bound to the shared execution state.
        pub fn init(shared: *Shared(T)) Cancellation(T) {
            return .{ .shared = shared };
        }

        /// Returns true if this copy has been canceled.
        pub fn isCanceled(self: *Cancellation(T)) bool {
            return self.state.load(.acquire) != 0;
        }

        /// First canceller wins; the stored result is shared with parent copies.
        pub fn cancel(self: *Cancellation(T), io: std.Io, result: ?common.PolicyResult(T)) bool {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.state.load(.acquire) != 0) return false;
            if (result) |r| {
                self.shared.mu.lockUncancelable(io);
                self.shared.canceled_result = r;
                self.shared.mu.unlock(io);
                self.state.store(2, .release);
            } else {
                self.state.store(1, .release);
            }
            self.cond.broadcast(io);
            return true;
        }

        /// Returns the shared cancel result, or a synthetic canceled failure if none.
        pub fn canceledResult(self: *Cancellation(T), io: std.Io) ?common.PolicyResult(T) {
            if (!self.isCanceled()) return null;
            self.shared.mu.lockUncancelable(io);
            defer self.shared.mu.unlock(io);
            if (self.shared.canceled_result) |r| return r;
            return common.failureResult(T, error.ExecutionCanceled);
        }

        /// Clears the shared cancel result so a later retry can proceed.
        pub fn clearResult(self: *Cancellation(T), io: std.Io) void {
            self.shared.mu.lockUncancelable(io);
            defer self.shared.mu.unlock(io);
            self.shared.canceled_result = null;
        }

        /// Waits on the condition for up to `nanoseconds`, returning early on cancel.
        /// The virtual clock advances time without blocking, keeping tests instant.
        pub fn wait(self: *Cancellation(T), io: std.Io, nanoseconds: i128) void {
            const clock = self.shared.runtime.clock;
            if (clock.virtual) {
                clock.sleep(io, nanoseconds);
                return;
            }
            const slice: i128 = @min(nanoseconds, std.time.ns_per_s);
            const timeout = std.Io.Timeout{ .duration = .{
                .raw = .{ .nanoseconds = @intCast(slice) },
                .clock = .awake,
            } };
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.state.load(.acquire) != 0) return;
            // Timeout and cancel are both observed through the state check above.
            self.cond.waitTimeout(io, &self.mu, timeout) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
    };
}

/// One execution attempt. Copies share counters but own their cancellation state.
pub fn Execution(comptime T: type) type {
    return struct {
        shared: *Shared(T),
        cancellation: *Cancellation(T),
        attempt_start: i128,
        is_hedge: bool = false,
        last_value: T,
        last_failure: ?Failure = null,

        /// Allocates an execution with fresh cancellation state.
        pub fn init(shared: *Shared(T), allocator: std.mem.Allocator) anyerror!*Execution(T) {
            const cancellation = try allocator.create(Cancellation(T));
            cancellation.* = Cancellation(T).init(shared);
            const self = try allocator.create(Execution(T));
            self.* = .{
                .shared = shared,
                .cancellation = cancellation,
                .attempt_start = shared.start,
                .last_value = std.mem.zeroes(T),
            };
            return self;
        }

        /// Shallow copy: listener snapshots share cancellation, like Go's copy().
        fn clone(self: *Execution(T)) anyerror!*Execution(T) {
            const copy = try self.shared.allocator.create(Execution(T));
            copy.* = self.*;
            return copy;
        }

        /// Fresh cancellation state for timeout and hedge child executions.
        fn cloneChild(self: *Execution(T)) anyerror!*Execution(T) {
            const copy = try self.clone();
            const cancellation = try self.shared.allocator.create(Cancellation(T));
            cancellation.* = Cancellation(T).init(self.shared);
            copy.cancellation = cancellation;
            return copy;
        }

        /// Returns the number of attempts started so far.
        pub fn attempts(self: *const Execution(T)) u64 {
            return self.shared.attempts.load(.monotonic);
        }
        /// Returns the number of retries performed so far.
        pub fn retries(self: *const Execution(T)) u64 {
            return self.shared.retries.load(.monotonic);
        }
        /// Returns the number of hedge attempts started so far.
        pub fn hedges(self: *const Execution(T)) u64 {
            return self.shared.hedges.load(.monotonic);
        }
        /// Returns the number of executions that have completed.
        pub fn executions(self: *const Execution(T)) u64 {
            return self.shared.executions.load(.monotonic);
        }
        /// Returns the execution start time in nanoseconds.
        pub fn startTime(self: *const Execution(T)) i128 {
            return self.shared.start;
        }
        /// Returns elapsed time since the execution started, in nanoseconds.
        pub fn elapsedTime(self: *const Execution(T)) i128 {
            return self.shared.runtime.clock.now() - self.shared.start;
        }
        /// Returns the start time of the current attempt, in nanoseconds.
        pub fn attemptStartTime(self: *const Execution(T)) i128 {
            return self.attempt_start;
        }
        /// Returns elapsed time since the current attempt started, in nanoseconds.
        pub fn elapsedAttemptTime(self: *const Execution(T)) i128 {
            return self.shared.runtime.clock.now() - self.attempt_start;
        }
        /// Returns true for the very first attempt.
        pub fn isFirstAttempt(self: *const Execution(T)) bool {
            return self.attempts() == 1;
        }
        /// Returns true for any attempt after the first.
        pub fn isRetry(self: *const Execution(T)) bool {
            return self.attempts() > 1;
        }
        /// Returns true if this is a hedge attempt.
        pub fn isHedge(self: *const Execution(T)) bool {
            return self.is_hedge;
        }
        /// Returns the value produced by the last attempt.
        pub fn lastResult(self: *const Execution(T)) T {
            return self.last_value;
        }
        /// Returns the failure from the last attempt, or a canceled failure.
        pub fn lastError(self: *const Execution(T)) ?Failure {
            if (self.last_failure) |f| return f;
            if (self.isCanceled()) return Failure.simple(error.ExecutionCanceled);
            return null;
        }
        /// Returns true if this execution has been canceled.
        pub fn isCanceled(self: *const Execution(T)) bool {
            return self.cancellation.isCanceled();
        }
        /// Returns the shared cancel result, if any.
        pub fn canceledResult(self: *Execution(T), io: std.Io) ?common.PolicyResult(T) {
            return self.cancellation.canceledResult(io);
        }
        /// Cancels this execution, optionally storing a result.
        pub fn cancel(self: *Execution(T), io: std.Io, result: ?common.PolicyResult(T)) bool {
            return self.cancellation.cancel(io, result);
        }

        /// Records the last value/failure, returning any pending cancel result.
        pub fn recordResult(self: *Execution(T), io: std.Io, result: common.PolicyResult(T)) ?common.PolicyResult(T) {
            self.shared.mu.lockUncancelable(io);
            defer self.shared.mu.unlock(io);
            if (self.isCanceled()) {
                if (self.shared.canceled_result) |r| return r;
                return common.failureResult(T, error.ExecutionCanceled);
            }
            self.last_value = result.value;
            self.last_failure = result.failure;
            return null;
        }

        /// Starts the next attempt, bumping attempt/retry counters. Returns cancel result.
        pub fn initializeRetry(self: *Execution(T), io: std.Io) ?common.PolicyResult(T) {
            self.shared.mu.lockUncancelable(io);
            defer self.shared.mu.unlock(io);
            if (self.isCanceled()) {
                if (self.shared.canceled_result) |r| return r;
                return common.failureResult(T, error.ExecutionCanceled);
            }
            _ = self.shared.attempts.fetchAdd(1, .monotonic);
            if (self.attempts() > 1) _ = self.shared.retries.fetchAdd(1, .monotonic);
            self.attempt_start = self.shared.runtime.clock.now();
            self.shared.canceled_result = null;
            return null;
        }

        /// Increments the completed-execution counter.
        pub fn record(self: *Execution(T)) void {
            _ = self.shared.executions.fetchAdd(1, .monotonic);
        }

        /// Copies this execution, attaching the supplied result's value/failure.
        pub fn copyWithResult(self: *Execution(T), allocator: std.mem.Allocator, result: common.PolicyResult(T)) anyerror!*Execution(T) {
            _ = allocator;
            const copy = try self.clone();
            copy.last_value = result.value;
            copy.last_failure = result.failure;
            return copy;
        }

        /// Copies with fresh cancellation state for a child (timeout) execution.
        pub fn copyForCancellable(self: *Execution(T), allocator: std.mem.Allocator) anyerror!*Execution(T) {
            _ = allocator;
            return self.cloneChild();
        }

        /// Copies with fresh cancellation state and bumps hedge counters.
        pub fn copyForHedge(self: *Execution(T), allocator: std.mem.Allocator) anyerror!*Execution(T) {
            _ = allocator;
            const copy = try self.cloneChild();
            copy.is_hedge = true;
            copy.attempt_start = self.shared.runtime.clock.now();
            _ = self.shared.attempts.fetchAdd(1, .monotonic);
            _ = self.shared.hedges.fetchAdd(1, .monotonic);
            return copy;
        }

        /// Sleeps up to `nanoseconds`, waking early when this copy is canceled.
        pub fn sleepOrCancel(self: *Execution(T), io: std.Io, nanoseconds: i128) ?common.PolicyResult(T) {
            if (self.isCanceled()) return self.canceledResult(io);
            if (nanoseconds <= 0) return null;
            const clock = self.shared.runtime.clock;
            const deadline = clock.now() + nanoseconds;
            while (true) {
                if (self.isCanceled()) return self.canceledResult(io);
                const remaining = deadline - clock.now();
                if (remaining <= 0) return null;
                self.cancellation.wait(io, remaining);
            }
        }
    };
}
