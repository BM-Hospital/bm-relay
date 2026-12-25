const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Set by `myzig build`: release builds without debug information, and
    // Windows' icon, manifest and version information.
    const strip = b.option(bool, "strip", "Strip debug information");
    const win32_res = b.option([]const u8, "win32-res", "A compiled resource file (.res) to link on Windows");

    const myzig_dep = b.dependency("myzig", .{ .target = target, .optimize = optimize });
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "myzig", .module = myzig_dep.module("myzig") },
            .{ .name = "mainthread", .module = myzig_dep.module("mainthread") },
            .{ .name = "terminal", .module = myzig_dep.module("terminal") },
        },
    });
    if (win32_res) |res| if (target.result.os.tag == .windows) root.addObjectFile(.{ .cwd_relative = res });
    // The version, from build.zig.zon: About and crash reports say it.
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "bench", false);
    options.addOption([]const u8, "bench_replay", "");
    root.addOptions("app_options", options);

    const exe = b.addExecutable(.{ .name = "bm-relay", .root_module = root });
    if (b.option(bool, "windows-gui", "A Windows app without a console") orelse false) exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run the app's tests").dependOn(&b.addRunArtifact(tests).step);

    // Frame times of the whole window, built as shipped (`perf_test.zig`).
    const bench_mode = b.option(@TypeOf(optimize), "bench-optimize", "How `bench` is built (ReleaseSmall, as shipped)") orelse .small;
    const bench_dep = b.dependency("myzig", .{ .target = target, .optimize = bench_mode });
    const bench_root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = bench_mode,
        .imports = &.{
            .{ .name = "myzig", .module = bench_dep.module("myzig") },
            .{ .name = "mainthread", .module = bench_dep.module("mainthread") },
            .{ .name = "terminal", .module = bench_dep.module("terminal") },
        },
    });
    const bench_options = b.addOptions();
    bench_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    bench_options.addOption(bool, "bench", true);
    // ACP lines an agent sent (recorded), replayed through the app.
    bench_options.addOption([]const u8, "bench_replay", b.option([]const u8, "bench-replay", "A file of recorded ACP lines to replay") orelse "");
    bench_root.addOptions("app_options", bench_options);
    const bench = b.addTest(.{ .root_module = bench_root, .filters = &.{"perf:"} });
    const bench_run = b.addRunArtifact(bench);
    bench_run.has_side_effects = true;
    b.step("bench", "Time frames of long sessions and many at once (ReleaseSmall)").dependOn(&bench_run.step);
}
