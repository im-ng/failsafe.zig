//! Environment and time sources available to policies.
//! Clocks hide real versus virtual time behind one interface; `Runtime` bundles
//! the I/O, allocator, clock, and RNG used during execution.

const std = @import("std");

/// A small time interface so tests can use a deterministic, manual clock.
/// Durations are expressed in nanoseconds as i128.
pub const Clock = struct {
    /// Opaque pointer to the concrete clock implementation.
    impl: *anyopaque,
    /// Virtual clocks advance time without blocking and need no futex waits.
    virtual: bool = false,
    /// Operations supplied by the concrete clock.
    vtable: VTable,

    /// Operations of a clock implementation.
    pub const VTable = struct {
        /// Returns the current time in nanoseconds.
        now: *const fn (*anyopaque) i128,
        /// Sleeps for the given nanoseconds using `io`.
        sleep: *const fn (*anyopaque, std.Io, i128) void,
    };

    /// Returns the current time in nanoseconds.
    pub fn now(self: Clock) i128 {
        return self.vtable.now(self.impl);
    }

    /// Sleeps up to `nanoseconds`, using `io`.
    pub fn sleep(self: Clock, io: std.Io, nanoseconds: i128) void {
        self.vtable.sleep(self.impl, io, nanoseconds);
    }
};

/// Clock backed by std.Io's monotonic (`awake`) clock.
pub const RealClock = struct {
    /// I/O implementation used for sleeping.
    io: std.Io,

    /// Returns a `Clock` view of this real-time clock.
    pub fn clock(self: *RealClock) Clock {
        return .{ .impl = @ptrCast(self), .virtual = false, .vtable = .{
            .now = nowImpl,
            .sleep = sleepImpl,
        } };
    }

    fn nowImpl(impl: *anyopaque) i128 {
        const self: *RealClock = @ptrCast(@alignCast(impl));
        return @intCast(std.Io.Timestamp.now(self.io, .awake).nanoseconds);
    }

    fn sleepImpl(_: *anyopaque, io: std.Io, nanoseconds: i128) void {
        if (nanoseconds <= 0) return;
        const duration = std.Io.Duration{ .nanoseconds = @intCast(nanoseconds) };
        // Cancellation is reported through the Execution cancel state, not here.
        std.Io.sleep(io, duration, .awake) catch |err| switch (err) {
            error.Canceled => {},
        };
    }
};

/// Virtual clock: `sleep` advances time without waiting, making delay tests instant.
pub const ManualClock = struct {
    /// Current virtual time in nanoseconds.
    now_ns: i128 = 0,

    /// Returns a `Clock` view of this virtual clock.
    pub fn clock(self: *ManualClock) Clock {
        return .{ .impl = @ptrCast(self), .virtual = true, .vtable = .{
            .now = nowImpl,
            .sleep = sleepImpl,
        } };
    }

    /// Advances virtual time by `nanoseconds`.
    pub fn advance(self: *ManualClock, nanoseconds: i128) void {
        self.now_ns += nanoseconds;
    }

    fn nowImpl(impl: *anyopaque) i128 {
        const self: *ManualClock = @ptrCast(@alignCast(impl));
        return self.now_ns;
    }

    fn sleepImpl(impl: *anyopaque, _: std.Io, nanoseconds: i128) void {
        const self: *ManualClock = @ptrCast(@alignCast(impl));
        if (nanoseconds > 0) self.now_ns += nanoseconds;
    }
};

/// Everything a policy needs from its environment. A copy is stored in each
/// Executor; policies reach it through the active Execution.
pub const Runtime = struct {
    /// I/O implementation used by policies.
    io: std.Io,
    /// Allocator used by policies.
    allocator: std.mem.Allocator,
    /// Clock used for delays and timeouts.
    clock: Clock,
    /// Seeded random number generator.
    rng: std.Random.DefaultPrng,

    /// Builds a `Runtime` from its I/O, allocator, clock, and RNG seed.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, clock: Clock, seed: u64) Runtime {
        return .{
            .io = io,
            .allocator = allocator,
            .clock = clock,
            .rng = std.Random.DefaultPrng.init(seed),
        };
    }

    /// Returns the runtime's random number generator.
    pub fn random(self: *Runtime) std.Random {
        return self.rng.random();
    }
};

/// Number of nanoseconds in one millisecond.
pub const ns_per_ms: i128 = std.time.ns_per_ms;
/// Number of nanoseconds in one second.
pub const ns_per_s: i128 = std.time.ns_per_s;
