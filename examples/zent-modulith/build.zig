const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Same -Ddb= / driver flags the adapter package uses so Zig unifies the
    // zmodu and zent modules (http.Context must be one type across packages).
    const zmodu_dep = b.dependency("zmodu", .{
        .target = target,
        .optimize = optimize,
        .db = "sqlite",
    });
    const zmodu_mod = zmodu_dep.module("zmodu");

    const zent_dep = b.dependency("zent", .{
        .target = target,
        .optimize = optimize,
        .pg = false,
        .mysql = false,
    });
    const zent_mod = zent_dep.module("zent");

    const glue_dep = b.dependency("zmodu_zent", .{
        .target = target,
        .optimize = optimize,
    });
    const glue_mod = glue_dep.module("zmodu_zent");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("zmodu", zmodu_mod);
    exe_mod.addImport("zent", zent_mod);
    exe_mod.addImport("zmodu_zent", glue_mod);

    const exe = b.addExecutable(.{
        .name = "zent-modulith",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zent + zmodu demo server");
    run_step.dependOn(&run_cmd.step);

    // Runtime smoke suite. This example ships no Zig test blocks: `smoke.sh`
    // boots the built server and asserts every demo route, which is the only
    // layer that catches a zent contract change.
    const smoke = b.addSystemCommand(&.{ "bash", "smoke.sh" });
    smoke.step.dependOn(b.getInstallStep());
    smoke.setEnvironmentVariable("ZENT_SMOKE_SKIP_BUILD", "1");
    const test_step = b.step("test", "Run the runtime smoke suite (bash smoke.sh)");
    test_step.dependOn(&smoke.step);
}
