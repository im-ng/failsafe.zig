// Topic: config (STATUS.md "Config"). Run with: zig build 17-config.
// Loads a policy chain from JSON with FAILSAFE_* environment overrides.
// Usage from this directory: zig build 17-config -- [path/to/policies.json]
const std = @import("std");
const failsafe = @import("failsafe");

const default_path = "17-config/policies.json";

// A module-level counter keeps the call site simple. The example runs one task.
var attempts: usize = 0;

fn flaky() failsafe.Outcome(i32) {
    attempts += 1;
    if (attempts < 3) return .{ .fail = .{ .code = error.Boom } };
    return .{ .ok = 42 };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    // The first argument selects the JSON file; it defaults to the one next to
    // this example, relative to the build root.
    var args = init.minimal.args.iterate();
    _ = args.next(); // skip argv[0]
    const path = args.next() orelse default_path;

    const json = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
    defer allocator.free(json);

    var clock = failsafe.RealClock{ .io = io };
    const clk = clock.clock();
    const runtime = failsafe.Runtime.init(io, allocator, clk, 42);

    // FAILSAFE_* environment variables override individual fields, e.g.
    //   FAILSAFE_RETRY_MAX_RETRIES=1
    //   FAILSAFE_BULKHEAD_MAX_CONCURRENCY=2
    const env = failsafe.config.environMapSource(init.environ_map);
    var loaded = try failsafe.config.load(i32, allocator, clk, json, env);
    defer loaded.deinit();

    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    defer executor.deinit();

    // Fallback is outermost, so it does not mask the retryable failure. The
    // call fails twice; retry sleeps 50 ms then 100 ms; the third attempt wins.
    const start = clk.now();
    const outcome = try executor.get(flaky, .{});
    const elapsed_ms = @divFloor(clk.now() - start, std.time.ns_per_ms);

    switch (outcome) {
        .ok => |value| std.debug.print(
            "value {d} after {d} attempts and about {d} ms of retry delay\n",
            .{ value, attempts, elapsed_ms },
        ),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
