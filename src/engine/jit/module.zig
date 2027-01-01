//! The JIT backend: finds hot blocks, batches each with its static successors into a region,
//! emits one wasm module per region and has the host (web/jit.js) compile it into the engine's
//! funcref table, where the dispatcher calls it with `call_indirect`.
//!
//! Module layout (one region function):
//! - imports `e.m` (the shared memory: i64 addresses for memory64) and `e.s`, the engine's
//!   `vm_simd` (main.zig), which performs FP/AdvSIMD instructions (cpu/a64/simd.zig `exec`);
//! - has a second function, which swaps the ways of a fast TLB set (emit.zig `swapWays`);
//! - has branch hints (the custom section `metadata.code.branch_hint`) for the `br_if`s of
//!   the function that are mostly taken (emit.zig `Scratch.hints`), so V8 lays the code they
//!   skip out of the way of the code that runs;
//! - exports the function as `f`, which the host puts into its table slot, `table_base` +
//!   region id. (Not an active element segment with the table imported: V8 keeps every
//!   instance that imports a table alive as long as the table, and registering one gets slower
//!   with each, so a long run would leak memory and slow down.)
//!
//! The region id comes from the block cache, which reuses the ids of dropped regions (and, when
//! all are taken, of regions that didn't run for a while); the table slot is then reused by the
//! next module. Setting a used slot just replaces the old function, which can then be collected.
//!
//! A region is compiled for the VAs its blocks have when it is compiled, its frame, and the
//! dispatcher enters it with the distance of the actual VAs from the frame (`Call.delta`): the
//! same region serves the code at every VA it is mapped at (ir/block_cache.zig).

const std = @import("std");
const builtin = @import("builtin");
const emit = @import("emit.zig");
const ir = @import("../ir/ir.zig");
const State = @import("../cpu/state.zig").State;
const block_cache = @import("../ir/block_cache.zig");
const BlockCache = block_cache.BlockCache;
const machine = @import("../vm/machine.zig");
const Context = @import("../cpu/a64/decode.zig").Context;
const sysreg = @import("../cpu/sysreg.zig");
const crc32 = @import("../cpu/crc32.zig");
const crypto = @import("../cpu/a64/crypto.zig");

const is_wasm = builtin.target.cpu.arch.isWasm();

/// The most blocks in one region (the stage 1 spike: 16–64 blocks per module).
pub const max_region_blocks = 64;
/// The most IR ops in one region, which bounds the module size.
pub const max_region_ops = 8192;
pub const max_module_bytes = 256 << 10;

/// The region function as the engine calls it: `(state, entry, delta, mask) -> emit.Exit`.
const RegionFn = *const fn (state: *State, entry: u32, delta: u64, mask: u32) callconv(.c) u32;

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
    /// Region functions called, and how many of those JIT code went on to through a link.
    calls: u64 = 0,
    links: u64 = 0,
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
    /// Whether the host's relaxed multiply-adds round once (web/jit.js `fusedMadd`).
    fma: bool,
    stats: Stats = .{},
    buffer: [max_module_bytes]u8 = undefined,
    scratch: emit.Scratch = undefined,

    pub fn init(jit: *Jit, install: *const fn ([]const u8, u32) bool, table_base: u32, threshold: u32, fma: bool) void {
        jit.install = install;
        jit.table_base = table_base;
        jit.threshold = @max(threshold, 1);
        jit.memory64 = @sizeOf(usize) == 8;
        jit.max_pages = if (jit.memory64) 262144 else 65536;
        jit.fma = fma;
        jit.stats = .{};
    }

    /// How the dispatcher enters a region (vm/machine.zig `regionCall`).
    pub const Call = struct {
        region: u16,
        /// The block it starts at.
        entry: u16,
        /// The distance of the VAs from the region's frame.
        delta: u64,
        /// The region's pages that are mapped at that distance (a bit per page).
        mask: u8,
    };

    /// Runs a region from block `c.entry`, and the regions it goes on to through the links of
    /// `cache`, until one leaves without a link or `state.insns` reaches `state.limit` at a
    /// back edge or a link.
    pub fn call(jit: *Jit, c: Call, cache: *BlockCache, state: *State) emit.Exit {
        if (!is_wasm) unreachable; // the host tests never install a region
        const before = state.insns;
        state.links = @intFromPtr(&cache.links);
        var exit = jit.function(c.region)(state, c.entry, c.delta, c.mask);
        var calls: u64 = 1;
        while (exit >= emit.first_link) : (calls += 1) {
            const l = &cache.links.table[exit - emit.first_link];
            // For the clocks (`BlockCache.victim`, `BlockCache.evict`): the dispatcher didn't
            // see it.
            cache.regions[l.region].used = true;
            cache.entries[l.block].used = true;
            cache.entries[l.block].entered = true;
            exit = jit.function(l.region)(state, l.entry, l.delta, l.mask);
        }
        jit.stats.calls += calls;
        jit.stats.links += calls - 1;
        jit.stats.insns += state.insns - before;
        if (exit == @intFromEnum(emit.Exit.slow)) jit.stats.slow += 1;
        return @enumFromInt(exit);
    }

    fn function(jit: *const Jit, id: u16) RegionFn {
        return @ptrFromInt(jit.table_base + @as(usize, id));
    }

    /// Counts an interpreted execution of `e`, which just ran at `pc`, and compiles a region
    /// from it once it is hot: after `threshold` runs, or with more than one vCPU after
    /// `Warm.min_local` runs if another vCPU compiled a region from it (`Warm`).
    pub fn hit(jit: *Jit, m: *machine.Machine, cpu: machine.Vcpu, e: *BlockCache.Entry, pc: u64) void {
        if (e.no_jit or cpu.cache.regionOf(e) != null) return;
        e.hits += 1;
        if (e.hits >= jit.threshold or (e.hits >= Warm.min_local and m.n_cpus > 1 and warm.has(e.pa, e.ctx))) jit.compile(m, cpu, e, pc);
    }

    fn compile(jit: *Jit, m: *machine.Machine, cpu: machine.Vcpu, entry: *BlockCache.Entry, pc: u64) void {
        const cache = cpu.cache;
        var region: Region = .{};
        if (!region.add(entry, pc)) {
            entry.no_jit = true;
            return;
        }
        // Its successors are where they are in the block's context: unless it left that (an
        // exception, ERET, ...), the region grows.
        if (@as(u16, @bitCast(Context.of(cpu.state))) == entry.ctx) region.grow(m, cpu);

        const id = cache.allocRegion();
        const bytes = jit.module(m, region.blocks(), regime(@bitCast(entry.ctx))) orelse {
            cache.releaseRegion(id);
            entry.no_jit = true;
            return;
        };
        if (!jit.install(bytes, jit.table_base + id)) {
            cache.releaseRegion(id);
            entry.no_jit = true;
            jit.stats.failed += 1;
            return;
        }
        cache.commitRegion(id, region.pages[0..region.n_pages], region.vpages[0..region.n_pages]);
        if (m.n_cpus > 1) warm.put(entry.pa, entry.ctx);
        if (m.exact) {
            var insns: u64 = 0;
            for (region.entries[0..region.n]) |e| insns += e.block.insns;
            m.region_insns = @max(m.region_insns, insns);
        }
        jit.stats.regions += 1;
        jit.stats.blocks += region.n;
        jit.stats.bytes += bytes.len;
        const serial = cache.regions[id].serial;
        for (region.entries[0..region.n], 0..) |e, i| {
            if (i != 0 and cache.regionOf(e) != null) continue;
            e.region = id + 1;
            e.region_entry = @intCast(i);
            e.region_serial = serial;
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
            .crc_tables = @intFromPtr(&crc32.tables) & mask,
            .aes_tables = @intFromPtr(&crypto.tables) & mask,
            .fma = jit.fma,
        };
    }

    /// How a region translated in `ctx` accesses memory.
    pub fn regime(ctx: Context) emit.Regime {
        return .{ .tlb = ctx.mmu or ctx.align_check, .el = ctx.el, .ctx = @bitCast(ctx) };
    }

    /// Emits the module of a region into `buffer`. Null if it does not fit.
    pub fn module(jit: *Jit, m: *const machine.Machine, blocks: []const emit.RegionBlock, r: emit.Regime) ?[]const u8 {
        var w: emit.Writer = .{ .buf = &jit.buffer };
        const l = jit.layout(m);
        const addr = l.addrType();
        w.bytes("\x00asm\x01\x00\x00\x00");

        // Types: the region, (func (param addr i32 i64 i32) (result i32)) (state, entry, delta,
        // mask), the FP/AdvSIMD helper, (func (param addr i32 i32 i64) (result i64)), and the
        // fast TLB's swap of ways, (func (param addr)).
        const i32_: u8 = @intFromEnum(emit.ValType.i32);
        const i64_: u8 = @intFromEnum(emit.ValType.i64);
        w.byte(1);
        var at = w.reserve();
        w.bytes(&.{ 3, 0x60, 4, @intFromEnum(addr), i32_, i64_, i32_, 1, i32_ });
        w.bytes(&.{ 0x60, 4, @intFromEnum(addr), i32_, i32_, i64_, 1, i64_ });
        w.bytes(&.{ 0x60, 1, @intFromEnum(addr), 0 });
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

        // Functions: the region (function 1) and the swap (function 2).
        w.byte(3);
        at = w.reserve();
        w.bytes(&.{ 2, 0, 2 });
        w.patch(at);

        // Exports: the region function (function 1) as "f".
        w.byte(7);
        at = w.reserve();
        w.bytes(&.{ 1, 1, 'f', 0x00, 1 });
        w.patch(at);

        // Code.
        const code_at = w.len;
        w.byte(10);
        at = w.reserve();
        w.uleb(2);
        emit.function(&w, l, r, blocks, &jit.scratch);
        emit.swapWays(&w);
        w.patch(at);

        // Before it, the branch hints of the region function: its `br_if`s that are mostly
        // taken (V8 lays the code they skip out of the way). Written after the code, which says
        // where they are, then moved in front of it.
        const hints = jit.scratch.hints[0..jit.scratch.n_hints];
        if (hints.len > 0) {
            const end = w.len;
            w.byte(0);
            at = w.reserve();
            const name = "metadata.code.branch_hint";
            w.uleb(name.len);
            w.bytes(name);
            w.uleb(1);
            w.uleb(1);
            w.uleb(hints.len);
            for (hints) |offset| {
                w.uleb(offset);
                w.uleb(1);
                w.byte(1);
            }
            w.patch(at);
            if (!w.overflow) std.mem.rotate(u8, w.buf[code_at..w.len], end - code_at);
        }

        if (w.overflow) return null;
        return w.written();
    }
};

/// The blocks the vCPUs compiled regions from, by physical address and context, so a vCPU
/// compiles the code another one already found hot after a few runs of its own instead of
/// `Jit.threshold` (at smp=4 every vCPU would warm up the kernel separately). It then builds the
/// same region from it, mostly, and V8 compiles the same module bytes once for all workers. A
/// direct-mapped table of key tags in the shared memory (an engine static): a slot another
/// block took only costs a vCPU the full warm-up of that block, and a tag that matches by
/// chance an early compile. Check mode has one vCPU and doesn't use it.
const Warm = struct {
    const len = 1 << 15;
    const shift: u6 = 64 - @ctz(@as(u64, len));
    /// The runs on this vCPU before a block another vCPU compiled is compiled here too.
    const min_local = 4;

    slots: [len]u32 = @splat(0),

    fn hash(pa: u64, ctx: u16) u64 {
        return (pa >> 2 | @as(u64, ctx) << 48) *% 0x9e37_79b9_7f4a_7c15;
    }

    fn tag(h: u64) u32 {
        return @as(u32, @truncate(h >> 16)) | 1;
    }

    fn put(w: *Warm, pa: u64, ctx: u16) void {
        const h = hash(pa, ctx);
        @atomicStore(u32, &w.slots[@intCast(h >> shift)], tag(h), .unordered);
    }

    fn has(w: *Warm, pa: u64, ctx: u16) bool {
        const h = hash(pa, ctx);
        return @atomicLoad(u32, &w.slots[@intCast(h >> shift)], .unordered) == tag(h);
    }
};

var warm: Warm = .{};

/// The blocks of a region being collected, at the VAs they have in the region's frame.
const Region = struct {
    entries: [max_region_blocks]*BlockCache.Entry = undefined,
    list: [max_region_blocks]emit.RegionBlock = undefined,
    n: u32 = 0,
    ops: u32 = 0,
    /// The pages of the blocks: physical, and the VA pages they are at in the frame.
    pages: [BlockCache.max_region_pages]u64 = undefined,
    vpages: [BlockCache.max_region_pages]u64 = undefined,
    n_pages: u8 = 0,

    fn blocks(r: *const Region) []const emit.RegionBlock {
        return r.list[0..r.n];
    }

    fn contains(r: *const Region, pc: u64) bool {
        for (r.list[0..r.n]) |b| {
            if (b.pc == pc) return true;
        }
        return false;
    }

    /// Adds `e` at VA `pc` if the JIT can run it and it fits. All blocks of a region run in
    /// the same context and VA half, and each of its physical pages is at one VA page (so a
    /// block is in it once).
    fn add(r: *Region, e: *BlockCache.Entry, pc: u64) bool {
        const b = &e.block;
        if (e.no_jit or b.insns == 0 or b.isSelfLoop()) return false;
        if (r.n == max_region_blocks or r.ops + b.ops.len > max_region_ops) return false;
        if (r.n > 0 and (e.ctx != r.entries[0].ctx or (pc ^ r.list[0].pc) >> 55 & 1 != 0)) return false;
        const ppage = e.ppage();
        const vpage = pc >> block_cache.page_shift;
        const page: u8 = for (r.pages[0..r.n_pages], r.vpages[0..r.n_pages], 0..) |p, v, k| {
            if (p == ppage and v == vpage) break @intCast(k);
            if (p == ppage or v == vpage) return false;
        } else blk: {
            if (r.n_pages == BlockCache.max_region_pages) return false;
            r.pages[r.n_pages] = ppage;
            r.vpages[r.n_pages] = vpage;
            r.n_pages += 1;
            break :blk r.n_pages - 1;
        };
        r.entries[r.n] = e;
        r.list[r.n] = .{ .block = b, .pc = pc, .page = page };
        r.n += 1;
        r.ops += @intCast(b.ops.len);
        return true;
    }

    /// Adds the static successors of the blocks and the return sites of their calls, breadth
    /// first, translating them as needed (but never so many that the cache would drop blocks).
    fn grow(r: *Region, m: *machine.Machine, cpu: machine.Vcpu) void {
        const cache = cpu.cache;
        const ctx: u16 = @bitCast(Context.of(cpu.state));
        const asid = sysreg.asid(cpu.state);
        var i: u32 = 0;
        while (i < r.n and r.n < max_region_blocks) : (i += 1) {
            const b = r.list[i].block;
            // The block's targets are given for it at `b.pc`: move them to where it is.
            const delta = r.list[i].pc -% b.pc;
            var next: [3]u64 = undefined;
            var n: usize = 0;
            switch (b.exit) {
                .jump => |pc| {
                    next[n] = pc +% delta;
                    n += 1;
                },
                .branch => |br| {
                    next[n..][0..2].* = .{ br.nonzero +% delta, br.zero +% delta };
                    n += 2;
                },
                // After a DAIF write or an ISB the next instruction (jit/emit.zig `emitExit`).
                .indirect => |x| switch (b.ops[x]) {
                    .pcrel => |pc| {
                        next[n] = pc +% delta;
                        n += 1;
                    },
                    else => {},
                },
                .undefined, .system => {},
            }
            // After a call, its return site (returns to it stay in the region: jit/emit.zig).
            if (b.returnSite()) |pc| {
                next[n] = pc +% delta;
                n += 1;
            }
            for (next[0..n]) |pc| {
                if (r.contains(pc)) continue;
                const e = if (cache.findJump(pc, ctx, asid)) |f| f.entry else blk: {
                    if (!cache.hasRoom()) continue;
                    break :blk switch (m.entryAt(cpu, pc)) {
                        .found => |f| f.entry,
                        else => continue,
                    };
                };
                _ = r.add(e, pc);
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
        @embedFile("gic.elf"),   @embedFile("timer.elf"),  @embedFile("simd.elf"), @embedFile("phys.elf"),
        @embedFile("chain.elf"), @embedFile("lse.elf"),    @embedFile("wrap.elf"), @embedFile("armv84.elf"),
        @embedFile("fp16.elf"),
    };
    for (images) |image| {
        // wasm32 and wasm64, and on hosts without and with multiply-adds that round once.
        for ([_]bool{ false, true, false, true }, [_]bool{ false, false, true, true }) |memory64, fma| {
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
            jit.init(Host.install, 16, 1, fma);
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
