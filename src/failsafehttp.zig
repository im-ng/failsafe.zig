//! HTTP adapter for failsafe, built on `std.http.Client`.
//! Maps HTTP statuses to failures, retries 429 and 5xx (except 501), and derives
//! backoff from the `Retry-After` header when present.

const std = @import("std");
const Failure = @import("failure.zig").Failure;
const Execution = @import("execution.zig").Execution;
const retrypolicy = @import("retrypolicy.zig");

/// Error code carried by an HTTP status failure.
pub const ErrStatus = error.HttpStatus;
/// Opaque tag identifying `HttpFailure` in a `Failure.detail`.
pub const HttpTag = struct {};

/// Result of a single HTTP request: its status and any parsed `Retry-After`.
pub const HttpResult = struct {
    /// The HTTP status code returned by the server.
    status: std.http.Status,
    /// Delay from a `Retry-After` header, in nanoseconds, if present.
    retry_after_ns: ?i128 = null,
};

/// Detail payload attached to an HTTP status failure.
pub const HttpFailure = struct {
    /// The HTTP status code that caused the failure.
    status: std.http.Status,
    /// Delay from a `Retry-After` header, in nanoseconds, if present.
    retry_after_ns: ?i128 = null,
};

fn tagPtr() *const anyopaque {
    return @ptrCast(&HttpTag);
}

var detail_scratch: [16]HttpFailure = undefined;
var detail_index = std.atomic.Value(usize).init(0);

/// Scratch storage keeps failure details valid until enough later failures
/// overwrite them. Callers that need longer-lived detail can copy it.
pub fn failureFor(status: std.http.Status, retry_after_ns: ?i128) Failure {
    const index = detail_index.fetchAdd(1, .monotonic) % detail_scratch.len;
    detail_scratch[index] = .{ .status = status, .retry_after_ns = retry_after_ns };
    return .{
        .code = ErrStatus,
        .tag = tagPtr(),
        .detail = &detail_scratch[index],
    };
}

/// Returns the `HttpFailure` detail if `failure` carries HTTP status information.
pub fn failureDetail(failure: Failure) ?*const HttpFailure {
    if (failure.tag != tagPtr()) return null;
    if (failure.detail) |ptr| return @ptrCast(@alignCast(ptr));
    return null;
}

/// Returns true for statuses that should be retried: 429 and 5xx except 501.
pub fn isRetriableStatus(status: std.http.Status) bool {
    const code: u16 = @backingInt(status);
    if (code == 429) return true;
    return code >= 500 and code != 501;
}

/// Parses a `Retry-After` header value (delta seconds) into nanoseconds.
pub fn parseRetryAfter(head: std.http.Client.Response.Head) ?i128 {
    var iterator = head.iterateHeaders();
    while (iterator.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
        const trimmed = std.mem.trim(u8, header.value, " \t");
        const seconds = std.fmt.parseInt(i64, trimmed, 10) catch return null;
        if (seconds < 0) return null;
        return @as(i128, seconds) * std.time.ns_per_s;
    }
    return null;
}

var dummy_ctx: u8 = 0;

fn handleHttpFailure(_: *anyopaque, _: HttpResult, failure: ?Failure) bool {
    const err = failure orelse return false;
    const detail = failureDetail(err) orelse return false;
    return isRetriableStatus(detail.status);
}

fn delayFromRetryAfter(_: *anyopaque, exec: *Execution(HttpResult)) i128 {
    const err = exec.lastError() orelse return -1;
    const detail = failureDetail(err) orelse return -1;
    return detail.retry_after_ns orelse -1;
}

/// A retry policy for HTTP calls. It retries 429 and every 5xx except 501.
/// The delay comes from Retry-After when present, else from `fallback_delay`.
pub fn retryBuilder(allocator: std.mem.Allocator, fallback_delay: i128) retrypolicy.Builder(HttpResult) {
    return retrypolicy.Builder(HttpResult).init(allocator)
        .handleIf(@ptrCast(&dummy_ctx), handleHttpFailure)
        .withDelayFunc(@ptrCast(&dummy_ctx), delayFromRetryAfter)
        .withDelay(fallback_delay);
}

/// Holds the `std.http.Client` and request parameters for a single endpoint.
pub const FetchContext = struct {
    /// The HTTP client used to issue requests.
    client: *std.http.Client,
    /// HTTP method to use (defaults to GET).
    method: std.http.Method = .GET,
    /// Target URI.
    uri: std.Uri,
    /// Optional request body payload.
    payload: ?[]const u8 = null,
    /// Whether to keep the connection alive between attempts.
    keep_alive: bool = true,
    /// Scratch buffer reused for parsing response headers across retries.
    redirect_buffer: [1024]u8 = undefined,
};

/// One HTTP request. Retry policies call this again for each attempt.
pub fn fetch(ctx: *FetchContext) !HttpResult {
    var request = try ctx.client.request(ctx.method, ctx.uri, .{ .keep_alive = ctx.keep_alive });
    defer request.deinit();
    if (ctx.payload) |payload| {
        request.transfer_encoding = .{ .content_length = payload.len };
        var body = try request.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try request.connection.?.flush();
    } else {
        try request.sendBodiless();
    }
    const response = try request.receiveHead(&ctx.redirect_buffer);
    return .{
        .status = response.head.status,
        .retry_after_ns = parseRetryAfter(response.head),
    };
}
