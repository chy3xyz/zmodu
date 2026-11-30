const std = @import("std");

/// Best-practice glue for zmodu + zent. Does not live in zmodu core so the
/// framework stays free of a zent dependency — apps that want the combo
/// depend on `zmodu`, `zent`, and this package together.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Adapter only needs HTTP types from zmodu; sqlite is enough for package
    // tests and keeps the dependency graph light (no libpq/mysqlclient).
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

    const root_mod = b.addModule("zmodu_zent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_mod.addImport("zmodu", zmodu_mod);
    root_mod.addImport("zent", zent_mod);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("zmodu", zmodu_mod);
    test_mod.addImport("zent", zent_mod);
    test_mod.linkSystemLibrary("sqlite3", .{});

    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run zmodu_zent adapter tests");
    test_step.dependOn(&run_tests.step);
}
