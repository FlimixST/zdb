const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const filter = b.option([]const u8, "filter", "Filter test names");

    const zdb_module = b.addModule("zdb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const quick = b.step("test", "Run unit, integration, and crash simulation tests");
    const all = b.step("test-all", "Run all test suites including fuzz corpus");
    all.dependOn(quick);

    const unit_tests = b.addTest(.{
        .root_module = zdb_module,
        .filters = if (filter) |f| &.{f} else &.{},
    });
    const run_unit = b.addRunArtifact(unit_tests);
    b.step("test-unit", "Run internal unit tests").dependOn(&run_unit.step);
    quick.dependOn(&run_unit.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zdb", .module = zdb_module }},
    });
    const run_integration = b.addRunArtifact(b.addTest(.{
        .root_module = integration_mod,
        .filters = if (filter) |f| &.{f} else &.{},
    }));
    b.step("test-integration", "Run integration, OOM, corruption, and ledger tests").dependOn(&run_integration.step);
    quick.dependOn(&run_integration.step);

    const sim_mod = b.createModule(.{
        .root_source_file = b.path("tests/simulation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zdb", .module = zdb_module }},
    });
    const run_sim = b.addRunArtifact(b.addExecutable(.{
        .name = "zdb-sim",
        .root_module = sim_mod,
    }));
    run_sim.addPassthruArgs();
    b.step("test-sim", "Run reproducible crash and sector-reordering simulation").dependOn(&run_sim.step);
    quick.dependOn(&run_sim.step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zdb", .module = zdb_module }},
    });
    const run_fuzz = b.addRunArtifact(b.addTest(.{
        .root_module = fuzz_mod,
        .filters = if (filter) |f| &.{f} else &.{},
        .use_llvm = true,
    }));
    b.step("test-fuzz", "Run TLV and recovery fuzz corpus (add --fuzz=10K to fuzz)").dependOn(&run_fuzz.step);
    all.dependOn(&run_fuzz.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zdb", .module = zdb_module }},
    });
    const run_bench = b.addRunArtifact(b.addExecutable(.{
        .name = "zdb-bench",
        .root_module = bench_mod,
    }));
    run_bench.addPassthruArgs();
    b.step("bench", "Run benchmarks").dependOn(&run_bench.step);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zdb", .module = zdb_module }},
    });
    const cli_exe = b.addExecutable(.{
        .name = "zdb",
        .root_module = cli_mod,
    });
    const install_cli = b.addInstallArtifact(cli_exe, .{});
    b.step("cli", "Build standalone zdb CLI binary").dependOn(&install_cli.step);

    const run_cli = b.addRunArtifact(cli_exe);
    run_cli.addPassthruArgs();
    b.step("run-cli", "Run standalone zdb CLI").dependOn(&run_cli.step);

    const run_cli_tests = b.addRunArtifact(b.addTest(.{
        .root_module = cli_mod,
        .filters = if (filter) |f| &.{f} else &.{},
    }));
    b.step("test-cli", "Run CLI unit tests").dependOn(&run_cli_tests.step);
    all.dependOn(&run_cli_tests.step);

    const fmt_step = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "cli", "tests", "bench", "build.zig" }),
    });
    b.step("fmt", "Format Zig sources").dependOn(&fmt_step.step);
}
