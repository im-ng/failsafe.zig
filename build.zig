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

    // Compile-checked source for the Zig snippets in docs/ and guides/.
    // The runnable examples are standalone packages under examples/0x-*.
    const docs_examples = b.addExecutable(.{
        .name = "failsafe_docs_examples",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/docs_examples.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{
                .name = "failsafe",
                .module = mod,
            }},
        }),
    });
    const docs_examples_step = b.step("docs-examples", "Compile all documentation code examples");
    docs_examples_step.dependOn(&docs_examples.step);
}
