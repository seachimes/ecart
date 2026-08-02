const std = @import("std");

const Modules = struct {
    params: *std.Build.Module,
    dsp: *std.Build.Module,
    abi: *std.Build.Module,
    plugin: *std.Build.Module,
};

fn makeModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Modules {
    const params = b.createModule(.{
        .root_source_file = b.path("src/params/state.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dsp = b.createModule(.{
        .root_source_file = b.path("src/dsp/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const abi = b.createModule(.{
        .root_source_file = b.path("src/vst3abi/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const plugin = b.createModule(.{
        .root_source_file = b.path("src/plugin.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "params", .module = params },
            .{ .name = "dsp", .module = dsp },
            .{ .name = "vst3abi", .module = abi },
        },
    });
    return .{ .params = params, .dsp = dsp, .abi = abi, .plugin = plugin };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const modules = makeModules(b, target, optimize);

    const library = b.addLibrary(.{
        .name = "ecart",
        .linkage = .dynamic,
        .root_module = modules.plugin,
    });
    b.installArtifact(library);

    const harness_module = b.createModule(.{
        .root_source_file = b.path("test/harness.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "vst3abi", .module = modules.abi }},
    });
    const harness = b.addExecutable(.{ .name = "harness", .root_module = harness_module });
    const run_harness = b.addRunArtifact(harness);
    run_harness.addArtifactArg(library);
    const integration = b.step("integration", "Run the VST3 ABI integration harness");
    integration.dependOn(&run_harness.step);

    const safe_modules = makeModules(b, target, .ReleaseSafe);
    const safe_library = b.addLibrary(.{
        .name = "ecart-safe",
        .linkage = .dynamic,
        .root_module = safe_modules.plugin,
    });
    const safe_harness_module = b.createModule(.{
        .root_source_file = b.path("test/harness.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .imports = &.{.{ .name = "vst3abi", .module = safe_modules.abi }},
    });
    const safe_harness = b.addExecutable(.{
        .name = "harness-safe",
        .root_module = safe_harness_module,
    });
    const run_safe_harness = b.addRunArtifact(safe_harness);
    run_safe_harness.addArtifactArg(safe_library);
    const release_safe = b.step("release-safe", "Run tests and integration with ReleaseSafe");
    release_safe.dependOn(&run_safe_harness.step);
    for ([_]*std.Build.Module{
        safe_modules.params,
        safe_modules.dsp,
        safe_modules.abi,
        safe_modules.plugin,
    }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        release_safe.dependOn(&b.addRunArtifact(tests).step);
    }

    const release_dsp = b.createModule(.{
        .root_source_file = b.path("src/dsp/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const benchmark_module = b.createModule(.{
        .root_source_file = b.path("test/benchmark.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "dsp", .module = release_dsp }},
    });
    const benchmark_exe = b.addExecutable(.{ .name = "benchmark", .root_module = benchmark_module });
    const benchmark = b.step("benchmark", "Benchmark DSP and run numerical quality gates");
    benchmark.dependOn(&b.addRunArtifact(benchmark_exe).step);

    const test_step = b.step("test", "Run all unit tests");
    for ([_]*std.Build.Module{ modules.params, modules.dsp, modules.abi, modules.plugin }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const package = b.step("package", "Cross-compile and stage VST3 bundles");
    const PackageTarget = struct {
        query: std.Target.Query,
        install: []const u8,
        bundle_root: []const u8,
        plist: ?[]const u8,
    };
    const targets = [_]PackageTarget{
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .windows },
            .install = "vst3/windows-x86_64/ecart.vst3/Contents/x86_64-win/ecart.vst3",
            .bundle_root = "vst3/windows-x86_64/ecart.vst3",
            .plist = null,
        },
        .{
            .query = .{ .cpu_arch = .aarch64, .os_tag = .macos },
            .install = "vst3/macos-aarch64/ecart.vst3/Contents/MacOS/ecart",
            .bundle_root = "vst3/macos-aarch64/ecart.vst3",
            .plist = "vst3/macos-aarch64/ecart.vst3/Contents/Info.plist",
        },
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .macos },
            .install = "vst3/macos-x86_64/ecart.vst3/Contents/MacOS/ecart",
            .bundle_root = "vst3/macos-x86_64/ecart.vst3",
            .plist = "vst3/macos-x86_64/ecart.vst3/Contents/Info.plist",
        },
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .linux },
            .install = "vst3/linux-x86_64/ecart.vst3/Contents/x86_64-linux/ecart.so",
            .bundle_root = "vst3/linux-x86_64/ecart.vst3",
            .plist = null,
        },
    };
    for (targets) |item| {
        const resolved = b.resolveTargetQuery(item.query);
        const cross_modules = makeModules(b, resolved, .ReleaseFast);
        const cross_library = b.addLibrary(.{
            .name = "ecart",
            .linkage = .dynamic,
            .root_module = cross_modules.plugin,
        });
        package.dependOn(&b.addInstallFile(cross_library.getEmittedBin(), item.install).step);
        package.dependOn(&b.addInstallFile(
            b.path("LICENSE"),
            b.pathJoin(&.{ item.bundle_root, "Contents/Resources/LICENSE" }),
        ).step);
        package.dependOn(&b.addInstallFile(
            b.path("THIRD_PARTY_NOTICES.md"),
            b.pathJoin(&.{ item.bundle_root, "Contents/Resources/THIRD_PARTY_NOTICES.md" }),
        ).step);
        if (item.plist) |path| {
            package.dependOn(&b.addInstallFile(b.path("resources/Info.plist"), path).step);
        }
    }

    const quality_benchmark = b.addRunArtifact(benchmark_exe);
    quality_benchmark.step.dependOn(test_step);
    quality_benchmark.step.dependOn(integration);
    quality_benchmark.step.dependOn(release_safe);
    quality_benchmark.step.dependOn(package);
    const quality = b.step("quality", "Run release gates and build all bundles");
    quality.dependOn(&quality_benchmark.step);
}
