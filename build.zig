const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("failsafe", .{
        .root_source_file = b.path("failsafe.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_tests.step);

    const example = b.addExecutable(.{
        .name = "failsafe_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/basic.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{
                .name = "failsafe",
                .module = mod,
            }},
        }),
    });
    const run_example = b.addRunArtifact(example);
    const example_step = b.step("example", "Run the basic example");
    example_step.dependOn(&run_example.step);

    const http_example = b.addExecutable(.{
        .name = "failsafe_http_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/http.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "failsafe", .module = mod }},
        }),
    });
    const run_http_example = b.addRunArtifact(http_example);
    const http_example_step = b.step("example-http", "Run the HTTP retry example");
    http_example_step.dependOn(&run_http_example.step);

    const docs_examples = b.addExecutable(.{
        .name = "failsafe_docs_examples",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/docs_examples.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "failsafe", .module = mod }},
        }),
    });
    const docs_examples_step = b.step("docs-examples", "Compile all documentation code examples");
    docs_examples_step.dependOn(&docs_examples.step);

    const http_server_example = b.addExecutable(.{
        .name = "failsafe_http_server_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/http_server.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "failsafe", .module = mod }},
        }),
    });
    const run_http_server_example = b.addRunArtifact(http_server_example);
    const http_server_step = b.step("example-http-server", "Run the offline HTTP retry example");
    http_server_step.dependOn(&run_http_server_example.step);

    const config_example = b.addExecutable(.{
        .name = "failsafe_config_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/config.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "failsafe", .module = mod }},
        }),
    });
    const run_config_example = b.addRunArtifact(config_example);
    // Forward `zig build example-config -- [args]` so a JSON path can be passed.
    run_config_example.addPassthruArgs();
    const config_example_step = b.step("example-config", "Run the JSON config example");
    config_example_step.dependOn(&run_config_example.step);
}
