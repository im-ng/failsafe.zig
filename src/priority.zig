//! Priority machinery: maps logical priorities to numeric level bands, tracks the
//! observed level distribution, and calibrates a rejection threshold from registered
//! policies and per-user usage. Heavy users are shed first.

const std = @import("std");
const Clock = @import("runtime.zig").Clock;

/// Logical priority bands that map to numeric level ranges.
pub const Priority = enum(u8) {
    very_low,
    low,
    medium,
    high,
    very_high,
};

/// Inclusive numeric level range `[lower, upper]` for a priority band.
pub const LevelRange = struct { lower: u16, upper: u16 };

/// Returns the numeric level range assigned to a given priority.
pub fn levelRange(priority: Priority) LevelRange {
    return switch (priority) {
        .very_low => .{ .lower = 0, .upper = 99 },
        .low => .{ .lower = 100, .upper = 199 },
        .medium => .{ .lower = 200, .upper = 299 },
        .high => .{ .lower = 300, .upper = 399 },
        .very_high => .{ .lower = 400, .upper = 499 },
    };
}

/// Returns a random level uniformly within the band for `priority`.
pub fn randomLevel(priority: Priority, rng: *std.Random.DefaultPrng) u16 {
    const range = levelRange(priority);
    return range.lower + rng.random().uintLessThan(u16, 100);
}

/// Sliding window of levels. `getLevel(q)` returns the smallest level whose
/// cumulative count reaches `q` of the window.
pub const LevelTracker = struct {
    allocator: std.mem.Allocator,
    mu: std.Io.Mutex = .init,
    /// Ring buffer of recorded levels.
    window: []u16,
    /// Count of occurrences per level (0..499).
    counts: [500]u32 = std.mem.zeroes([500]u32),
    /// Index of the next slot to overwrite in `window`.
    head: usize = 0,
    /// Number of valid entries in the window.
    filled: usize = 0,

    /// Allocates a level tracker with the given sliding window size.
    pub fn init(allocator: std.mem.Allocator, window_size: usize) anyerror!LevelTracker {
        const window = try allocator.alloc(u16, @max(1, window_size));
        @memset(window, 0);
        return .{ .allocator = allocator, .window = window };
    }

    /// Frees the window storage.
    pub fn deinit(self: *LevelTracker) void {
        self.allocator.free(self.window);
    }

    /// Records an observed level into the sliding window.
    pub fn record(self: *LevelTracker, io: std.Io, level: u16) void {
        const bounded = @min(level, 499);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.filled == self.window.len) {
            self.counts[self.window[self.head]] -= 1;
        } else {
            self.filled += 1;
        }
        self.window[self.head] = bounded;
        self.head = (self.head + 1) % self.window.len;
        self.counts[bounded] += 1;
    }

    /// Returns the smallest level whose cumulative count reaches `quantile` of the window.
    pub fn getLevel(self: *LevelTracker, io: std.Io, quantile: f64) u16 {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.filled == 0) return 0;
        const target = @max(1, @as(u32, @intFromFloat(@ceil(@as(f64, @floatFromInt(self.filled)) * quantile))));
        var cumulative: u32 = 0;
        for (self.counts, 0..) |count, level| {
            cumulative += count;
            if (cumulative >= target) return @intCast(level);
        }
        return 499;
    }
};

const UsageStat = struct { total: u64 = 0, samples: u32 = 0 };

const UserEntry = struct {
    id: []u8,
    buckets: [30]UsageStat = std.mem.zeroes([30]UsageStat),
    head: usize = 0,
    head_time: i128,
    last_active: i128,

    fn expire(self: *UserEntry, now: i128, bucket_ns: i128) void {
        if (now < self.head_time) return;
        const steps = @min(self.buckets.len, @as(usize, @intCast(@divFloor(now - self.head_time, bucket_ns))));
        var index: usize = 0;
        while (index < steps) : (index += 1) {
            self.buckets[self.head] = .{};
            self.head = (self.head + 1) % self.buckets.len;
            self.head_time += bucket_ns;
        }
    }

    fn total(self: *UserEntry) u64 {
        var sum: u64 = 0;
        for (self.buckets) |bucket| sum += bucket.total;
        return sum;
    }
};

/// Per-user usage over a sliding window. Higher usage gives a lower level, so
/// heavy users are shed first.
pub const UsageTracker = struct {
    allocator: std.mem.Allocator,
    clock: Clock,
    mu: std.Io.Mutex = .init,
    /// Map of user id to its usage entry.
    users: std.StringHashMap(*UserEntry),
    /// Maximum number of tracked users before eviction.
    max_users: usize,
    /// Total window length in nanoseconds.
    window_ns: i128,
    /// Length of each usage bucket in nanoseconds.
    bucket_ns: i128,

    /// Creates a usage tracker with the given window and user cap.
    pub fn init(allocator: std.mem.Allocator, clock: Clock, window_ns: i128, max_users: usize) UsageTracker {
        return .{
            .allocator = allocator,
            .clock = clock,
            .users = std.StringHashMap(*UserEntry).init(allocator),
            .max_users = max_users,
            .window_ns = window_ns,
            .bucket_ns = @max(1, @divTrunc(window_ns, 30)),
        };
    }

    /// Frees all tracked user entries and the map.
    pub fn deinit(self: *UsageTracker) void {
        var iterator = self.users.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.value_ptr.*.id);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.users.deinit();
    }

    fn getOrCreate(self: *UsageTracker, io: std.Io, user: []const u8) anyerror!*UserEntry {
        if (self.users.get(user)) |entry| return entry;
        const id = try self.allocator.dupe(u8, user);
        const now = self.clock.now();
        const entry = try self.allocator.create(UserEntry);
        entry.* = .{ .id = id, .head_time = @divFloor(now, self.bucket_ns) * self.bucket_ns, .last_active = now };
        try self.users.put(id, entry);
        if (self.users.count() > self.max_users) self.evictOldest(io);
        return entry;
    }

    fn evictOldest(self: *UsageTracker, io: std.Io) void {
        _ = io;
        var oldest: ?*UserEntry = null;
        var iterator = self.users.iterator();
        while (iterator.next()) |entry| {
            if (oldest == null or entry.value_ptr.*.last_active < oldest.?.last_active) {
                oldest = entry.value_ptr.*;
            }
        }
        if (oldest) |victim| {
            _ = self.users.remove(victim.id);
            self.allocator.free(victim.id);
            self.allocator.destroy(victim);
        }
    }

    /// Records usage for `user`, expiring stale buckets first.
    pub fn recordUsage(self: *UsageTracker, io: std.Io, user: []const u8, usage: u64) anyerror!void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = self.clock.now();
        const entry = try self.getOrCreate(io, user);
        entry.expire(now, self.bucket_ns);
        entry.last_active = now;
        entry.buckets[entry.head].total += usage;
        entry.buckets[entry.head].samples += 1;
    }

    /// Evicts users idle longer than twice the window.
    pub fn calibrate(self: *UsageTracker, io: std.Io) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = self.clock.now();
        var iterator = self.users.iterator();
        while (iterator.next()) |entry| {
            const value = entry.value_ptr.*;
            if (now - value.last_active > 2 * self.window_ns) {
                _ = self.users.remove(entry.key_ptr.*);
                self.allocator.free(value.id);
                self.allocator.destroy(value);
            }
        }
    }

    /// Returns the level for `user` within `priority`'s band, biased by relative usage.
    pub fn getLevel(self: *UsageTracker, io: std.Io, user: []const u8, priority: Priority) u16 {
        const range = levelRange(priority);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const entry = self.users.get(user) orelse return range.upper;
        const now = self.clock.now();
        if (now - entry.last_active > self.window_ns) return range.upper;
        const mine = entry.total();
        var rank: usize = 0;
        var total_users: usize = 0;
        var iterator = self.users.iterator();
        while (iterator.next()) |item| {
            total_users += 1;
            if (item.value_ptr.*.total() <= mine) rank += 1;
        }
        if (total_users == 0) return range.upper;
        const quantile = @as(f64, @floatFromInt(rank)) / @as(f64, @floatFromInt(total_users));
        const fairness = 1 - quantile;
        const level = range.lower + @as(u16, @intFromFloat(99.0 * fairness));
        return @min(range.upper, level);
    }
};

/// Event emitted when the rejection threshold changes during calibration.
pub const ThresholdChangedEvent = struct { old: u16, new: u16 };

/// A statistic source registered with a `Prioritizer`; returns a rate in [0, 1].
pub const StatsFn = struct {
    ctx: *anyopaque,
    compute: *const fn (*anyopaque) f64,
};

/// How registered statistics are combined into a single rejection rate.
pub const Combine = enum { sum, weighted_average };

/// Calibrates a rejection threshold from registered policies and a level tracker.
pub const Prioritizer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    /// Observed level distribution used to map rates to levels.
    level_tracker: *LevelTracker,
    /// Optional per-user usage tracker that lowers levels for heavy users.
    usage_tracker: ?*UsageTracker = null,
    /// Registered statistic sources.
    stats: std.ArrayList(StatsFn) = .empty,
    /// How registered statistics are combined.
    combine: Combine = .sum,
    /// Most recently computed rejection rate.
    rejection_rate: f64 = 0,
    /// Most recently computed rejection threshold level.
    threshold: u16 = 0,
    /// Optional listener called when the threshold changes.
    on_changed: ?struct { ctx: *anyopaque, call: *const fn (*anyopaque, ThresholdChangedEvent) void } = null,

    /// Creates a prioritizer bound to a level tracker.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, level_tracker: *LevelTracker) Prioritizer {
        return .{ .allocator = allocator, .io = io, .level_tracker = level_tracker };
    }

    /// Frees the registered statistics list.
    pub fn deinit(self: *Prioritizer) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.stats.deinit(self.allocator);
    }

    /// Attaches a usage tracker used to bias per-user levels.
    pub fn setUsageTracker(self: *Prioritizer, tracker: *UsageTracker) void {
        self.usage_tracker = tracker;
    }

    /// Registers a listener invoked when the threshold changes.
    pub fn onThresholdChanged(self: *Prioritizer, ctx: *anyopaque, listener: *const fn (*anyopaque, ThresholdChangedEvent) void) void {
        self.on_changed = .{ .ctx = ctx, .call = listener };
    }

    /// Registers a statistic source contributing to the rejection rate.
    pub fn register(self: *Prioritizer, stats: StatsFn) anyerror!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.stats.append(self.allocator, stats);
    }

    /// Returns the number of registered statistic sources.
    pub fn registeredPolicies(self: *Prioritizer) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.stats.items.len;
    }

    /// Returns the current rejection rate in [0, 1].
    pub fn rejectionRate(self: *Prioritizer) f64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.rejection_rate;
    }

    /// Returns the current rejection threshold level.
    pub fn rejectionThreshold(self: *Prioritizer) u16 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.threshold;
    }

    /// Records an observed level into the level tracker.
    pub fn recordLevel(self: *Prioritizer, level: u16) void {
        self.level_tracker.record(self.io, level);
    }

    /// Recomputes the rejection rate and threshold from registered statistics.
    pub fn calibrate(self: *Prioritizer) void {
        var total: f64 = 0;
        var count: usize = 0;
        self.mu.lockUncancelable(self.io);
        for (self.stats.items) |stats| {
            total += stats.compute(stats.ctx);
            count += 1;
        }
        self.mu.unlock(self.io);

        const rate: f64 = if (count == 0) 0 else switch (self.combine) {
            .sum => @min(1.0, total),
            .weighted_average => total / @as(f64, @floatFromInt(count)),
        };
        const new_threshold = if (rate > 0) self.level_tracker.getLevel(self.io, rate) else 0;

        self.mu.lockUncancelable(self.io);
        const old = self.threshold;
        self.rejection_rate = rate;
        self.threshold = new_threshold;
        const listener = self.on_changed;
        self.mu.unlock(self.io);

        if (listener) |item| {
            if (old != new_threshold) item.call(item.ctx, .{ .old = old, .new = new_threshold });
        }
        if (self.usage_tracker) |tracker| tracker.calibrate(self.io);
    }
};

/// Handle for a background calibration loop; cancel it when no longer needed.
pub const Calibration = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Stops the calibration loop when set.
    flag: *std.atomic.Value(bool),
    /// Awaited to join the calibration task on cancel.
    future: std.Io.Future(void),

    /// Cancels the calibration loop and frees its flag.
    pub fn cancel(self: *Calibration) void {
        self.flag.store(true, .release);
        _ = self.future.cancel(self.io);
        _ = self.future.await(self.io);
        self.allocator.destroy(self.flag);
    }
};

fn calibrationRun(prioritizer: *Prioritizer, flag: *std.atomic.Value(bool), io: std.Io, interval: i128) void {
    while (!flag.load(.acquire)) {
        std.Io.sleep(io, .{ .nanoseconds = @intCast(interval) }, .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
        if (flag.load(.acquire)) return;
        prioritizer.calibrate();
    }
}

/// Spawns a background loop that calibrates `prioritizer` every `interval` nanoseconds.
pub fn scheduleCalibrations(prioritizer: *Prioritizer, interval: i128) Calibration {
    const flag = try prioritizer.allocator.create(std.atomic.Value(bool));
    flag.* = std.atomic.Value(bool).init(false);
    const Runner = struct {
        fn f(p: *Prioritizer, f_flag: *std.atomic.Value(bool), io: std.Io, ns: i128) void {
            calibrationRun(p, f_flag, io, ns);
        }
    };
    return .{
        .allocator = prioritizer.allocator,
        .io = prioritizer.io,
        .flag = flag,
        .future = prioritizer.io.async(Runner.f, .{ prioritizer, flag, prioritizer.io, interval }),
    };
}
