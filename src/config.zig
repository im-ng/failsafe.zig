//! Policy chains loaded from JSON with environment-variable overrides.
//! JSON defines the chain (array order = outermost first); `FAILSAFE_<TYPE>_<FIELD>`
//! variables override individual scalar fields on the first spec of each type.
//! Function pointers (listeners, delay functions), budgets, and custom error codes
//! stay in code.

const std = @import("std");
const Clock = @import("runtime.zig").Clock;
const policy_mod = @import("policy.zig");
const Policy = policy_mod.Policy;
const retrypolicy = @import("retrypolicy.zig");
const fallback = @import("fallback.zig");
const timeout = @import("timeout.zig");
const circuitbreaker = @import("circuitbreaker.zig");
const bulkhead = @import("bulkhead.zig");
const ratelimiter = @import("ratelimiter.zig");
const hedgepolicy = @import("hedgepolicy.zig");
const budget_mod = @import("budget.zig");
const failsafehttp = @import("failsafehttp.zig");
const adaptivelimiter = @import("adaptivelimiter.zig");

/// Lookup for environment overrides; the returned slice must stay valid until the next call.
pub const EnvSource = struct {
    ctx: *anyopaque,
    get: *const fn (*anyopaque, name: []const u8) ?[]const u8,
};

/// Env source reading the real process environment; pass `init.environ_map`.
pub fn environMapSource(map: *std.process.Environ.Map) EnvSource {
    const Impl = struct {
        fn get(ctx: *anyopaque, name: []const u8) ?[]const u8 {
            const self: *std.process.Environ.Map = @ptrCast(@alignCast(ctx));
            return self.get(name);
        }
    };
    return .{ .ctx = @ptrCast(map), .get = Impl.get };
}

/// Env source backed by a caller-owned name/value map (handy for tests).
pub fn mapEnvSource(map: *std.StringHashMap([]const u8)) EnvSource {
    const Impl = struct {
        fn get(ctx: *anyopaque, name: []const u8) ?[]const u8 {
            const self: *std.StringHashMap([]const u8) = @ptrCast(@alignCast(ctx));
            return self.get(name);
        }
    };
    return .{ .ctx = @ptrCast(map), .get = Impl.get };
}

/// Built policies plus the allocations they reference; free with `deinit`.
pub fn Loaded(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        /// Built policies, outermost first; pass to `Executor.init` as-is.
        policies: []Policy(T),
        /// Slices of error codes referenced by policies, freed by `deinit`.
        code_slices: std.ArrayList([]const anyerror) = .empty,

        /// Frees the policy slice, every policy, and referenced error-code slices.
        pub fn deinit(self: *Loaded(T)) void {
            for (self.policies) |p| {
                p.deinit(self.allocator);
            }
            self.allocator.free(self.policies);
            for (self.code_slices.items) |slice| {
                self.allocator.free(slice);
            }
            self.code_slices.deinit(self.allocator);
        }
    };
}

/// Parses a JSON chain and builds its policies. Array order is outermost first.
/// Env overrides apply to the first spec of each policy type.
pub fn load(comptime T: type, allocator: std.mem.Allocator, clock: Clock, json_text: []const u8, env: ?EnvSource) anyerror!Loaded(T) {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.ExpectedPolicyArray;

    var seen = std.ArrayList([]const u8).empty;
    defer seen.deinit(allocator);

    var code_slices = std.ArrayList([]const anyerror).empty;
    errdefer {
        for (code_slices.items) |slice| allocator.free(slice);
        code_slices.deinit(allocator);
    }

    const specs = parsed.value.array.items;
    const policies = try allocator.alloc(Policy(T), specs.len);
    errdefer allocator.free(policies);
    var built: usize = 0;
    errdefer {
        for (policies[0..built]) |p| p.deinit(allocator);
    }

    for (specs, 0..) |item, index| {
        if (item != .object) return error.ExpectedPolicyObject;
        const obj = item.object;
        const type_value = obj.get("type") orelse return error.MissingPolicyType;
        if (type_value != .string) return error.InvalidFieldValue;
        const type_name = type_value.string;
        var first_of_type = true;
        for (seen.items) |name| {
            if (std.mem.eql(u8, name, type_name)) first_of_type = false;
        }
        if (first_of_type) try seen.append(allocator, type_name);
        policies[index] = try buildPolicy(T, allocator, clock, type_name, obj, if (first_of_type) env else null, &code_slices);
        built = index + 1;
    }

    return .{ .allocator = allocator, .policies = policies, .code_slices = code_slices };
}

const KnownCode = struct { name: []const u8, code: anyerror };

const known_codes = [_]KnownCode{
    .{ .name = "TimeoutExceeded", .code = timeout.ErrExceeded },
    .{ .name = "RetriesExceeded", .code = retrypolicy.ErrRetriesExceeded },
    .{ .name = "LimitExceeded", .code = adaptivelimiter.ErrExceeded },
    .{ .name = "WaitExceeded", .code = adaptivelimiter.ErrWaitExceeded },
    .{ .name = "RateLimitExceeded", .code = ratelimiter.ErrExceeded },
    .{ .name = "BulkheadFull", .code = bulkhead.ErrFull },
    .{ .name = "CircuitBreakerOpen", .code = circuitbreaker.ErrOpen },
    .{ .name = "BudgetExceeded", .code = budget_mod.ErrExceeded },
    .{ .name = "HttpStatus", .code = failsafehttp.ErrStatus },
    .{ .name = "ExecutionCanceled", .code = error.ExecutionCanceled },
};

/// Maps a known error-code name (as used in JSON) to its error value.
pub fn codeFromName(name: []const u8) ?anyerror {
    for (known_codes) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.code;
    }
    return null;
}

fn appendUpper(buf: []u8, n: *usize, text: []const u8) void {
    for (text) |c| {
        if (n.* >= buf.len) return;
        buf[n.*] = std.ascii.toUpper(c);
        n.* += 1;
    }
}

fn envValue(env: EnvSource, prefix: []const u8, field: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    appendUpper(buf, &n, "FAILSAFE_");
    appendUpper(buf, &n, prefix);
    appendUpper(buf, &n, "_");
    appendUpper(buf, &n, field);
    return env.get(env.ctx, buf[0..n]);
}

fn getOptI64(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!?i64 {
    var buf: [96]u8 = undefined;
    if (env) |src| {
        if (envValue(src, prefix, field, &buf)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            return std.fmt.parseInt(i64, trimmed, 10) catch error.InvalidEnvValue;
        }
    }
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (f >= -9.2e18 and f <= 9.2e18) @as(i64, @intFromFloat(f)) else error.InvalidFieldValue,
        .string, .number_string => |s| std.fmt.parseInt(i64, s, 10) catch error.InvalidFieldValue,
        else => error.InvalidFieldValue,
    };
}

fn getOptUsize(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!?usize {
    const v = (try getOptI64(obj, env, prefix, field)) orelse return null;
    if (v < 0) return error.InvalidFieldValue;
    return @intCast(v);
}

fn getOptF64(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!?f64 {
    var buf: [96]u8 = undefined;
    if (env) |src| {
        if (envValue(src, prefix, field, &buf)) |raw| {
            return std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t")) catch error.InvalidEnvValue;
        }
    }
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch error.InvalidFieldValue,
        else => error.InvalidFieldValue,
    };
}

fn getOptBool(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!?bool {
    var buf: [96]u8 = undefined;
    if (env) |src| {
        if (envValue(src, prefix, field, &buf)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (std.ascii.eqlIgnoreCase(trimmed, "true") or std.mem.eql(u8, trimmed, "1") or
                std.ascii.eqlIgnoreCase(trimmed, "yes") or std.ascii.eqlIgnoreCase(trimmed, "on")) return true;
            if (std.ascii.eqlIgnoreCase(trimmed, "false") or std.mem.eql(u8, trimmed, "0") or
                std.ascii.eqlIgnoreCase(trimmed, "no") or std.ascii.eqlIgnoreCase(trimmed, "off")) return false;
            return error.InvalidEnvValue;
        }
    }
    const v = obj.get(field) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => error.InvalidFieldValue,
    };
}

/// Reads `field_ms` or `field_ns` (env first, then JSON) as nanoseconds.
fn getOptDurNs(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!?i128 {
    var fbuf: [80]u8 = undefined;
    var nbuf: [96]u8 = undefined;
    if (env) |src| {
        const ms_field = std.fmt.bufPrint(&fbuf, "{s}_ms", .{field}) catch return error.InvalidFieldValue;
        if (envValue(src, prefix, ms_field, &nbuf)) |raw| {
            const ms = std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t"), 10) catch return error.InvalidEnvValue;
            return @as(i128, ms) * std.time.ns_per_ms;
        }
    }
    var fbuf2: [80]u8 = undefined;
    if (env) |src| {
        const ns_field = std.fmt.bufPrint(&fbuf2, "{s}_ns", .{field}) catch return error.InvalidFieldValue;
        if (envValue(src, prefix, ns_field, &nbuf)) |raw| {
            return std.fmt.parseInt(i128, std.mem.trim(u8, raw, " \t"), 10) catch error.InvalidEnvValue;
        }
    }
    const json_ms_field = std.fmt.bufPrint(&fbuf, "{s}_ms", .{field}) catch return error.InvalidFieldValue;
    if (obj.get(json_ms_field)) |v| {
        const ms: i64 = switch (v) {
            .integer => |i| i,
            .float => |f| if (f >= -9.2e18 and f <= 9.2e18) @as(i64, @intFromFloat(f)) else return error.InvalidFieldValue,
            .string, .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidFieldValue,
            else => return error.InvalidFieldValue,
        };
        return @as(i128, ms) * std.time.ns_per_ms;
    }
    const json_ns_field = std.fmt.bufPrint(&fbuf2, "{s}_ns", .{field}) catch return error.InvalidFieldValue;
    if (obj.get(json_ns_field)) |v| {
        return switch (v) {
            .integer => |i| @as(i128, i),
            .float => |f| if (f >= -1e28 and f <= 1e28) @as(i128, @intFromFloat(f)) else error.InvalidFieldValue,
            .string, .number_string => |s| std.fmt.parseInt(i128, s, 10) catch error.InvalidFieldValue,
            else => error.InvalidFieldValue,
        };
    }
    return null;
}

fn getReqI64(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!i64 {
    return (try getOptI64(obj, env, prefix, field)) orelse error.MissingField;
}

fn getReqUsize(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!usize {
    return (try getOptUsize(obj, env, prefix, field)) orelse error.MissingField;
}

fn getReqDurNs(obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8) anyerror!i128 {
    return (try getOptDurNs(obj, env, prefix, field)) orelse error.MissingField;
}

/// Reads an error-code list from JSON (array or CSV string) or a CSV env var.
fn getCodeList(allocator: std.mem.Allocator, obj: std.json.ObjectMap, env: ?EnvSource, prefix: []const u8, field: []const u8, code_slices: *std.ArrayList([]const anyerror)) anyerror![]const anyerror {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(allocator);
    var handled = false;
    var nbuf: [96]u8 = undefined;
    if (env) |src| {
        if (envValue(src, prefix, field, &nbuf)) |raw| {
            handled = true;
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |piece| {
                const trimmed = std.mem.trim(u8, piece, " \t");
                if (trimmed.len > 0) try names.append(allocator, trimmed);
            }
        }
    }
    if (!handled) {
        if (obj.get(field)) |v| {
            handled = true;
            switch (v) {
                .array => for (v.array.items) |item| {
                    if (item != .string) return error.InvalidFieldValue;
                    try names.append(allocator, item.string);
                },
                .string, .number_string => |s| {
                    var it = std.mem.splitScalar(u8, s, ',');
                    while (it.next()) |piece| {
                        const trimmed = std.mem.trim(u8, piece, " \t");
                        if (trimmed.len > 0) try names.append(allocator, trimmed);
                    }
                },
                else => return error.InvalidFieldValue,
            }
        }
    }
    if (!handled) return &.{};
    const codes = try allocator.alloc(anyerror, names.items.len);
    for (names.items, 0..) |name, i| {
        codes[i] = codeFromName(name) orelse return error.UnknownErrorCode;
    }
    try code_slices.append(allocator, codes);
    return codes;
}

fn buildPolicy(comptime T: type, allocator: std.mem.Allocator, clock: Clock, type_name: []const u8, obj: std.json.ObjectMap, env: ?EnvSource, code_slices: *std.ArrayList([]const anyerror)) anyerror!Policy(T) {
    if (std.mem.eql(u8, type_name, "retry")) return buildRetry(T, allocator, obj, env, code_slices);
    if (std.mem.eql(u8, type_name, "fallback")) return buildFallback(T, allocator, obj, env);
    if (std.mem.eql(u8, type_name, "timeout")) return buildTimeout(T, allocator, obj, env);
    if (std.mem.eql(u8, type_name, "circuitbreaker")) return buildCircuitBreaker(T, allocator, clock, obj, env, code_slices);
    if (std.mem.eql(u8, type_name, "bulkhead")) return buildBulkhead(T, allocator, obj, env);
    if (std.mem.eql(u8, type_name, "ratelimiter")) return buildRateLimiter(T, allocator, clock, obj, env);
    if (std.mem.eql(u8, type_name, "hedge")) return buildHedge(T, allocator, clock, obj, env);
    return error.UnknownPolicyType;
}

fn buildRetry(comptime T: type, allocator: std.mem.Allocator, obj: std.json.ObjectMap, env: ?EnvSource, code_slices: *std.ArrayList([]const anyerror)) anyerror!Policy(T) {
    const prefix = "RETRY";
    var b = retrypolicy.Builder(T).init(allocator);
    if (try getOptI64(obj, env, prefix, "max_retries")) |v| b = b.withMaxRetries(v);
    if (try getOptI64(obj, env, prefix, "max_attempts")) |v| b = b.withMaxAttempts(v);
    if (try getOptDurNs(obj, env, prefix, "delay")) |delay| {
        if (try getOptDurNs(obj, env, prefix, "max_delay")) |max_delay| {
            const factor = (try getOptF64(obj, env, prefix, "delay_factor")) orelse 2;
            b = b.withBackoffFactor(delay, max_delay, factor);
        } else {
            b = b.withDelay(delay);
        }
    }
    if (try getOptDurNs(obj, env, prefix, "delay_min")) |min| {
        if (try getOptDurNs(obj, env, prefix, "delay_max")) |max| b = b.withRandomDelay(min, max);
    }
    if (try getOptDurNs(obj, env, prefix, "max_duration")) |v| b = b.withMaxDuration(v);
    if (try getOptDurNs(obj, env, prefix, "jitter")) |v| b = b.withJitter(v);
    if (try getOptF64(obj, env, prefix, "jitter_factor")) |v| b = b.withJitterFactor(v);
    if (try getOptBool(obj, env, prefix, "return_last_failure")) |v| {
        if (v) b = b.returnLastFailure();
    }
    const handled = try getCodeList(allocator, obj, env, prefix, "handle_errors", code_slices);
    if (handled.len > 0) b = b.handleErrors(handled);
    const aborted = try getCodeList(allocator, obj, env, prefix, "abort_on_errors", code_slices);
    if (aborted.len > 0) b = b.abortOnErrors(aborted);
    return b.build();
}

fn buildFallback(comptime T: type, allocator: std.mem.Allocator, obj: std.json.ObjectMap, env: ?EnvSource) anyerror!Policy(T) {
    const prefix = "FALLBACK";
    var nbuf: [96]u8 = undefined;
    var code_name: ?[]const u8 = null;
    if (env) |src| {
        if (envValue(src, prefix, "error_code", &nbuf)) |raw| code_name = std.mem.trim(u8, raw, " \t");
    }
    if (code_name == null) {
        if (obj.get("error_code")) |v| {
            if (v != .string) return error.InvalidFieldValue;
            code_name = v.string;
        }
    }
    if (code_name) |name| {
        const code = codeFromName(name) orelse return error.UnknownErrorCode;
        return (try fallback.Builder(T).initWithError(allocator, code)).build();
    }

    const scalar = comptime switch (@typeInfo(T)) {
        .int, .float, .bool => true,
        else => false,
    };
    if (env) |src| {
        if (envValue(src, prefix, "value", &nbuf)) |raw| {
            if (!scalar) return error.UnsupportedFallbackValue;
            const trimmed = std.mem.trim(u8, raw, " \t");
            const value: T = switch (comptime @typeInfo(T)) {
                .int => blk: {
                    const parsed_int = std.fmt.parseInt(i64, trimmed, 10) catch return error.InvalidEnvValue;
                    break :blk std.math.cast(T, parsed_int) orelse return error.InvalidEnvValue;
                },
                .float => std.fmt.parseFloat(T, trimmed) catch return error.InvalidEnvValue,
                .bool => blk: {
                    if (std.ascii.eqlIgnoreCase(trimmed, "true") or std.mem.eql(u8, trimmed, "1")) break :blk true;
                    if (std.ascii.eqlIgnoreCase(trimmed, "false") or std.mem.eql(u8, trimmed, "0")) break :blk false;
                    return error.InvalidEnvValue;
                },
                else => return error.UnsupportedFallbackValue,
            };
            return (try fallback.Builder(T).initWithResult(allocator, value)).build();
        }
    }
    if (obj.get("value")) |v| {
        if (!scalar) return error.UnsupportedFallbackValue;
        const parsed_value = try std.json.parseFromValue(T, allocator, v, .{});
        defer parsed_value.deinit();
        return (try fallback.Builder(T).initWithResult(allocator, parsed_value.value)).build();
    }
    return error.MissingField;
}

fn buildTimeout(comptime T: type, allocator: std.mem.Allocator, obj: std.json.ObjectMap, env: ?EnvSource) anyerror!Policy(T) {
    const limit = try getReqDurNs(obj, env, "TIMEOUT", "time_limit");
    return timeout.Builder(T).init(allocator, limit).build();
}

fn buildCircuitBreaker(comptime T: type, allocator: std.mem.Allocator, clock: Clock, obj: std.json.ObjectMap, env: ?EnvSource, code_slices: *std.ArrayList([]const anyerror)) anyerror!Policy(T) {
    const prefix = "CIRCUITBREAKER";
    var b = circuitbreaker.Builder(T).init(allocator, clock);
    if (try getOptF64(obj, env, prefix, "failure_rate")) |rate| {
        const execution_threshold = (try getOptUsize(obj, env, prefix, "failure_rate_execution_threshold")) orelse 10;
        const period = (try getOptDurNs(obj, env, prefix, "failure_rate_period")) orelse 60 * std.time.ns_per_s;
        b = b.withFailureRateThreshold(rate, @intCast(execution_threshold), period);
    }
    const threshold = try getOptUsize(obj, env, prefix, "failure_threshold");
    const capacity = try getOptUsize(obj, env, prefix, "failure_threshold_capacity");
    if (threshold != null and capacity != null) {
        b = b.withFailureThresholdRatio(@intCast(threshold.?), @intCast(capacity.?));
    } else if (threshold) |t| {
        b = b.withFailureThreshold(@intCast(t));
    }
    if (try getOptUsize(obj, env, prefix, "success_threshold")) |v| b = b.withSuccessThreshold(@intCast(v));
    if (try getOptDurNs(obj, env, prefix, "delay")) |v| b = b.withDelay(v);
    if (try getOptDurNs(obj, env, prefix, "delay_min")) |min| {
        if (try getOptDurNs(obj, env, prefix, "delay_max")) |max| b = b.withRandomDelay(min, max);
    }
    if (try getOptDurNs(obj, env, prefix, "jitter")) |v| b = b.withJitter(v);
    const handled = try getCodeList(allocator, obj, env, prefix, "handle_errors", code_slices);
    if (handled.len > 0) b = b.handleErrors(handled);
    return b.build();
}

fn buildBulkhead(comptime T: type, allocator: std.mem.Allocator, obj: std.json.ObjectMap, env: ?EnvSource) anyerror!Policy(T) {
    const max_concurrency = try getReqUsize(obj, env, "BULKHEAD", "max_concurrency");
    var b = bulkhead.Builder(T).init(allocator, max_concurrency);
    if (try getOptDurNs(obj, env, "BULKHEAD", "max_wait")) |v| b = b.withMaxWaitTime(v);
    return b.build();
}

fn buildRateLimiter(comptime T: type, allocator: std.mem.Allocator, clock: Clock, obj: std.json.ObjectMap, env: ?EnvSource) anyerror!Policy(T) {
    const prefix = "RATELIMITER";
    var mode_buf: [64]u8 = undefined;
    var mode: []const u8 = "smooth";
    var have_mode = false;
    if (env) |src| {
        if (envValue(src, prefix, "mode", &mode_buf)) |raw| {
            mode = std.mem.trim(u8, raw, " \t");
            have_mode = true;
        }
    }
    if (!have_mode) {
        if (obj.get("mode")) |v| {
            if (v != .string) return error.InvalidFieldValue;
            mode = v.string;
        }
    }
    const max_executions = try getReqI64(obj, env, prefix, "max_executions");
    const period = try getReqDurNs(obj, env, prefix, "period");
    var b = if (std.mem.eql(u8, mode, "bursty"))
        ratelimiter.Builder(T).initBursty(allocator, clock, max_executions, period)
    else if (std.mem.eql(u8, mode, "smooth"))
        ratelimiter.Builder(T).initSmooth(allocator, clock, @as(i128, max_executions), period)
    else
        return error.InvalidFieldValue;
    if (try getOptDurNs(obj, env, prefix, "max_wait")) |v| b = b.withMaxWaitTime(v);
    return b.build();
}

fn buildHedge(comptime T: type, allocator: std.mem.Allocator, clock: Clock, obj: std.json.ObjectMap, env: ?EnvSource) anyerror!Policy(T) {
    var b = hedgepolicy.Builder(T).init(allocator, clock);
    if (try getOptDurNs(obj, env, "HEDGE", "delay")) |v| b = b.withDelay(v);
    if (try getOptUsize(obj, env, "HEDGE", "max_hedges")) |v| b = b.withMaxHedges(v);
    return b.build();
}
