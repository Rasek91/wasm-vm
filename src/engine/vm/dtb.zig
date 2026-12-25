//! The device tree that describes the board to Linux: a flattened device tree blob (DTB,
//! version 17) built from scratch, with the memory, the CPUs, PSCI, the GIC, the generic timer,
//! the PL011 and /chosen (command line, console, initrd, RNG and KASLR seeds, the fetch network's CA).
//!
//! `Builder` writes the structure and strings blocks; `generate` describes the board with it.
//! `property` walks a DTB to find a property (the tests use it to read the tree back).

const std = @import("std");
const machine = @import("machine.zig");
const gic = @import("../dev/gic.zig");
const Pl011 = @import("../dev/pl011.zig").Pl011;
const Pl031 = @import("../dev/pl031.zig").Pl031;
const Vmgenid = @import("../dev/vmgenid.zig").Vmgenid;
const virtio_mmio = @import("../dev/virtio/mmio.zig");
const psci = @import("../dev/psci.zig");

pub const magic = 0xd00dfeed;
const version = 17;
const last_compatible_version = 16;
const header_size = 40;

const token_begin_node = 1;
const token_end_node = 2;
const token_prop = 3;
const token_nop = 4;
const token_end = 9;

pub const Error = error{NoSpace};

/// Builds a DTB in fixed buffers: nodes are opened with `begin` and closed with `end`, and
/// properties go to the node opened last.
pub const Builder = struct {
    structure: [16 << 10]u8 = undefined,
    n_structure: usize = 0,
    strings: [2 << 10]u8 = undefined,
    n_strings: usize = 0,
    depth: u32 = 0,
    overflow: bool = false,

    fn bytes(b: *Builder, data: []const u8) void {
        if (b.structure.len - b.n_structure < data.len) {
            b.overflow = true;
            return;
        }
        @memcpy(b.structure[b.n_structure..][0..data.len], data);
        b.n_structure += data.len;
    }

    fn word(b: *Builder, v: u32) void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .big);
        b.bytes(&buf);
    }

    fn pad(b: *Builder) void {
        while (b.n_structure % 4 != 0) b.bytes(&.{0});
    }

    /// The offset of `name` in the strings block, adding it if it's new.
    fn string(b: *Builder, name: []const u8) u32 {
        var at: usize = 0;
        while (at < b.n_strings) {
            const s = std.mem.sliceTo(b.strings[at..b.n_strings], 0);
            if (std.mem.eql(u8, s, name)) return @intCast(at);
            at += s.len + 1;
        }
        if (b.strings.len - b.n_strings < name.len + 1) {
            b.overflow = true;
            return 0;
        }
        @memcpy(b.strings[b.n_strings..][0..name.len], name);
        b.strings[b.n_strings + name.len] = 0;
        b.n_strings += name.len + 1;
        return @intCast(at);
    }

    pub fn begin(b: *Builder, name: []const u8) void {
        b.word(token_begin_node);
        b.bytes(name);
        b.bytes(&.{0});
        b.pad();
        b.depth += 1;
    }

    pub fn end(b: *Builder) void {
        b.word(token_end_node);
        b.depth -= 1;
    }

    pub fn prop(b: *Builder, name: []const u8, value: []const u8) void {
        b.word(token_prop);
        b.word(@intCast(value.len));
        b.word(b.string(name));
        b.bytes(value);
        b.pad();
    }

    pub fn propEmpty(b: *Builder, name: []const u8) void {
        b.prop(name, "");
    }

    /// A list of 32-bit cells (at most 16).
    pub fn propCells(b: *Builder, name: []const u8, cells: []const u32) void {
        var buf: [64]u8 = undefined;
        std.debug.assert(cells.len <= 16);
        for (cells, 0..) |c, i| std.mem.writeInt(u32, buf[4 * i ..][0..4], c, .big);
        b.prop(name, buf[0 .. 4 * cells.len]);
    }

    pub fn propU32(b: *Builder, name: []const u8, v: u32) void {
        b.propCells(name, &.{v});
    }

    pub fn propU64(b: *Builder, name: []const u8, v: u64) void {
        b.propCells(name, &.{ @truncate(v >> 32), @truncate(v) });
    }

    /// A string list (each string NUL-terminated).
    pub fn propStrings(b: *Builder, name: []const u8, list: []const []const u8) void {
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        for (list) |s| {
            if (buf.len - n < s.len + 1) {
                b.overflow = true;
                return;
            }
            @memcpy(buf[n..][0..s.len], s);
            buf[n + s.len] = 0;
            n += s.len + 1;
        }
        b.prop(name, buf[0..n]);
    }

    /// A single string, which may be longer than `propStrings` allows (the command line).
    pub fn propString(b: *Builder, name: []const u8, s: []const u8) void {
        b.word(token_prop);
        b.word(@intCast(s.len + 1));
        b.word(b.string(name));
        b.bytes(s);
        b.bytes(&.{0});
        b.pad();
    }

    /// Writes the finished DTB (header, an empty memory reservation block, the structure and
    /// the strings) to `out` and returns it.
    pub fn finish(b: *Builder, out: []u8) Error![]u8 {
        std.debug.assert(b.depth == 0);
        b.word(token_end);
        if (b.overflow) return error.NoSpace;
        const rsvmap = header_size;
        const structure = rsvmap + 16;
        const strings = structure + b.n_structure;
        const total = strings + b.n_strings;
        if (out.len < total) return error.NoSpace;
        const fields = [_]u32{
            magic,               @intCast(total),
            @intCast(structure), @intCast(strings),
            rsvmap,              version,
            last_compatible_version, 0, // boot CPU
            @intCast(b.n_strings),   @intCast(b.n_structure),
        };
        for (fields, 0..) |f, i| std.mem.writeInt(u32, out[4 * i ..][0..4], f, .big);
        @memset(out[rsvmap..structure], 0);
        @memcpy(out[structure..strings], b.structure[0..b.n_structure]);
        @memcpy(out[strings..total], b.strings[0..b.n_strings]);
        return out[0..total];
    }
};

/// What the device tree describes besides the fixed devices.
pub const Board = struct {
    ram_base: u64 = machine.ram_base,
    ram_size: u64,
    n_cpus: u32 = 1,
    bootargs: []const u8 = "",
    /// Guest-physical [start, end) of the initrd.
    initrd: ?[2]u64 = null,
    /// Entropy for the kernel's RNG (`rng-seed`), if any. The kernel's base address is randomized
    /// (KASLR) from it too: `kaslr-seed`, a hash of it (so check mode, which boots with a fixed
    /// seed, puts the kernel at the same place every run).
    seed: []const u8 = "",
    /// The fetch network's CA certificate (PEM), if the page has that network: `wasm-vm,fetch-ca`
    /// in /chosen, which the guest reads from /sys/firmware/devicetree/base/chosen.
    fetch_ca: []const u8 = "",
    /// virtio-mmio slots 0 to n - 1 hold devices.
    virtio_slots: u32 = 0,
};

const gic_phandle = 1;
const clock_phandle = 2;
pub const stdout_path = std.fmt.comptimePrint("/pl011@{x}", .{machine.pl011_base});

/// GIC interrupt specifiers: <type number flags>.
const spi = 0;
const ppi = 1;
const level_high = 4;
const edge_rising = 1;

/// The `kaslr-seed` for an RNG seed: never 0 (to the kernel that means no seed).
fn kaslrSeed(seed: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6b61_736c_72, seed) | 1;
}

/// Writes the board's DTB to `out` with the builder `b` (storage only) and returns it.
pub fn generate(b: *Builder, board: Board, out: []u8) Error![]u8 {
    b.* = .{};
    b.begin("");
    b.propStrings("compatible", &.{"linux,dummy-virt"});
    b.propStrings("model", &.{"wasm-vm virt"});
    b.propU32("#address-cells", 2);
    b.propU32("#size-cells", 2);
    b.propU32("interrupt-parent", gic_phandle);

    b.begin("chosen");
    b.propString("bootargs", board.bootargs);
    b.propStrings("stdout-path", &.{stdout_path});
    if (board.initrd) |r| {
        b.propU64("linux,initrd-start", r[0]);
        b.propU64("linux,initrd-end", r[1]);
    }
    if (board.seed.len > 0) {
        b.prop("rng-seed", board.seed);
        b.propU64("kaslr-seed", kaslrSeed(board.seed));
    }
    if (board.fetch_ca.len > 0) b.propString("wasm-vm,fetch-ca", board.fetch_ca);
    b.end();

    var name: [32]u8 = undefined;
    b.begin(std.fmt.bufPrint(&name, "memory@{x}", .{board.ram_base}) catch unreachable);
    b.propStrings("device_type", &.{"memory"});
    b.propCells("reg", &.{ hi(board.ram_base), lo(board.ram_base), hi(board.ram_size), lo(board.ram_size) });
    b.end();

    b.begin("cpus");
    b.propU32("#address-cells", 1);
    b.propU32("#size-cells", 0);
    for (0..board.n_cpus) |i| {
        b.begin(std.fmt.bufPrint(&name, "cpu@{x}", .{i}) catch unreachable);
        b.propStrings("device_type", &.{"cpu"});
        b.propStrings("compatible", &.{"arm,armv8"});
        b.propU32("reg", @intCast(i));
        b.propStrings("enable-method", &.{"psci"});
        b.end();
    }
    b.end();

    b.begin("psci");
    b.propStrings("compatible", &.{ "arm,psci-1.0", "arm,psci-0.2", "arm,psci" });
    b.propStrings("method", &.{"hvc"});
    // For PSCI 0.1 clients.
    b.propU32("cpu_suspend", psci.cpu_suspend64);
    b.propU32("cpu_off", psci.cpu_off);
    b.propU32("cpu_on", psci.cpu_on64);
    b.propU32("migrate", psci.migrate64);
    b.end();

    b.begin(std.fmt.bufPrint(&name, "intc@{x}", .{machine.gic_dist_base}) catch unreachable);
    b.propStrings("compatible", &.{"arm,cortex-a15-gic"});
    b.propU32("#interrupt-cells", 3);
    b.propEmpty("interrupt-controller");
    b.propCells("reg", &.{
        hi(machine.gic_dist_base), lo(machine.gic_dist_base), 0, gic.dist_size,
        hi(machine.gic_cpu_base),  lo(machine.gic_cpu_base),  0, gic.cpu_size,
    });
    b.propU32("phandle", gic_phandle);
    b.end();

    // The timer's PPIs, for every CPU (GICv2 specifiers carry a CPU mask in bits 15:8): secure
    // and non-secure physical, virtual, hypervisor.
    const cpus = ((@as(u32, 1) << @intCast(board.n_cpus)) - 1) << 8 | level_high;
    b.begin("timer");
    b.propStrings("compatible", &.{"arm,armv8-timer"});
    b.propCells("interrupts", &.{ ppi, 13, cpus, ppi, 14, cpus, ppi, 11, cpus, ppi, 10, cpus });
    b.propEmpty("always-on");
    b.end();

    b.begin("apb-pclk");
    b.propStrings("compatible", &.{"fixed-clock"});
    b.propU32("#clock-cells", 0);
    b.propU32("clock-frequency", 24_000_000);
    b.propStrings("clock-output-names", &.{"clk24mhz"});
    b.propU32("phandle", clock_phandle);
    b.end();

    b.begin(stdout_path[1..]);
    b.propStrings("compatible", &.{ "arm,pl011", "arm,primecell" });
    b.propCells("reg", &.{ hi(machine.pl011_base), lo(machine.pl011_base), 0, Pl011.size });
    b.propCells("interrupts", &.{ spi, machine.pl011_irq - gic.spi_base, level_high });
    b.propCells("clocks", &.{ clock_phandle, clock_phandle });
    b.propStrings("clock-names", &.{ "uartclk", "apb_pclk" });
    b.end();

    b.begin(std.fmt.bufPrint(&name, "pl031@{x}", .{machine.pl031_base}) catch unreachable);
    b.propStrings("compatible", &.{ "arm,pl031", "arm,primecell" });
    b.propCells("reg", &.{ hi(machine.pl031_base), lo(machine.pl031_base), 0, Pl031.size });
    b.propCells("interrupts", &.{ spi, machine.pl031_irq - gic.spi_base, level_high });
    b.propCells("clocks", &.{clock_phandle});
    b.propStrings("clock-names", &.{"apb_pclk"});
    b.end();

    // The VM generation ID (dev/vmgenid.zig): its interrupt is an edge.
    b.begin(std.fmt.bufPrint(&name, "vmgenid@{x}", .{machine.vmgenid_base}) catch unreachable);
    b.propStrings("compatible", &.{"microsoft,vmgenid"});
    b.propCells("reg", &.{ hi(machine.vmgenid_base), lo(machine.vmgenid_base), 0, Vmgenid.size });
    b.propCells("interrupts", &.{ spi, machine.vmgenid_irq - gic.spi_base, edge_rising });
    b.end();

    // Linux probes the slots in the order of the nodes: slot 0 first, so the first disk is vda.
    var slot: u32 = 0;
    while (slot < board.virtio_slots) : (slot += 1) {
        const base = machine.virtio_base + virtio_mmio.size * @as(u64, slot);
        b.begin(std.fmt.bufPrint(&name, "virtio_mmio@{x}", .{base}) catch unreachable);
        b.propStrings("compatible", &.{"virtio,mmio"});
        b.propCells("reg", &.{ hi(base), lo(base), 0, virtio_mmio.size });
        b.propCells("interrupts", &.{ spi, machine.virtio_irq - gic.spi_base + slot, level_high });
        b.propEmpty("dma-coherent");
        b.end();
    }

    b.end();
    return b.finish(out);
}

fn hi(v: u64) u32 {
    return @truncate(v >> 32);
}

fn lo(v: u64) u32 {
    return @truncate(v);
}

/// The value of property `name` of the node at `path` ("/" for the root, "/chosen", ...), or
/// null if the DTB has no such property or is malformed.
pub fn property(dtb: []const u8, path: []const u8, name: []const u8) ?[]const u8 {
    if (dtb.len < header_size or readWord(dtb, 0) != magic) return null;
    const structure = readWord(dtb, 8);
    const strings = readWord(dtb, 12);
    const total = readWord(dtb, 4);
    if (total > dtb.len or structure >= total or strings > total) return null;
    // Nodes on `path` are matched one level at a time: `matched` is the depth of the deepest
    // open node on it, and `stack[d]` what is left of `path` below the matched node at depth d.
    var depth: u32 = 0;
    var matched: u32 = 0;
    const rest = std.mem.trim(u8, path, "/");
    var stack: [16][]const u8 = undefined; // remaining path at each matched depth
    var at: usize = structure;
    while (at + 4 <= total) {
        const token = readWord(dtb, at);
        at += 4;
        switch (token) {
            token_begin_node => {
                const node = std.mem.sliceTo(dtb[at..total], 0);
                at = std.mem.alignForward(usize, at + node.len + 1, 4);
                if (depth == matched and depth < stack.len) {
                    if (depth == 0) {
                        matched = 1;
                        stack[0] = rest;
                    } else {
                        const want = stack[depth - 1];
                        const head = want[0 .. std.mem.indexOfScalar(u8, want, '/') orelse want.len];
                        if (head.len > 0 and std.mem.eql(u8, head, node)) {
                            stack[depth] = std.mem.trimStart(u8, want[head.len..], "/");
                            matched = depth + 1;
                        }
                    }
                }
                depth += 1;
            },
            token_end_node => {
                if (depth == 0) return null;
                if (matched == depth) matched -= 1;
                depth -= 1;
            },
            token_prop => {
                if (at + 8 > total) return null;
                const len = readWord(dtb, at);
                const name_off = readWord(dtb, at + 4);
                at += 8;
                if (at + len > total) return null;
                const value = dtb[at..][0..len];
                at = std.mem.alignForward(usize, at + len, 4);
                if (matched == depth and depth > 0 and stack[depth - 1].len == 0) {
                    if (strings + name_off >= total) return null;
                    if (std.mem.eql(u8, std.mem.sliceTo(dtb[strings + name_off .. total], 0), name)) return value;
                }
            },
            token_nop => {},
            else => return null, // FDT_END or garbage
        }
    }
    return null;
}

fn readWord(dtb: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, dtb[at..][0..4], .big);
}

test Builder {
    var b: Builder = .{};
    b.begin("");
    b.propU32("#address-cells", 2);
    b.begin("a@1");
    b.propStrings("compatible", &.{ "x,y", "z" });
    b.propU64("big", 0x1_0000_0002);
    b.propEmpty("flag");
    b.end();
    b.begin("a@2");
    b.propU32("#address-cells", 1); // the name is stored once
    b.end();
    b.end();
    var out: [1024]u8 = undefined;
    const dtb = try b.finish(&out);
    try std.testing.expectEqual(magic, readWord(dtb, 0));
    try std.testing.expectEqual(dtb.len, readWord(dtb, 4));
    try std.testing.expectEqual(17, readWord(dtb, 20));
    try std.testing.expectEqual(0, readWord(dtb, 8) % 4);
    try std.testing.expectEqualStrings("#address-cells\x00compatible\x00big\x00flag\x00", dtb[readWord(dtb, 12)..]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2 }, property(dtb, "/", "#address-cells").?);
    try std.testing.expectEqualStrings("x,y\x00z\x00", property(dtb, "/a@1", "compatible").?);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1, 0, 0, 0, 2 }, property(dtb, "/a@1", "big").?);
    try std.testing.expectEqualStrings("", property(dtb, "/a@1", "flag").?);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1 }, property(dtb, "/a@2", "#address-cells").?);
    try std.testing.expectEqual(null, property(dtb, "/a@2", "big"));
    try std.testing.expectEqual(null, property(dtb, "/a@3", "flag"));
    try std.testing.expectEqual(null, property(dtb, "/", "flag"));
    try std.testing.expectError(error.NoSpace, b.finish(out[0..40]));
}

fn cellsOf(value: []const u8) [16]u32 {
    var cells: [16]u32 = @splat(0);
    for (0..value.len / 4) |i| cells[i] = readWord(value, 4 * i);
    return cells;
}

test generate {
    var out: [8192]u8 = undefined;
    const b = try std.testing.allocator.create(Builder);
    defer std.testing.allocator.destroy(b);
    const dtb = try generate(b, .{
        .ram_size = 256 << 20,
        .bootargs = "console=ttyAMA0 earlycon",
        .initrd = .{ 0x4400_0000, 0x4410_0000 },
        .seed = "0123456789abcdef",
        .fetch_ca = "-----BEGIN CERTIFICATE-----\nMII\n-----END CERTIFICATE-----\n",
    }, &out);
    const p = struct {
        fn f(d: []const u8, path: []const u8, name: []const u8) ![]const u8 {
            return property(d, path, name) orelse {
                std.debug.print("missing {s} {s}\n", .{ path, name });
                return error.Missing;
            };
        }
    }.f;
    try std.testing.expectEqualStrings("linux,dummy-virt\x00", try p(dtb, "/", "compatible"));
    try std.testing.expectEqualStrings("console=ttyAMA0 earlycon\x00", try p(dtb, "/chosen", "bootargs"));
    try std.testing.expectEqualStrings("/pl011@9000000\x00", try p(dtb, "/chosen", "stdout-path"));
    try std.testing.expectEqual(0x4400_0000, cellsOf(try p(dtb, "/chosen", "linux,initrd-start"))[1]);
    try std.testing.expectEqual(0x4410_0000, cellsOf(try p(dtb, "/chosen", "linux,initrd-end"))[1]);
    try std.testing.expectEqualStrings("0123456789abcdef", try p(dtb, "/chosen", "rng-seed"));
    try std.testing.expectEqual(kaslrSeed("0123456789abcdef"), std.mem.readInt(u64, (try p(dtb, "/chosen", "kaslr-seed"))[0..8], .big));
    try std.testing.expect(kaslrSeed("0123456789abcdef") != kaslrSeed("0123456789abcdeg"));
    try std.testing.expectEqualStrings("-----BEGIN CERTIFICATE-----\nMII\n-----END CERTIFICATE-----\n\x00", try p(dtb, "/chosen", "wasm-vm,fetch-ca"));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x4000_0000, 0, 256 << 20 }, cellsOf(try p(dtb, "/memory@40000000", "reg"))[0..4]);
    try std.testing.expectEqualStrings("memory\x00", try p(dtb, "/memory@40000000", "device_type"));
    try std.testing.expectEqualStrings("psci\x00", try p(dtb, "/cpus/cpu@0", "enable-method"));
    try std.testing.expectEqual(null, property(dtb, "/cpus/cpu@1", "reg"));
    try std.testing.expectEqualStrings("hvc\x00", try p(dtb, "/psci", "method"));
    try std.testing.expectEqualStrings("arm,psci-1.0\x00arm,psci-0.2\x00arm,psci\x00", try p(dtb, "/psci", "compatible"));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x0800_0000, 0, 0x10000, 0, 0x0801_0000, 0, 0x10000 }, cellsOf(try p(dtb, "/intc@8000000", "reg"))[0..8]);
    try std.testing.expectEqual(1, cellsOf(try p(dtb, "/intc@8000000", "phandle"))[0]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 13, 0x104, 1, 14, 0x104, 1, 11, 0x104, 1, 10, 0x104 }, cellsOf(try p(dtb, "/timer", "interrupts"))[0..12]);
    try std.testing.expectEqual(48, (try p(dtb, "/timer", "interrupts")).len);
    try std.testing.expectEqualStrings("", try p(dtb, "/timer", "always-on"));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4 }, cellsOf(try p(dtb, "/pl011@9000000", "interrupts"))[0..3]);
    try std.testing.expectEqualStrings("arm,pl011\x00arm,primecell\x00", try p(dtb, "/pl011@9000000", "compatible"));
    try std.testing.expectEqualStrings("uartclk\x00apb_pclk\x00", try p(dtb, "/pl011@9000000", "clock-names"));
    try std.testing.expectEqualStrings("arm,pl031\x00arm,primecell\x00", try p(dtb, "/pl031@9010000", "compatible"));
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 4 }, cellsOf(try p(dtb, "/pl031@9010000", "interrupts"))[0..3]);
    try std.testing.expectEqualStrings("microsoft,vmgenid\x00", try p(dtb, "/vmgenid@9020000", "compatible"));
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 1 }, cellsOf(try p(dtb, "/vmgenid@9020000", "interrupts"))[0..3]);
    try std.testing.expectEqual(24_000_000, cellsOf(try p(dtb, "/apb-pclk", "clock-frequency"))[0]);

    // Four CPUs, no initrd or seed.
    var out2: [8192]u8 = undefined;
    const smp = try generate(b, .{ .ram_size = 1 << 30, .n_cpus = 4 }, &out2);
    try std.testing.expectEqual(3, cellsOf(property(smp, "/cpus/cpu@3", "reg").?)[0]);
    try std.testing.expectEqual(0xf04, cellsOf(property(smp, "/timer", "interrupts").?)[2]);
    try std.testing.expectEqual(null, property(smp, "/chosen", "linux,initrd-start"));
    try std.testing.expectEqual(null, property(smp, "/chosen", "rng-seed"));
    try std.testing.expectEqual(null, property(smp, "/chosen", "kaslr-seed"));
    try std.testing.expectEqual(null, property(smp, "/chosen", "wasm-vm,fetch-ca"));
    try std.testing.expectEqual(null, property(smp, "/virtio_mmio@a000000", "reg"));

    // Sizes and addresses past 32 bits: 12 GiB of RAM, with the initrd above 4 GiB.
    const big = try generate(b, .{ .ram_size = 12 << 30, .initrd = .{ 0x3_1000_0000, 0x3_2000_0000 } }, &out2);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x4000_0000, 3, 0 }, cellsOf(property(big, "/memory@40000000", "reg").?)[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 3, 0x1000_0000 }, cellsOf(property(big, "/chosen", "linux,initrd-start").?)[0..2]);
    try std.testing.expectEqualSlices(u32, &.{ 3, 0x2000_0000 }, cellsOf(property(big, "/chosen", "linux,initrd-end").?)[0..2]);

    // A disk: virtio-mmio slot 0 with SPI 16.
    const disk = try generate(b, .{ .ram_size = 1 << 30, .virtio_slots = 1 }, &out2);
    try std.testing.expectEqualStrings("virtio,mmio\x00", property(disk, "/virtio_mmio@a000000", "compatible").?);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x0a00_0000, 0, 0x200 }, cellsOf(property(disk, "/virtio_mmio@a000000", "reg").?)[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 16, 4 }, cellsOf(property(disk, "/virtio_mmio@a000000", "interrupts").?)[0..3]);
    try std.testing.expectEqualStrings("", property(disk, "/virtio_mmio@a000000", "dma-coherent").?);
    // A second disk: slot 1 with SPI 17.
    const two = try generate(b, .{ .ram_size = 1 << 30, .virtio_slots = 2 }, &out2);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x0a00_0200, 0, 0x200 }, cellsOf(property(two, "/virtio_mmio@a000200", "reg").?)[0..4]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 17, 4 }, cellsOf(property(two, "/virtio_mmio@a000200", "interrupts").?)[0..3]);
}
