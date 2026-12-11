const std = @import("std");
const failsafe = @import("failsafe");
const http = failsafe.failsafehttp;

fn perform(ctx: *http.FetchContext) failsafe.Outcome(http.HttpResult) {
    const result = http.fetch(ctx) catch |err| {
        return .{ .fail = .{ .code = err } };
    };
    const code: u16 = @backingInt(result.status);
    if (code >= 200 and code < 300) return .{ .ok = result };
    return .{ .fail = http.failureFor(result.status, result.retry_after_ns) };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var clock = failsafe.RealClock{ .io = io };
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();
    const uri = std.Uri.parse("http://example.com") catch |err| {
        std.debug.print("bad url: {s}\n", .{@errorName(err)});
        return;
    };
    var fetch_ctx = http.FetchContext{ .client = &client, .uri = uri };

    const retry = try http.retryBuilder(allocator, 100 * std.time.ns_per_ms).build();
    defer retry.deinit(allocator);
    const policies = [_]failsafe.Policy(http.HttpResult){retry};
    var executor = failsafe.Executor(http.HttpResult).init(runtime, &policies);
    defer executor.deinit();

    const outcome = try executor.get(perform, .{&fetch_ctx});
    switch (outcome) {
        .ok => |result| std.debug.print("status: {d}\n", .{@backingInt(result.status)}),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
