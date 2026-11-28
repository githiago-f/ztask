const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string reported by `ztask version`") orelse "0.1.0-dev";

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_module.addOptions("build_options", options);
    // Files written out by `ztask init` / `ztask install-skill`.
    root_module.addAnonymousImport("scraper_ts", .{ .root_source_file = b.path("scraper/monday-scrape.ts") });
    root_module.addAnonymousImport("scraper_package_json", .{ .root_source_file = b.path("scraper/package.json") });
    root_module.addAnonymousImport("scraper_layout", .{ .root_source_file = b.path("scraper/selectors/monday.json") });
    root_module.addAnonymousImport("scraper_tsconfig", .{ .root_source_file = b.path("scraper/tsconfig.json") });
    root_module.addAnonymousImport("skill_md", .{ .root_source_file = b.path("skills/ztask/SKILL.md") });

    const exe = b.addExecutable(.{ .name = "ztask", .root_module = root_module });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run ztask");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const tests = b.addTest(.{ .root_module = root_module });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
