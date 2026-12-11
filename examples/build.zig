const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // One package owns every example. The library comes in as a path dependency,
    // so the examples stay outside the root failsafe build module.
    const failsafe = b.dependency("failsafe", .{});

    inline for ([_]struct {
        name: []const u8,
        src: []const u8,
    }{
        .{ .name = "01-basic", .src = "01-basic/main.zig" },
        .{ .name = "02-retry-backoff", .src = "02-retry-backoff/main.zig" },
        .{ .name = "03-retry-fallback", .src = "03-retry-fallback/main.zig" },
        .{ .name = "04-timeout", .src = "04-timeout/main.zig" },
        .{ .name = "05-breaker-bulkhead", .src = "05-breaker-bulkhead/main.zig" },
        .{ .name = "06-rate-limiter", .src = "06-rate-limiter/main.zig" },
        .{ .name = "07-cache-retry", .src = "07-cache-retry/main.zig" },
        .{ .name = "08-budget", .src = "08-budget/main.zig" },
        .{ .name = "09-hedge", .src = "09-hedge/main.zig" },
        .{ .name = "10-adaptive-throttler", .src = "10-adaptive-throttler/main.zig" },
        .{ .name = "11-adaptive-limiter", .src = "11-adaptive-limiter/main.zig" },
        .{ .name = "12-priority", .src = "12-priority/main.zig" },
        .{ .name = "13-async", .src = "13-async/main.zig" },
        .{ .name = "14-http-retry", .src = "14-http-retry/main.zig" },
        .{ .name = "15-http", .src = "15-http/main.zig" },
        .{ .name = "16-http-server", .src = "16-http-server/main.zig" },
        .{ .name = "17-config", .src = "17-config/main.zig" },
    }) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.src),
                .target = target,
                .optimize = optimize,
            }),
        });
        exe.root_module.addImport("failsafe", failsafe.module("failsafe"));

        b.installArtifact(exe);

        const run = b.addRunArtifact(exe);
        run.step.dependOn(b.getInstallStep());
        run.addPassthruArgs();
        const run_step = b.step(example.name, "Run the " ++ example.name ++ " example");
        run_step.dependOn(&run.step);
    }

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("failsafe", failsafe.module("failsafe"));
    const unit_tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run example tests");
    test_step.dependOn(&run_tests.step);
}
