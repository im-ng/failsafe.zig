// Example: load a policy chain from a JSON file with environment overrides.
// Build with: zig build example-config
// Usage:      zig build example-config -- [path/to/policies.json]
const std = @import("std");
const failsafe = @import("failsafe");

const default_path = "examples/policies.json";

fn flaky() failsafe.Outcome(i32) {
    return .{ .fail = .{ .code = error.Boom } };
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
    const runtime = failsafe.Runtime.init(io, allocator, clock.clock(), 42);

    // FAILSAFE_* environment variables override individual fields, e.g.
    //   FAILSAFE_RETRY_MAX_RETRIES=1
    //   FAILSAFE_BULKHEAD_MAX_CONCURRENCY=2
    const env = failsafe.config.environMapSource(init.environ_map);
    var loaded = try failsafe.config.load(i32, allocator, clock.clock(), json, env);
    defer loaded.deinit();

    var executor = failsafe.Executor(i32).init(runtime, loaded.policies);
    defer executor.deinit();

    // The user function fails every time, so the fallback answers with its
    // value and the retry policy sees a success. With
    // FAILSAFE_RETRY_MAX_RETRIES=0 the fallback still answers; the retry step
    // is simply skipped.
    const outcome = try executor.get(flaky, .{});
    switch (outcome) {
        .ok => |value| std.debug.print("recovered value: {d}\n", .{value}),
        .fail => |err| std.debug.print("failed: {s}\n", .{@errorName(err.code)}),
    }
}
