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

    // The Wisp client, for the engine's network stack.
    const wisp_client = b.createModule(.{ .root_source_file = b.path("src/wisp/client.zig") });
    // Deflate data from untrusted files: for the engine's direct loader and the disk images' tools.
    const deflate = b.createModule(.{ .root_source_file = b.path("src/deflate.zig") });
    // The engines go out reproducible (build/wasm-reproducible.zig), except from Debug builds.
    const reproducible_module = b.createModule(.{
        .root_source_file = b.path("build/wasm-reproducible.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const reproducible = if (optimize == .Debug) null else b.addExecutable(.{
        .name = "wasm-reproducible",
        .root_module = reproducible_module,
    });
    if (memory) |m| {
        addEngine(b, m, optimize, build_options, wisp_client, deflate, reproducible);
    } else for (std.enums.values(Memory)) |m| {
        addEngine(b, m, optimize, build_options, wisp_client, deflate, reproducible);
    }

    // The page's two modules besides the engine read what the guest and the internet send: they keep
    // the safety checks too (ReleaseSafe by default), so a bug there traps rather than corrupts
    // their memory (fetchnet.wasm holds the CA's key).
    // The fetch network's end in the page (#net=fetch): zig-out/web/fetchnet.wasm, a Wisp server
    // that answers DNS, ends TLS and turns HTTP requests into fetch() and WebSocket upgrades into
    // the browser's WebSocket (src/fetchnet/; RFC 6455 framing from src/websocket/frame.zig).
    const ws_frame = b.createModule(.{ .root_source_file = b.path("src/websocket/frame.zig") });
    const fetchnet = b.addExecutable(.{
        .name = "fetchnet",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fetchnet/root.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .simd128 }),
            }),
            .optimize = optimize,
            .strip = optimize != .Debug,
            .imports = &.{
                .{ .name = "wisp_client", .module = wisp_client },
                .{ .name = "ws_frame", .module = ws_frame },
            },
        }),
    });
    fetchnet.entry = .disabled;
    fetchnet.rdynamic = true;
    b.getInstallStep().dependOn(&b.addInstallArtifact(fetchnet, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    }).step);

    // Disk images (src/image/), for `wasm-vm image`, with the guest's /init built for aarch64 Linux.
    const image = b.createModule(.{
        .root_source_file = b.path("src/image/root.zig"),
        .imports = &.{.{ .name = "deflate", .module = deflate }},
    });
    // The page's OCI pull (#oci=): zig-out/web/ocipull.wasm, the image code of `wasm-vm image`
    // for a worker of the page (src/ocipull/).
    const ocipull = b.addExecutable(.{
        .name = "ocipull",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ocipull/root.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .simd128 }),
            }),
            .optimize = optimize,
            .strip = optimize != .Debug,
            .imports = &.{.{ .name = "image", .module = image }},
        }),
    });
    ocipull.entry = .disabled;
    ocipull.rdynamic = true;
    // The layers' trees and the filesystem's metadata are in its memory (the files' data stays in
    // OPFS): as much of it as wasm32 has, for images with many files.
    ocipull.max_memory = 4 << 30;
    b.getInstallStep().dependOn(&b.addInstallArtifact(ocipull, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    }).step);
    // The page's reader of disk image files: zig-out/web/diskfile.wasm, for a worker of its own
    // (src/diskfile/). The images are the internet's, so its memory has a limit (what it needs
    // doesn't grow with an image: a few buffers, 21 MiB at most).
    const diskfile = b.addExecutable(.{
        .name = "diskfile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/diskfile/root.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .simd128 }),
            }),
            .optimize = optimize,
            .strip = optimize != .Debug,
            .imports = &.{.{ .name = "image", .module = image }},
        }),
    });
    diskfile.entry = .disabled;
    diskfile.rdynamic = true;
    diskfile.max_memory = 64 << 20;
    b.getInstallStep().dependOn(&b.addInstallArtifact(diskfile, .{
        .dest_dir = .{ .override = .{ .custom = "web" } },
    }).step);
    // WebSockets and the Wisp server, for `wasm-vm wisp`.
    const websocket = b.createModule(.{ .root_source_file = b.path("src/websocket/root.zig") });
    const wisp = b.createModule(.{
        .root_source_file = b.path("src/wisp/root.zig"),
        .imports = &.{.{ .name = "websocket", .module = websocket }},
    });
    const guest_init = b.addExecutable(.{
        .name = "init",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/guest/init.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.generic } }),
            .optimize = .ReleaseSmall,
            .strip = true,
        }),
    });

    const cli = b.addExecutable(.{
        .name = "wasm-vm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = cli_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options },
                .{ .name = "image", .module = image },
                .{ .name = "wisp", .module = wisp },
            },
        }),
        .linkage = .static,
    });
    cli.root_module.addAnonymousImport("init.elf", .{ .root_source_file = guest_init.getEmittedBin() });
    b.installArtifact(cli);
    // Just zig-out/bin/wasm-vm (e.g. for build/Dockerfile.wisp), without the engines and the page.
    const cli_step = b.step("cli", "Build only the wasm-vm binary");
    cli_step.dependOn(&b.addInstallArtifact(cli, .{}).step);
    // The page goes next to the engines: zig-out/web/{index.html (the start page),console.html,main.js,worker.js,sw.js,vendor/}.
    // Its HTML files get the hashes of their inline scripts in their Content-Security-Policy.
    const pages = [_][]const u8{ "index.html", "console.html" };
    b.installDirectory(.{ .source_dir = b.path("web"), .install_dir = .{ .custom = "web" }, .install_subdir = "", .exclude_extensions = &pages });
    const csp_module = b.createModule(.{ .root_source_file = b.path("build/csp.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
    const csp = b.addExecutable(.{ .name = "csp", .root_module = csp_module });
    for (pages) |page| {
        const run = b.addRunArtifact(csp);
        run.addFileArg(b.path(b.fmt("web/{s}", .{page})));
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(run.addOutputFileArg(page), .{ .custom = "web" }, page).step);
    }

    // Unit tests run on the host, so engine code has to stay target-independent.
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = reproducible_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = csp_module })).step);
    const engine_tests = addTest(b, test_step, "src/engine/main.zig", optimize, build_options);
    engine_tests.addImport("wisp_client", wisp_client);
    engine_tests.addImport("deflate", deflate);
    _ = addTest(b, test_step, "src/deflate.zig", optimize, build_options);
    const image_tests = addTest(b, test_step, "src/image/root.zig", optimize, build_options);
    image_tests.addImport("deflate", deflate);
    // The direct loader's readers against the image tools' writers (both directories).
    const boot_tests = addTest(b, test_step, "src/boot_test.zig", optimize, build_options);
    boot_tests.addImport("deflate", deflate);
    _ = addTest(b, test_step, "src/websocket/root.zig", optimize, build_options);
    // The guest's /init: what can run on the host (it's Linux code, built for aarch64 above).
    _ = addTest(b, test_step, "src/guest/init.zig", optimize, build_options);
    const ocipull_tests = addTest(b, test_step, "src/ocipull/root.zig", optimize, build_options);
    ocipull_tests.addImport("image", image);
    const diskfile_tests = addTest(b, test_step, "src/diskfile/root.zig", optimize, build_options);
    diskfile_tests.addImport("image", image);
    const fetchnet_tests = addTest(b, test_step, "src/fetchnet/root.zig", optimize, build_options);
    fetchnet_tests.addImport("wisp_client", wisp_client);
    fetchnet_tests.addImport("ws_frame", ws_frame);
    const wisp_tests = addTest(b, test_step, "src/wisp/root.zig", optimize, build_options);
    wisp_tests.addImport("websocket", websocket);
    const cli_tests = addTest(b, test_step, "src/cli/main.zig", optimize, build_options);
    cli_tests.addImport("image", image);
    cli_tests.addImport("wisp", wisp);
    cli_tests.addAnonymousImport("init.elf", .{ .root_source_file = guest_init.getEmittedBin() });
    // The engine tests run the bare aarch64 programs on the interpreter (`@embedFile("hello.elf")`),
    // and they are installed as zig-out/bare/<name>.elf for `wasm-vm serve --bare`.
    for ([_][]const u8{ "hello.S", "arith.zig", "smc.S", "edge.S", "bench.zig", "mmu.zig", "faults.zig", "tlb.zig", "cross.zig", "pair.zig", "pan.zig", "benchmmu.zig", "excl.zig", "gic.zig", "timer.zig", "spin.zig", "ipi.zig", "simd.zig", "uart.zig", "phys.zig", "chain.zig", "lse.zig", "wrap.zig", "armv84.zig", "fp16.zig" }) |source| {
        const bare = addBare(b, source, "link.ld");
        const elf_name = b.fmt("{s}.elf", .{bare.name});
        engine_tests.addAnonymousImport(elf_name, .{ .root_source_file = bare.getEmittedBin() });
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(bare.getEmittedBin(), .{ .custom = "bare" }, elf_name).step);
    }
    // boot.zig is booted like a Linux kernel: a raw Image, zig-out/bare/boot.img.
    const boot = addBare(b, "boot.zig", "image.ld");
    const boot_img = boot.addObjCopy(.{ .format = .bin }).getOutput();
    engine_tests.addAnonymousImport("boot.img", .{ .root_source_file = boot_img });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(boot_img, .{ .custom = "bare" }, "boot.img").step);

    // `zig build e2e`: the page in headless Chrome with `wasm-vm serve` and `wasm-vm wisp`, driven
    // over DevTools (test/e2e/main.zig). Options after `--` go to it (e.g. `-- --mem 64 --smp 4`).
    const e2e_root = b.option([]const u8, "e2e-root", "zig build e2e: the page's directory (default: zig-out/web)");
    const e2e_image = b.option([]const u8, "e2e-image", "zig build e2e: the image to boot (default: zig-out/site/image, from build/site.sh; empty: the root's image/)");
    const e2e_module = b.createModule(.{
        .root_source_file = b.path("test/e2e/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{ .{ .name = "websocket", .module = websocket }, .{ .name = "image", .module = image } },
    });
    const e2e = b.addRunArtifact(b.addExecutable(.{ .name = "e2e", .root_module = e2e_module }));
    e2e.has_side_effects = true;
    e2e.addArg("--wasm-vm");
    e2e.addArtifactArg(cli);
    e2e.addArgs(&.{ "--root", e2e_root orelse b.getInstallPath(.{ .custom = "web" }, "") });
    e2e.addArgs(&.{ "--image", e2e_image orelse b.getInstallPath(.prefix, "site/image") });
    if (b.args) |args| e2e.addArgs(args);
    e2e.step.dependOn(b.getInstallStep());
    b.step("e2e", "Boot the demo image in headless Chrome with networking (needs Chrome and the internet)").dependOn(&e2e.step);
    const e2e_tests = b.addTest(.{ .root_module = e2e_module });
    test_step.dependOn(&b.addRunArtifact(e2e_tests).step);

    // The disk overlay and check mode's ordered disk host (web/disk.js) against a store in memory,
    // the network's held packets and what it says when Chrome's Local Network Access or mixed
    // content keeps the page from its server (web/net.js, web/lna.js), check mode's input log
    // (web/replay.js), the shared directory's host and metadata (web/share.js, web/sharemeta.js)
    // against a directory in memory, the page's side of it (web/sharefiles.js), a machine's
    // further shared folders (web/shares.js, web/moreshares.js), what a link may start without a question (web/trust.js),
    // what a guest may put onto the visitor's clipboard (web/clipboard.js),
    // snapshot compression and export files (web/pack.js), what pauses the machine (web/pause.js),
    // the machine's rates and lights (web/activity.js),
    // the VMs' records and places (web/vms.js), the display's options and frames (web/display.js), its screenshots (web/screenshot.js), what plays
    // the guest's sound (web/sound-worklet.js, web/sound.js) and what it records (web/mic-worklet.js, web/mic.js), the 3D renderer and its
    // shaders (web/virgl.js, web/tgsi.js), and venus with its codec and shader translator
    // (web/venus.js, web/venus-codec.js, web/spirv.js), in node.
    for ([_][]const u8{ "test/node/disk.mjs", "test/node/net.mjs", "test/node/lna.mjs", "test/node/replay.mjs", "test/node/agent.mjs", "test/node/share.mjs", "test/node/sharefiles.mjs", "test/node/shares.mjs", "test/node/trust.mjs", "test/node/clipboard.mjs", "test/node/snapshot.mjs", "test/node/pause.mjs", "test/node/activity.mjs", "test/node/autosnap.mjs", "test/node/vms.mjs", "test/node/display.mjs", "test/node/screenshot.mjs", "test/node/sound.mjs", "test/node/mic.mjs", "test/node/virgl.mjs", "test/node/venus.mjs", "test/node/offline.mjs" }) |script| {
        const node_tests = b.addSystemCommand(&.{ "node", script });
        node_tests.has_side_effects = true;
        test_step.dependOn(&node_tests.step);
    }

    // The bare programs on the installed wasm32 engine in node: interpreter, JIT and check mode.
    const node_step = b.step("test-node", "Run the bare programs on the wasm32 engine, the fetch and Tailscale networks and the OCI pull, in node");
    const node = b.addSystemCommand(&.{ "node", "test/node/bare.mjs", b.install_path });
    node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&node.step);
    const fma_node = b.addSystemCommand(&.{ "node", "test/node/fma.mjs", b.install_path });
    fma_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&fma_node.step);
    // The fetch network's fetchnet.wasm and fetchnet.js in node, with node's TLS client.
    const fetch_node = b.addSystemCommand(&.{ "node", "test/node/fetch.mjs", b.install_path });
    fetch_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&fetch_node.step);
    // The Tailscale network's end in the page (tailnet.wasm from build/tailnet.sh, which needs Go;
    // skipped without it unless TAILNET_REQUIRED is set) on its loopback network, in node.
    const tailnet_node = b.addSystemCommand(&.{ "node", "test/node/tailnet.mjs", b.install_path });
    tailnet_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&tailnet_node.step);
    // The page's OCI pull (ocipull.wasm) against a registry in node, its disk checked against the
    // host tool's.
    const oci_node = b.addSystemCommand(&.{ "node", "test/node/oci.mjs", b.install_path });
    oci_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&oci_node.step);
    // The page's reader of disk image files (diskfile.wasm) on the images of its Zig tests.
    const diskfile_node = b.addSystemCommand(&.{ "node", "test/node/diskfile.mjs", b.install_path });
    diskfile_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&diskfile_node.step);
    // The pages' Content-Security-Policy: their inline scripts' hashes, and the headers' the same.
    const csp_node = b.addSystemCommand(&.{ "node", "test/node/csp.mjs", b.install_path });
    csp_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&csp_node.step);
    // Where the page's OCI pull sends the credentials it was given.
    const oci_credentials_node = b.addSystemCommand(&.{ "node", "test/node/oci-credentials.mjs", b.install_path });
    oci_credentials_node.step.dependOn(b.getInstallStep());
    node_step.dependOn(&oci_credentials_node.step);
}

/// Adds the tests of the module rooted at `path` to `test_step` and returns that module.
fn addTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    path: []const u8,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(path),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = build_options }},
    });
    const tests = b.addTest(.{ .root_module = module });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    return module;
}

/// Cross-builds a bare-metal aarch64 test program from test/bare/ (assembly or Zig), linked by
/// `linker_script` (from test/bare/). FP/SIMD is off (their startup code doesn't enable it),
/// except in simd.zig, which also has the Cryptographic Extension. lse.zig has the LSE atomics
/// and CRC32.
fn addBare(b: *std.Build, source: []const u8, linker_script: []const u8) *std.Build.Step.Compile {
    const fp = std.mem.eql(u8, source, "simd.zig");
    const lse = std.mem.eql(u8, source, "lse.zig");
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.generic },
        .cpu_features_add = if (lse)
            std.Target.aarch64.featureSet(&.{ .lse, .crc })
        else if (fp)
            std.Target.aarch64.featureSet(&.{ .aes, .sha2, .sha3 })
        else
            .empty,
        .cpu_features_sub = if (fp) .empty else std.Target.aarch64.featureSet(&.{ .fp_armv8, .neon }),
    });
    const path = b.path(b.fmt("test/bare/{s}", .{source}));
    const is_zig = std.mem.endsWith(u8, source, ".zig");
    const module = b.createModule(.{
        .root_source_file = if (is_zig) path else null,
        .target = target,
        .optimize = .ReleaseSmall,
    });
    if (!is_zig) module.addAssemblyFile(path);
    const exe = b.addExecutable(.{
        .name = source[0..std.mem.indexOfScalar(u8, source, '.').?],
        .root_module = module,
    });
    exe.setLinkerScript(b.path(b.fmt("test/bare/{s}", .{linker_script})));
    exe.entry = .{ .symbol_name = "_start" };
    exe.bundle_compiler_rt = false;
    return exe;
}

/// Installs zig-out/web/engine32.wasm or zig-out/web/engine64.wasm, through `reproducible` if any.
fn addEngine(
    b: *std.Build,
    memory: Memory,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Module,
    wisp_client: *std.Build.Module,
    deflate: *std.Build.Module,
    reproducible: ?*std.Build.Step.Compile,
) void {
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
            // Every vCPU worker runs the engine on the shared memory.
            .single_threaded = false,
            .imports = &.{
                .{ .name = "build_options", .module = build_options },
                .{ .name = "wisp_client", .module = wisp_client },
                .{ .name = "deflate", .module = deflate },
            },
        }),
    });
    engine.entry = .disabled;
    engine.rdynamic = true;
    // JS creates one shared WebAssembly.Memory and passes it to every vCPU worker.
    engine.import_memory = true;
    engine.shared_memory = true;
    engine.max_memory = max_memory;
    // JS creates the funcref table too, and the JIT's modules add their functions to it.
    engine.import_table = true;

    // Without DWARF, which has the checkout's absolute path (and is most of the engine's size:
    // about 4.5 MB of engine32's 6 MB, 6 MB of engine64's 7.6 MB), and without the numbers that
    // the compiler's threads give to function names: the same commit gives the same engine in
    // every checkout, on every machine and on CI, so snapshots (which check the engine's hash)
    // move between them. The code and data stay byte for byte what the linker wrote, and the
    // function names stay for stack traces. Debug builds keep everything, for DevTools.
    const file_name = b.fmt("{s}.wasm", .{engine.name});
    const wasm = if (reproducible) |tool| rewritten: {
        const run = b.addRunArtifact(tool);
        run.addFileArg(engine.getEmittedBin());
        break :rewritten run.addOutputFileArg(file_name);
    } else engine.getEmittedBin();
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(wasm, .{ .custom = "web" }, file_name).step);

    // The code the engine shares with the CLI (Wisp and WebSocket framing) must keep building
    // for the engine's target, every function of it.
    const shared = b.addObject(.{
        .name = b.fmt("shared{s}", .{@tagName(memory)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shared.zig"),
            .target = engine.root_module.resolved_target,
            .optimize = optimize,
        }),
    });
    b.getInstallStep().dependOn(&shared.step);
}
