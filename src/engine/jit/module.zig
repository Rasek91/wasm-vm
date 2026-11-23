//! The JIT backend: finds hot blocks, batches each with its static successors into a region,
//! emits one wasm module per region and has the host (web/jit.js) compile it into the engine's
//! funcref table, where the dispatcher calls it with `call_indirect`.
//!
//! Module layout (one region function):
//! - imports `e.m` (the shared memory: i64 addresses for memory64) and `e.s`, the engine's
//!   `vm_simd` (main.zig), which performs FP/AdvSIMD instructions (cpu/a64/simd.zig `exec`);
//! - exports the function as `f`, which the host puts into its table slot, `table_base` +
//!   region id. (Not an active element segment with the table imported: V8 keeps every
//!   instance that imports a table alive as long as the table, and registering one gets slower
//!   with each, so a long run would leak memory and slow down.)
//!
//! The region id comes from the block cache, which drops all regions on `reset`; the table
//! slots are then reused by the next modules. Setting a used slot just replaces the old
//! function, which can then be collected.

const std = @import("std");
const builtin = @import("builtin");
const emit = @import("emit.zig");
const ir = @import("../ir/ir.zig");
const State = @import("../cpu/state.zig").State;
const BlockCache = @import("../ir/block_cache.zig").BlockCache;
const machine = @import("../vm/machine.zig");
const Context = @import("../cpu/a64/decode.zig").Context;
const sysreg = @import("../cpu/sysreg.zig");

const is_wasm = builtin.target.cpu.arch.isWasm();

/// The most blocks in one region (the stage 1 spike: 16–64 blocks per module).
pub const max_region_blocks = 64;
/// The most IR ops in one region, which bounds the module size.
pub const max_region_ops = 8192;
pub const max_module_bytes = 256 << 10;

/// The region function as the engine calls it: `(state, entry) -> emit.Exit`.
const RegionFn = *const fn (state: *State, entry: u32) callconv(.c) u32;

/// Counters for the page's status line.
pub const Stats = struct {
    /// Modules compiled and blocks in them.
    regions: u64 = 0,
    blocks: u64 = 0,
    bytes: u64 = 0,
    /// Modules the host could not compile.
    failed: u64 = 0,
    /// Guest instructions executed by JIT code.
    insns: u64 = 0,
    /// Instructions handed to the interpreter by a slow exit.
    slow: u64 = 0,
};

pub const Jit = struct {
    /// Compiles a module, instantiates it and puts its function into slot `table_index`.
    /// False if that failed.
    install: *const fn (bytes: []const u8, table_index: u32) bool,
    /// The first table slot for regions.
    table_base: u32,
    /// Interpreted executions of a block before it is compiled.
    threshold: u32,
    memory64: bool,
    /// The maximum of the shared memory in wasm pages (the import must declare it).
    max_pages: u64,
    stats: Stats = .{},
    buffer: [max_module_bytes]u8 = undefined,
    scratch: emit.Scratch = undefined,

    pub fn init(jit: *Jit, install: *const fn ([]const u8, u32) bool, table_base: u32, threshold: u32) void {
        jit.install = install;
        jit.table_base = table_base;
        jit.threshold = @max(threshold, 1);
        jit.memory64 = @sizeOf(usize) == 8;
        jit.max_pages = if (jit.memory64) 262144 else 65536;
        jit.stats = .{};
    }

    /// Runs region `region` from its block `entry` until it leaves or `state.insns` reaches
    /// `state.limit` at a back edge.
    pub fn call(jit: *Jit, region: u16, entry: u16, state: *State) emit.Exit {
        if (!is_wasm) unreachable; // the host tests never install a region
        const f: RegionFn = @ptrFromInt(jit.table_base + @as(usize, region));
        const before = state.insns;
        const exit: emit.Exit = @enumFromInt(f(state, entry));
        jit.stats.insns += state.insns - before;
        if (exit == .slow) jit.stats.slow += 1;
        return exit;
    }

    /// Counts an interpreted execution of `e` and compiles a region from it once it is hot.
    /// The vCPU is in the block's context (it just ran it).
    pub fn hit(jit: *Jit, m: *machine.Machine, cpu: machine.Vcpu, e: *BlockCache.Entry) void {
        if (e.no_jit or e.region != 0) return;
        e.hits += 1;
        if (e.hits >= jit.threshold) jit.compile(m, cpu, e);
    }

    fn compile(jit: *Jit, m: *machine.Machine, cpu: machine.Vcpu, entry: *BlockCache.Entry) void {
        const cache = cpu.cache;
        if (cache.n_regions == BlockCache.max_regions) {
            // Out of table slots: start over, the hot code comes back soon.
            cache.reset();
            return;
        }
        var region: Region = .{};
        if (!region.add(entry)) {
            entry.no_jit = true;
            return;
        }
        region.grow(m, cpu);

        const id = cache.addRegion(region.pages[0..region.n_pages]).?;
        const table_index = jit.table_base + id;
        const bytes = jit.module(m, region.blocks(), regime(@bitCast(entry.key.ctx))) orelse {
            cache.n_regions -= 1;
            entry.no_jit = true;
            return;
        };
        if (!jit.install(bytes, table_index)) {
            cache.n_regions -= 1;
            entry.no_jit = true;
            jit.stats.failed += 1;
            return;
        }
        jit.stats.regions += 1;
        jit.stats.blocks += region.n;
        jit.stats.bytes += bytes.len;
        for (region.entries[0..region.n], 0..) |e, i| {
            if (i != 0 and e.region != 0) continue;
            e.region = id + 1;
            e.region_entry = @intCast(i);
        }
    }

    pub fn layout(jit: *const Jit, m: *const machine.Machine) emit.Layout {
        // The host tests emit wasm32 modules too, from 64-bit host addresses.
        const mask: u64 = if (is_wasm or jit.memory64) std.math.maxInt(u64) else std.math.maxInt(u32);
        return .{
            .memory64 = jit.memory64,
            .ram = @intFromPtr(m.bus.ram.ptr) & mask,
            .ram_len = m.bus.ram.len,
            .ram_base = machine.ram_base,
            .code_map = @intFromPtr(m.code.pages.ptr) & mask,
        };
    }

    /// How a region translated in `ctx` accesses memory.
    pub fn regime(ctx: Context) emit.Regime {
        return .{ .tlb = ctx.mmu or ctx.align_check, .el = ctx.el };
    }

    /// Emits the module of a region into `buffer`. Null if it does not fit.
    pub fn module(jit: *Jit, m: *const machine.Machine, blocks: []const *const ir.Block, r: emit.Regime) ?[]const u8 {
        var w: emit.Writer = .{ .buf = &jit.buffer };
        const addr = jit.layout(m).addrType();
        w.bytes("\x00asm\x01\x00\x00\x00");

        // Types: the region, (func (param addr i32) (result i32)), and the FP/AdvSIMD helper,
        // (func (param addr i32 i32 i64) (result i64)).
        const i32_: u8 = @intFromEnum(emit.ValType.i32);
        const i64_: u8 = @intFromEnum(emit.ValType.i64);
        w.byte(1);
        var at = w.reserve();
        w.bytes(&.{ 2, 0x60, 2, @intFromEnum(addr), i32_, 1, i32_ });
        w.bytes(&.{ 0x60, 4, @intFromEnum(addr), i32_, i32_, i64_, 1, i64_ });
        w.patch(at);

        // Imports: e.m, the shared memory (limits: max | shared | memory64), and e.s, the helper
        // (function 0).
        w.byte(2);
        at = w.reserve();
        w.uleb(2);
        w.bytes(&.{ 1, 'e', 1, 'm', 0x02 });
        w.byte(if (jit.memory64) 0x07 else 0x03);
        w.uleb(0);
        w.uleb(jit.max_pages);
        w.bytes(&.{ 1, 'e', 1, 's', 0x00, 1 });
        w.patch(at);

        // Functions.
        w.byte(3);
        at = w.reserve();
        w.bytes(&.{ 1, 0 });
        w.patch(at);

        // Exports: the region function (function 1) as "f".
        w.byte(7);
        at = w.reserve();
        w.bytes(&.{ 1, 1, 'f', 0x00, 1 });
        w.patch(at);

        // Code.
        w.byte(10);
        at = w.reserve();
        w.uleb(1);
        emit.function(&w, jit.layout(m), r, blocks, &jit.scratch);
        w.patch(at);

        if (w.overflow) return null;
        return w.written();
    }
};

/// The blocks of a region being collected.
const Region = struct {
    entries: [max_region_blocks]*BlockCache.Entry = undefined,
    ptrs: [max_region_blocks]*const ir.Block = undefined,
    n: u32 = 0,
    ops: u32 = 0,
    pages: [BlockCache.max_region_pages]u64 = undefined,
    n_pages: u8 = 0,

    fn blocks(r: *const Region) []const *const ir.Block {
        return r.ptrs[0..r.n];
    }

    fn contains(r: *const Region, pc: u64) bool {
        for (r.ptrs[0..r.n]) |b| {
            if (b.pc == pc) return true;
        }
        return false;
    }

    /// Adds `e` if the JIT can run it and it fits. All blocks of a region run in the same
    /// context and address space (block_cache.zig).
    fn add(r: *Region, e: *BlockCache.Entry) bool {
        const b = &e.block;
        if (e.no_jit or b.insns == 0 or b.isSelfLoop()) return false;
        if (r.n == max_region_blocks or r.ops + b.ops.len > max_region_ops) return false;
        if (r.n > 0 and !e.sameSpace(r.entries[0])) return false;
        const page = e.key.ppage;
        if (std.mem.indexOfScalar(u64, r.pages[0..r.n_pages], page) == null) {
            if (r.n_pages == BlockCache.max_region_pages) return false;
            r.pages[r.n_pages] = page;
            r.n_pages += 1;
        }
        r.entries[r.n] = e;
        r.ptrs[r.n] = b;
        r.n += 1;
        r.ops += @intCast(b.ops.len);
        return true;
    }

    /// Adds the static successors of the blocks, breadth first, translating them as needed
    /// (but never so many that the cache would reset).
    fn grow(r: *Region, m: *machine.Machine, cpu: machine.Vcpu) void {
        const cache = cpu.cache;
        const ctx: u16 = @bitCast(Context.of(cpu.state));
        const asid = sysreg.asid(cpu.state);
        var i: u32 = 0;
        while (i < r.n and r.n < max_region_blocks) : (i += 1) {
            var next: [2]u64 = undefined;
            const succ: []const u64 = switch (r.ptrs[i].exit) {
                .jump => |pc| blk: {
                    next[0] = pc;
                    break :blk next[0..1];
                },
                .branch => |br| blk: {
                    next = .{ br.nonzero, br.zero };
                    break :blk &next;
                },
                .indirect, .undefined, .system => &.{},
            };
            for (succ) |pc| {
                if (r.contains(pc)) continue;
                const e = cache.lookup(pc, ctx, asid) orelse blk: {
                    if (!cache.hasRoom()) continue;
                    break :blk switch (m.entryAt(cpu, pc)) {
                        .entry => |e| e,
                        else => continue,
                    };
                };
                _ = r.add(e);
            }
        }
    }
};

test "regions of the bare programs are valid modules" {
    const validate = @import("validate.zig");
    const gpa = std.testing.allocator;
    const images = [_][]const u8{
        @embedFile("hello.elf"), @embedFile("arith.elf"),  @embedFile("smc.elf"),  @embedFile("edge.elf"),
        @embedFile("mmu.elf"),   @embedFile("faults.elf"), @embedFile("tlb.elf"),  @embedFile("excl.elf"),
        @embedFile("gic.elf"),   @embedFile("timer.elf"),  @embedFile("simd.elf"),
    };
    for (images) |image| {
        for ([_]bool{ false, true }) |memory64| {
            const t = try machine.TestMachine.create(gpa, 1 << 20);
            defer t.destroy(gpa);
            const jit = try gpa.create(Jit);
            defer gpa.destroy(jit);
            const Host = struct {
                var memory64_: bool = undefined;
                var modules: u32 = 0;
                fn install(bytes: []const u8, _: u32) bool {
                    validate.module(bytes, memory64_) catch |err| std.debug.panic("invalid module: {t}", .{err});
                    modules += 1;
                    return false; // the host can't run wasm: everything stays interpreted
                }
            };
            Host.memory64_ = memory64;
            Host.modules = 0;
            jit.init(Host.install, 16, 1);
            jit.memory64 = memory64;
            jit.max_pages = if (memory64) 262144 else 65536;
            t.jit = jit;
            t.state.pc = try t.machine.loadElf(image);
            try std.testing.expectEqual(machine.Stop.self_loop, t.runTimed(100_000, 100_000_000)[0]);
            try std.testing.expect(Host.modules > 0);
            try std.testing.expectEqual(Host.modules, jit.stats.failed);
        }
    }
}
