const std = @import("std");

pub fn build(b: *std.Build) void {
    const native_cpu = b.option(
        bool,
        "native-cpu",
        "Use host-native CPU model by default (best runtime performance on local machine)",
    ) orelse true;

    const default_target: std.Target.Query = if (native_cpu)
        .{ .cpu_model = .native }
    else
        .{};

    const target = b.standardTargetOptions(.{
        .default_target = default_target,
    });
    const optimize = b.standardOptimizeOption(.{});

    const app_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "xm_unpack",
        .root_module = app_module,
    });

    switch (target.result.os.tag) {
        .macos => exe.linkSystemLibrary("System"),
        .windows => exe.linkSystemLibrary("bcrypt"),
        else => {},
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the Zig xm decryptor CLI");
    run_step.dependOn(&run_cmd.step);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{
        .root_module = test_module,
    });
    switch (target.result.os.tag) {
        .macos => tests.linkSystemLibrary("System"),
        .windows => tests.linkSystemLibrary("bcrypt"),
        else => {},
    }

    const test_run = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&test_run.step);
}
