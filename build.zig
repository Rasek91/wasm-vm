const std = @import("std");

const Memory = enum { @"32", @"64" };

pub fn build(b: *std.Build) void {
    const memory = b.option(Memory, "memory", "Build only this engine variant (default: both)");
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSafe)",
    ) orelse .ReleaseSafe;
    const cli_target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    });

    // The version lives in build.zig.zon only.
    const options = b.addOptions();
    const version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch unreachable;
    options.addOption(std.SemanticVersion, "version", version);
    const build_options = options.createModule();

    if (memory) |m| {
        addEngine(b, m, optimize, build_options);
    } else for (std.enums.values(Memory)) |m| {
        addEngine(b, m, optimize, build_options);
    }

    const cli = b.addExecutable(.{
        .name = "wasm-vm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = cli_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "build_options", .module = build_options }},
        }),
        .linkage = .static,
    });
    b.installArtifact(cli);

    // Unit tests run on the host, so engine code has to stay target-independent.
    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{ "src/engine/main.zig", "src/cli/main.zig" }) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
                .optimize = optimize,
                .imports = &.{.{ .name = "build_options", .module = build_options }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// Installs zig-out/web/engine32.wasm or zig-out/web/engine64.wasm.
fn addEngine(b: *std.Build, memory: Memory, optimize: std.builtin.OptimizeMode, build_options: *std.Build.Module) void {
    const arch: std.Target.Cpu.Arch, const max_memory: u64 = switch (memory) {
        .@"32" => .{ .wasm32, 4 << 30 },
        .@"64" => .{ .wasm64, 16 << 30 }, // the Memory64 JS API cap
    };
    const engine = b.addExecutable(.{
        .name = b.fmt("engine{s}", .{@tagName(memory)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = arch,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory, .simd128 }),
            }),
            .optimize = optimize,
            .imports = &.{.{ .name = "build_options", .module = build_options }},
        }),
    });
    engine.entry = .disabled;
    engine.rdynamic = true;
    // JS creates one shared WebAssembly.Memory and passes it to every vCPU worker.
    engine.import_memory = true;
    engine.shared_memory = true;
    engine.max_memory = max_memory;

    b.getInstallStep().dependOn(&b.addInstallArtifact(engine, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    }).step);
}
