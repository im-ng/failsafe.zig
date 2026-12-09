// Recipe: HTTP retry with Retry-After (docs/recipes.md "HTTP retry with Retry-After").
// Run with: zig build example-http-retry
// Offline version: a local server answers 503 twice and then 200, so the run
// needs no network. See examples/http.zig for the live-endpoint variant.
const std = @import("std");
const failsafe = @import("failsafe");
const http = failsafe.failsafehttp;

const port: u16 = 18081;

fn serverTask(io: std.Io, ready: *std.atomic.Value(bool)) void {
    const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return;
    var listener = address.listen(io, .{}) catch return;
    defer listener.deinit(io);
    ready.store(true, .release);

    var count: usize = 0;
    while (count < 3) {
        var stream = listener.accept(io) catch return;
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        var server = std.http.Server.init(&reader.interface, &writer.interface);

        var request = server.receiveHead() catch {
            stream.close(io);
            continue;
        };
        count += 1;
        const status: std.http.Status = if (count < 3) .service_unavailable else .ok;
        // A client that hung up mid-response is nothing this example can act
        // on, so the error is reported instead of propagated.
        request.respond("ok\n", .{ .status = status }) catch |err| {
            std.debug.print("respond failed: {s}\n", .{@errorName(err)});
        };
        stream.close(io);
    }
}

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
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 7);

    var ready = std.atomic.Value(bool).init(false);
    var server = io.async(serverTask, .{ io, &ready });
    defer _ = server.cancel(io);
    var attempts: usize = 0;
    while (!ready.load(.acquire) and attempts < 1000) : (attempts += 1) {
        std.Io.sleep(io, .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch |err| switch (err) {
            error.Canceled => break,
        };
    }

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();
    const uri = std.Uri.parse("http://127.0.0.1:18081/") catch unreachable;
    var ctx = http.FetchContext{ .client = &client, .uri = uri, .keep_alive = false };

    // The delay comes from Retry-After when the server sends one, else 10 ms.
    const retry = try http.retryBuilder(allocator, 10 * std.time.ns_per_ms)
        .withMaxRetries(2)
        .build();
    defer retry.deinit(allocator);
    const policies = [_]failsafe.Policy(http.HttpResult){retry};
    var executor = failsafe.Executor(http.HttpResult).init(runtime, &policies);

    const outcome = try executor.get(perform, .{&ctx});
    // The server may still be waiting in accept(). Cancel it instead of joining.
    _ = server.cancel(io);

    switch (outcome) {
        .ok => |result| std.debug.print("final status: {d}\n", .{@backingInt(result.status)}),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
