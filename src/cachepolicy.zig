//! Cache policy: returns cached results on a key hit and stores successful (or
//! explicitly allowed) results after execution, with hit/miss/cached listeners.
const std = @import("std");
const common = @import("common.zig");
const Failure = @import("failure.zig").Failure;
const Execution = @import("execution.zig").Execution;
const policy = @import("policy.zig");
const Policy = policy.Policy;
const PolicyExecutor = policy.PolicyExecutor;
const Listener = policy.Listener;
const ExecutionEvent = policy.ExecutionEvent;
const ExecutionDoneEvent = policy.ExecutionDoneEvent;

/// A key/value store owned by the caller. The policy does not free it.
pub fn Cache(comptime T: type) type {
    return struct {
        /// Opaque handle to the underlying store.
        impl: *anyopaque,
        /// Operations implemented by the store.
        vtable: VTable,

        /// Function table implemented by a cache store.
        pub const VTable = struct {
            /// Returns the cached value for `key`, or null on a miss.
            get: *const fn (*anyopaque, []const u8) ?T,
            /// Stores `value` under `key`.
            set: *const fn (*anyopaque, []const u8, T) anyerror!void,
        };

        /// Returns the cached value for `key`, or null on a miss.
        pub fn get(self: Cache(T), key: []const u8) ?T {
            return self.vtable.get(self.impl, key);
        }

        /// Stores `value` under `key` in the cache.
        pub fn set(self: Cache(T), key: []const u8, value: T) anyerror!void {
            try self.vtable.set(self.impl, key, value);
        }
    };
}

/// A simple string-keyed cache backed by a hash map.
pub fn StringCache(comptime T: type) type {
    return struct {
        /// Allocator for duplicated keys and the map.
        allocator: std.mem.Allocator,
        /// Map holding the cached values.
        map: std.StringHashMap(T),

        /// Creates an empty cache using `allocator`.
        pub fn init(allocator: std.mem.Allocator) StringCache(T) {
            return .{ .allocator = allocator, .map = std.StringHashMap(T).init(allocator) };
        }

        /// Frees all keys and the underlying map.
        pub fn deinit(self: *StringCache(T)) void {
            var iterator = self.map.iterator();
            while (iterator.next()) |entry| self.allocator.free(entry.key_ptr.*);
            self.map.deinit();
        }

        /// Returns a `Cache` view backed by this string cache.
        pub fn cache(self: *StringCache(T)) Cache(T) {
            return .{ .impl = @ptrCast(self), .vtable = .{
                .get = getImpl,
                .set = setImpl,
            } };
        }

        fn getImpl(impl: *anyopaque, key: []const u8) ?T {
            const self: *StringCache(T) = @ptrCast(@alignCast(impl));
            return self.map.get(key);
        }

        fn setImpl(impl: *anyopaque, key: []const u8, value: T) anyerror!void {
            const self: *StringCache(T) = @ptrCast(@alignCast(impl));
            if (self.map.getPtr(key)) |slot| {
                slot.* = value;
                return;
            }
            const owned = try self.allocator.dupe(u8, key);
            try self.map.put(owned, value);
        }
    };
}

/// Callback computing the cache key for an execution.
pub fn KeyFn(comptime T: type) type {
    return struct {
        /// Opaque state passed to the callback.
        ctx: *anyopaque,
        /// Returns the key used to look up and store the result.
        call: *const fn (*anyopaque, *Execution(T)) []const u8,
    };
}

fn Condition(comptime T: type) type {
    return struct {
        ctx: *anyopaque,
        matches: *const fn (*anyopaque, T, ?Failure) bool,
    };
}

/// Configuration for the cache policy.
pub fn Config(comptime T: type) type {
    return struct {
        /// Store used to read and write cached results.
        cache: Cache(T),
        /// Static key used when no `key_func` is set.
        key: []const u8 = "",
        /// Optional callback computing the key per execution.
        key_func: ?KeyFn(T) = null,
        /// Conditions deciding which results are cached; empty means successes only.
        conditions: []const Condition(T) = &.{},
        /// Whether the policy frees `conditions` on destruction.
        owns_conditions: bool = false,
        /// Listener called with the value on a cache hit.
        on_hit: ?Listener(ExecutionDoneEvent(T)) = null,
        /// Listener called when the key is not cached.
        on_miss: ?Listener(ExecutionEvent(T)) = null,
        /// Listener called after a result is stored.
        on_cached: ?Listener(ExecutionEvent(T)) = null,
    };
}

fn cacheKey(comptime T: type, cfg: *const Config(T), exec: *Execution(T)) []const u8 {
    if (cfg.key_func) |key_fn| return key_fn.call(key_fn.ctx, exec);
    return cfg.key;
}

fn shouldCache(comptime T: type, cfg: *const Config(T), value: T, failure: ?Failure) bool {
    if (cfg.conditions.len == 0) return failure == null;
    for (cfg.conditions) |condition| {
        if (condition.matches(condition.ctx, value, failure)) return true;
    }
    return false;
}

fn Hooks(comptime T: type) type {
    return struct {
        cfg: *Config(T),

        fn pre(ctx: *anyopaque, exec: *Execution(T)) anyerror!?common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            const cfg = self.cfg;
            const key = cacheKey(T, cfg, exec);
            if (cfg.cache.get(key)) |value| {
                const result = common.PolicyResult(T){
                    .value = value,
                    .done = true,
                    .success = true,
                    .success_all = true,
                };
                if (cfg.on_hit) |listener| {
                    listener.call(listener.ctx, .{ .value = value, .failure = null });
                }
                return result;
            }
            if (cfg.on_miss) |listener| listener.call(listener.ctx, .{ .exec = exec });
            return null;
        }

        fn post(ctx: *anyopaque, exec: *Execution(T), result: common.PolicyResult(T)) anyerror!common.PolicyResult(T) {
            const self: *Hooks(T) = @ptrCast(@alignCast(ctx));
            const cfg = self.cfg;
            if (!shouldCache(T, cfg, result.value, result.failure)) return result;
            try cfg.cache.set(cacheKey(T, cfg, exec), result.value);
            if (cfg.on_cached) |listener| {
                listener.call(listener.ctx, .{ .exec = try exec.copyWithResult(exec.shared.allocator, result) });
            }
            return result;
        }
    };
}

const ExecCtx = struct {
    cfg: *anyopaque,
    allocator: std.mem.Allocator,
};

fn apply(comptime T: type, ctx: *anyopaque, inner: policy.Fn(T)) anyerror!policy.Fn(T) {
    const state: *ExecCtx = @ptrCast(@alignCast(ctx));
    const cfg: *Config(T) = @ptrCast(@alignCast(state.cfg));
    const holder = try state.allocator.create(Hooks(T));
    holder.* = .{ .cfg = cfg };
    return policy.baseApply(T, state.allocator, holder, .{
        .pre = Hooks(T).pre,
        .post = Hooks(T).post,
    }, inner);
}

fn Impl(comptime T: type) type {
    return struct {
        cfg: Config(T),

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
            if (self.cfg.owns_conditions) allocator.free(self.cfg.conditions);
            allocator.destroy(self);
        }
    };
}

/// Returns the policy vtable used to build cache policy executors.
pub fn vtable(comptime T: type) Policy(T).VTable {
    return .{ .to_executor = Impl(T).toExecutor, .destroy = Impl(T).destroy };
}

/// Fluent builder for a cache policy.
pub fn Builder(comptime T: type) type {
    return struct {
        /// Allocator used for conditions and internal state.
        allocator: std.mem.Allocator,
        /// Configuration being assembled.
        config: Config(T),
        /// Whether a previously allocated conditions slice is owned by this builder.
        owns_conditions: bool = false,

        /// Creates a builder that reads and writes through `cache`.
        pub fn init(allocator: std.mem.Allocator, cache: Cache(T)) Builder(T) {
            return .{ .allocator = allocator, .config = .{ .cache = cache } };
        }

        /// Sets the static key used for executions.
        pub fn withKey(self: Builder(T), key: []const u8) Builder(T) {
            var copy = self;
            copy.config.key = key;
            return copy;
        }

        /// Sets a callback computing the key per execution.
        pub fn withKeyFunc(self: Builder(T), ctx: *anyopaque, call: *const fn (*anyopaque, *Execution(T)) []const u8) Builder(T) {
            var copy = self;
            copy.config.key_func = .{ .ctx = ctx, .call = call };
            return copy;
        }

        /// Adds a condition deciding whether a result should be cached.
        pub fn cacheIf(self: Builder(T), ctx: *anyopaque, matches: *const fn (*anyopaque, T, ?Failure) bool) anyerror!Builder(T) {
            var copy = self;
            const next = try self.allocator.alloc(Condition(T), self.config.conditions.len + 1);
            @memcpy(next[0..self.config.conditions.len], self.config.conditions);
            next[self.config.conditions.len] = .{ .ctx = ctx, .matches = matches };
            copy.config.conditions = next;
            copy.config.owns_conditions = true;
            copy.owns_conditions = true;
            if (self.owns_conditions) self.allocator.free(self.config.conditions);
            return copy;
        }

        /// Registers a listener called with the value on a cache hit.
        pub fn onCacheHit(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionDoneEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_hit = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Registers a listener called when a key is not cached.
        pub fn onCacheMiss(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_miss = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Registers a listener called after a result is stored.
        pub fn onResultCached(self: Builder(T), ctx: *anyopaque, listener: *const fn (*anyopaque, ExecutionEvent(T)) void) Builder(T) {
            var copy = self;
            copy.config.on_cached = .{ .ctx = ctx, .call = listener };
            return copy;
        }

        /// Builds the configured cache policy.
        pub fn build(self: Builder(T)) anyerror!Policy(T) {
            const impl = try self.allocator.create(Impl(T));
            impl.* = .{ .cfg = self.config };
            const Static = struct {
                const vt = vtable(T);
            };
            return .{ .impl = impl, .vtable = Static.vt };
        }
    };
}
