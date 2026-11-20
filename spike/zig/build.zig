//! zig build [-Dmemory=32|64] [-Doptimize=...] -> zig-out/web/spike{32,64}.wasm
//! Same engine target setup as the product build.zig, plus an imported funcref table
//! (JS grows it and the JIT modules write their blocks into it).
const std = @import("std");

const Memory = enum { @"32", @"64" };

pub fn build(b: *std.Build) void {
    const memory = b.option(Memory, "memory", "Build only this variant (default: both)");
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "default: ReleaseFast") orelse .ReleaseFast;
    if (memory) |m| addEngine(b, m, optimize) else for (std.enums.values(Memory)) |m| addEngine(b, m, optimize);
}

fn addEngine(b: *std.Build, memory: Memory, optimize: std.builtin.OptimizeMode) void {
    const arch: std.Target.Cpu.Arch, const max_memory: u64 = switch (memory) {
        .@"32" => .{ .wasm32, 4 << 30 },
        .@"64" => .{ .wasm64, 16 << 30 },
    };
    const engine = b.addExecutable(.{
        .name = b.fmt("spike{s}", .{@tagName(memory)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("engine.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = arch,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory, .simd128 }),
            }),
            .optimize = optimize,
            .strip = true,
        }),
    });
    engine.entry = .disabled;
    engine.rdynamic = true;
    engine.import_memory = true;
    engine.shared_memory = true;
    engine.import_table = true;
    engine.max_memory = max_memory;
    b.getInstallStep().dependOn(&b.addInstallArtifact(engine, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    }).step);
}
