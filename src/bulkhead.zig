//! Bulkhead policy: limits concurrent executions with a bounded pool of permits.
//! Calls can wait for a free permit up to a configured maximum time.
const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;
const ExecutionEvent = policy.ExecutionEvent;

/// Error returned when no permit is available within the allowed wait.
pub const ErrFull = error.BulkheadFull;

const Waiter = struct {
    id: u64,
    granted: bool = false,
};

/// Configuration for the bulkhead policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Maximum number of permits that can be held concurrently.
        max_concurrency: usize,
        /// Maximum wait in nanoseconds for a permit; 0 fails immediately.
        max_wait: i128 = 0,
        /// Listener notified when no permit is available.
        on_full: ?Listener(ExecutionEvent(T)) = null,
        /// Listener notified when a permit is acquired.
        on_acquired: ?Listener(ExecutionEvent(T)) = null,
        /// Listener notified when a permit is released.
        on_released: ?Listener(ExecutionEvent(T)) = null,
    };
}

/// A counting semaphore with a FIFO waiting queue.
pub fn Bulkhead(comptime T: type) type {
    return struct {
        /// Allocator for waiter records.
        allocator: std.mem.Allocator,
        /// Bulkhead configuration.
        config: Config(T),
        /// Guards concurrent access to permit state.
        mu: std.Io.Mutex = .init,
        /// Number of permits currently held.
        used: usize = 0,
        /// Next ticket id assigned to a waiting caller.
        next_ticket: u64 = 0,
        /// FIFO queue of callers waiting for a permit.
        queue: std.ArrayList(*Waiter),

        /// Creates a bulkhead with the given configuration.
        pub fn init(allocator: std.mem.Allocator, config: Config(T)) anyerror!Bulkhead(T) {
            return .{
                .allocator = allocator,
                .config = config,
                .queue = std.ArrayList(*Waiter).empty,
            };
        }

        /// Frees queued waiter records.
        pub fn deinit(self: *Bulkhead(T)) void {
            self.queue.deinit(self.allocator);
        }

        fn removeWaiter(self: *Bulkhead(T), waiter: *Waiter) void {
            for (self.queue.items, 0..) |item, index| {
                if (item == waiter) {
                    _ = self.queue.orderedRemove(index);
                    return;
                }
            }
        }

        /// Acquires a free permit immediately if none are queued, returning success.
        pub fn tryAcquirePermit(self: *Bulkhead(T)) bool {
            self.mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            defer self.mu.unlock(std.Io.Threaded.global_single_threaded.io());
            if (self.used < self.config.max_concurrency and self.queue.items.len == 0) {
                self.used += 1;
                return true;
            }
            return false;
        }

        /// Acquires a permit, optionally waiting up to `max_wait` and honoring cancellation.
        pub fn acquirePermit(self: *Bulkhead(T), exec: *Execution(T)) anyerror!?Failure {
            const io = exec.shared.runtime.io;
            const clock = exec.shared.runtime.clock;
            const deadline: ?i128 = if (self.config.max_wait > 0) clock.now() + self.config.max_wait else null;

            self.mu.lockUncancelable(io);
            if (self.used < self.config.max_concurrency and self.queue.items.len == 0) {
                self.used += 1;
                self.mu.unlock(io);
                return null;
            }
            if (self.config.max_wait == 0) {
                self.mu.unlock(io);
                return Failure.simple(ErrFull);
            }
            const waiter = try self.allocator.create(Waiter);
            waiter.* = .{ .id = self.next_ticket };
            self.next_ticket += 1;
            try self.queue.append(self.allocator, waiter);
            self.mu.unlock(io);

            while (true) {
                self.mu.lockUncancelable(io);
                const granted = waiter.granted;
                self.mu.unlock(io);
                if (granted) {
                    self.allocator.destroy(waiter);
                    return null;
                }

                if (exec.isCanceled()) {
                    self.mu.lockUncancelable(io);
                    if (!waiter.granted) self.removeWaiter(waiter);
                    const still_granted = waiter.granted;
                    self.mu.unlock(io);
                    if (still_granted) {
                        self.allocator.destroy(waiter);
                        return null;
                    }
                    self.allocator.destroy(waiter);
                    return (exec.canceledResult(io) orelse common.failureResult(T, error.ExecutionCanceled)).failure;
                }

                const now = clock.now();
                if (deadline) |limit| {
                    if (now >= limit) {
                        self.mu.lockUncancelable(io);
                        if (!waiter.granted) self.removeWaiter(waiter);
                        const still_granted = waiter.granted;
                        self.mu.unlock(io);
                        if (still_granted) {
                            self.allocator.destroy(waiter);
                            return null;
                        }
                        self.allocator.destroy(waiter);
                        return Failure.simple(ErrFull);
                    }
                }

                const slice: i128 = if (deadline) |limit| @min(@as(i128, 1_000_000), limit - now) else 1_000_000;
                exec.cancellation.wait(io, slice);
            }
        }

        /// Releases a permit, transferring it to the head waiter if one exists.
        pub fn releasePermit(self: *Bulkhead(T), io: std.Io) void {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            if (self.queue.items.len > 0) {
                const waiter = self.queue.orderedRemove(0);
                waiter.granted = true; // the permit transfers to the head waiter
            } else if (self.used > 0) {
                self.used -= 1;
            }
        }

        /// Returns the number of permits currently held.
        pub fn usedPermits(self: *Bulkhead(T)) usize {
            return self.used;
        }
    };
}

fn Hooks(comptime T: type) type {
    return struct {
        bh: *Bulkhead(T),

        fn pre(ctx: *anyopaque, exec: *Execution(T)) anyerror!?common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            if (try self.bh.acquirePermit(exec)) |err| {
                if (err.is(ErrFull)) {
                    if (self.bh.config.on_full) |listener| {
                        listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(exec.shared.allocator, common.failureResult(T, ErrFull)) });
                    }
                }
                return common.failureResult(T, err.code);
            }
            if (self.bh.config.on_acquired) |listener| {
                listener.call(listener.ctx, .{ .exec = exec });
            }
            return null;
        }

        fn post(ctx: *anyopaque, exec: *Execution(T), result: common.PolicyResult(T)) anyerror!common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            if (self.bh.config.on_released) |listener| listener.call(listener.ctx, .{ .exec = exec });
            self.bh.releasePermit(exec.shared.runtime.io);
            return result;
        }
    };
}

const ExecCtx = struct {
    bh: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const bh: *Bulkhead(T) = @ptrCast(@alignCast(state.bh));
    const hooks = policy.Hooks(T){ .pre = Hooks(T).pre, .post = Hooks(T).post };
    const holder = try state.allocator.create(Hooks(T));
    holder.* = .{ .bh = bh };
    return policy.baseApply(T, state.allocator, holder, hooks, inner);
}

fn Impl(comptime T: type) type {
    return struct {
        bh: Bulkhead(T),

        fn toExecutor(impl: *anyopaque, allocator: std.mem.Allocator) anyerror!PolicyExecutor(T) {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            const state = try allocator.create(ExecCtx);
            state.* = .{ .bh = &self.bh, .allocator = allocator };
            const Wrapper = struct {
                fn f(c: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
                    return apply(T, c, inner);
                }
            };
            return .{ .ctx = state, .vtable = .{ .apply = Wrapper.f } };
        }

        fn destroy(impl: *anyopaque, allocator: std.mem.Allocator) void {
            const self: *Impl(T) = @ptrCast(@alignCast(impl));
            self.bh.deinit();
            allocator.destroy(self);
        }
    };
}

/// Returns the policy virtual table implementing bulkhead behavior.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Builder for constructing bulkhead policies.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator for policy state.
        allocator: std.mem.Allocator,
        /// Configuration being assembled.
        config: Config(T),

        /// Creates a builder with the given maximum concurrency.
        pub fn init(allocator: std.mem.Allocator, max_concurrency: usize) Builder(T) {
            return .{ .allocator = allocator, .config = .{ .max_concurrency = max_concurrency } };
        }

        /// Sets the maximum wait for a permit in nanoseconds.
        pub fn withMaxWaitTime(self: Builder(T), max_wait: i128) Builder(T) {
            var copy = self;
            copy.config.max_wait = max_wait;
            return copy;
        }

        /// Registers a listener notified when no permit is available.
        pub fn onFull(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_full = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Standalone bulkhead handle for code that manages permits directly.
        pub fn buildBulkhead(self: Builder(T)) anyerror!*Bulkhead(T) {
            const bh = try self.allocator.create(Bulkhead(T));
            bh.* = try Bulkhead(T).init(self.allocator, self.config);
            return bh;
        }

        /// Builds the configured bulkhead policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .bh = try Bulkhead(T).init(self.allocator, self.config) };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
