//! IR → wasm: the encoder for wasm bytes and the code of one region function.
//!
//! A region is a batch of IR blocks compiled into one wasm function
//! `(state: addr, entry: i32, delta: i64, mask: i32) -> i32` (`addr` is i32 or i64 by the
//! memory size):
//! - The region is compiled for the VAs its blocks had then (its frame: `RegionBlock.pc`) and
//!   runs them `delta` from there (ir/block_cache.zig): every PC it computes is a frame PC plus
//!   `delta`. An edge to a block on another of the region's pages is taken only if that page's
//!   bit is set in `mask` (it is mapped at `delta` too), else it leaves the region.
//! - Guest registers live in `state`: a block loads a register when it first reads it and
//!   stores it when it writes it, so `state` holds them at every exit. A block that branches
//!   to itself keeps the registers it uses in locals while it loops (loaded before the loop,
//!   the ones it writes stored whenever it leaves). Registers in locals across the whole
//!   region made TurboFan's register allocation the larger part of its compile (#46). NZCV
//!   is a local (lazy flags, below), loaded in the prologue and stored in the epilogue with
//!   `state.pc` and `state.insns`.
//! - The blocks are laid out in order inside a dispatch loop (`loop { block { ... br_table } }`),
//!   so `entry` starts at any block. An edge to a later block is a plain `br` (or falls through
//!   to the next one); an edge back to an earlier block (or itself) goes through the
//!   `br_table`, after checking that `state.insns` has not reached `state.limit` (an atomic
//!   load: other vCPUs set it to 0 to make the region leave). Every loop therefore returns to
//!   the dispatcher regularly, which V8 needs to tier up (no OSR), and soon when kicked.
//! - Edges out of the region return 0 (`Exit.next`) with `state.pc` set to the target. An
//!   indirect branch first compares its target with the return sites of the region's calls
//!   (jit/module.zig grows regions to them), so a return to a caller in the region stays in it.
//! - Before it returns `next`, the region looks the target up in the vCPU's links
//!   (ir/block_cache.zig `Links`, at `state.links`), which say how the dispatcher entered the
//!   region of that VA last. If the link is valid for the region's context and its EL's key (the
//!   ASID at EL0, and an epoch), `state.insns` has not reached `state.limit` and no interrupt
//!   line is raised, it returns `first_link` + the link's index instead, and the engine calls
//!   that region right away (jit/module.zig `Jit.call`). These are a back edge's checks, so a
//!   run of linked regions leaves for the budget, a timer deadline or a kick like a loop in one
//!   region does, and for an interrupt the dispatcher may take. Modules have no per-vCPU
//!   address in them: every vCPU's module of the same code is the same bytes, which V8
//!   compiles once for all the workers.
//! - A store-exclusive of one register is an atomic compare-exchange on guest RAM where the
//!   exclusive monitor's address matches (cpu/exclusive.zig).
//! - Memory accesses go straight to guest RAM in the shared memory. With the MMU off the address
//!   is physical; with it on (or alignment checks on), the region does an inline lookup in the
//!   vCPU's fast TLB (cpu/state.zig `FastTlb`, of the EL whose permissions apply), which only
//!   holds plain RAM pages the EL may access: the entry of the page (EL1's table) or way 0
//!   of its set, then (out of the way: a branch hint says way 0 mostly has it) way 1, which
//!   then swaps with way 0 (EL0's; `swapWays`).
//!   Anything else (a TLB miss, MMIO, an address outside RAM, an access across a page boundary
//!   with the MMU on, or a store to a page that holds translated code) returns 1 (`Exit.slow`)
//!   with the state precise at the start of that instruction, and the dispatcher interprets it:
//!   faults become exceptions there. Stores check
//!   the code map (vm/machine.zig `CodeMap`) for that. A slow exit branches to a tail of its
//!   block with the instruction's index, which sets `state.pc` and the count: one edge per
//!   block into the epilogue instead of one per access.
//! - Instructions the engine performs (`ir.Exit.system`) and undefined ones leave the same way.
//! - `fence` ops (DMB, DSB, acquire/release) are wasm `atomic.fence`s.
//! - `simd` ops are wasm SIMD where jit/emit_simd.zig, jit/emit_fp.zig and jit/emit_fp16.zig know
//!   the instruction (FP under a check of FPCR and of the operands, else the helper), or call the
//!   engine's helper (imported function 0, jit/module.zig).
//! - The SIMD&FP registers that the region's inline code reads are v128 locals (`VRegs`): the
//!   prologue loads them from `state.v`, and every write goes to the local and through to
//!   `state.v`, so `state.v` is exact at every exit, slow exit, link and helper call. After a
//!   helper call the locals of the registers it may write (a64/simd.zig `writes`) are loaded
//!   again.
//! - FPCR's fast-path bits (round to nearest, no flush to zero, IEEE half precision) are read
//!   into a local at the start, and again after the helper performs an MSR or MRS of FPCR or
//!   FPSR. The FPSR flags the inline code raises (IXC, QC, UFC) are or'ed into v128 accumulators
//!   (any lane set raises the flag) and folded into `state.fpsr` before such a helper call and
//!   in the epilogue.
//! - Within a block, values are wasm locals, each free again after the value's last reader
//!   (fewer locals for TurboFan to track). A register read after a write in the same block
//!   reuses the written value. A condition on flags set by a compare in the same block becomes
//!   a direct integer compare.
//! - Flags are lazy: a flag op whose value only goes to NZCV (and to such conditions) just
//!   records its operands and kind in the `flags_*` locals. NZCV is computed from them when
//!   something reads it as a value: a later block, or the epilogue, so `state` is always exact
//!   when the region returns.

const std = @import("std");
const ir = @import("../ir/ir.zig");
const State = @import("../cpu/state.zig").State;
const FastTlb = @import("../cpu/state.zig").FastTlb;
const Reg = @import("../cpu/state.zig").Reg;
const emit_simd = @import("emit_simd.zig");
const simd = @import("../cpu/a64/simd.zig");
const fp = @import("../cpu/fp.zig");
const BlockCache = @import("../ir/block_cache.zig").BlockCache;
const crc32_tables = @import("../cpu/crc32.zig");

/// Wasm opcodes used by the JIT (and checked by validate.zig).
pub const Op = enum(u8) {
    @"unreachable" = 0x00,
    block = 0x02,
    loop = 0x03,
    @"if" = 0x04,
    @"else" = 0x05,
    end = 0x0b,
    br = 0x0c,
    br_if = 0x0d,
    br_table = 0x0e,
    @"return" = 0x0f,
    call = 0x10,
    drop = 0x1a,
    select = 0x1b,
    local_get = 0x20,
    local_set = 0x21,
    local_tee = 0x22,
    i32_load = 0x28,
    i64_load = 0x29,
    i32_load8_u = 0x2d,
    i64_load8_s = 0x30,
    i64_load8_u = 0x31,
    i64_load16_s = 0x32,
    i64_load16_u = 0x33,
    i64_load32_s = 0x34,
    i64_load32_u = 0x35,
    i64_store = 0x37,
    i64_store8 = 0x3c,
    i64_store16 = 0x3d,
    i64_store32 = 0x3e,
    i32_const = 0x41,
    i64_const = 0x42,
    i32_eqz = 0x45,
    i32_eq = 0x46,
    i32_ne = 0x47,
    i32_lt_s = 0x48,
    i32_lt_u = 0x49,
    i32_gt_s = 0x4a,
    i32_gt_u = 0x4b,
    i32_le_s = 0x4c,
    i32_le_u = 0x4d,
    i32_ge_s = 0x4e,
    i32_ge_u = 0x4f,
    i64_eqz = 0x50,
    i64_eq = 0x51,
    i64_ne = 0x52,
    i64_lt_s = 0x53,
    i64_lt_u = 0x54,
    i64_gt_s = 0x55,
    i64_gt_u = 0x56,
    i64_le_s = 0x57,
    i64_le_u = 0x58,
    i64_ge_s = 0x59,
    i64_ge_u = 0x5a,
    i32_clz = 0x67,
    i32_add = 0x6a,
    i32_sub = 0x6b,
    i32_div_s = 0x6d,
    i32_div_u = 0x6e,
    i32_and = 0x71,
    i32_or = 0x72,
    i32_xor = 0x73,
    i32_shl = 0x74,
    i32_shr_s = 0x75,
    i32_shr_u = 0x76,
    i32_rotr = 0x78,
    i64_clz = 0x79,
    i64_add = 0x7c,
    i64_sub = 0x7d,
    i64_mul = 0x7e,
    i64_div_s = 0x7f,
    i64_div_u = 0x80,
    i64_and = 0x83,
    i64_or = 0x84,
    i64_xor = 0x85,
    i64_shl = 0x86,
    i64_shr_s = 0x87,
    i64_shr_u = 0x88,
    i64_rotr = 0x8a,
    i32_wrap_i64 = 0xa7,
    i64_extend_i32_s = 0xac,
    i64_extend_i32_u = 0xad,
    i64_extend8_s = 0xc2,
    i64_extend16_s = 0xc3,
    i64_extend32_s = 0xc4,
    /// The prefix of the SIMD instructions (jit/emit_simd.zig `Op`).
    simd = 0xfd,
    /// The prefix of the threads proposal's instructions (`AtomicOp`).
    atomic = 0xfe,
    _,
};

/// Instructions after the `atomic` prefix.
pub const AtomicOp = enum(u8) {
    fence = 0x03,
    i64_load = 0x11,
    i64_rmw_add = 0x1f,
    i64_rmw8_add_u = 0x22,
    i64_rmw16_add_u = 0x23,
    i64_rmw32_add_u = 0x24,
    i64_rmw_and = 0x2d,
    i64_rmw8_and_u = 0x30,
    i64_rmw16_and_u = 0x31,
    i64_rmw32_and_u = 0x32,
    i64_rmw_or = 0x34,
    i64_rmw8_or_u = 0x37,
    i64_rmw16_or_u = 0x38,
    i64_rmw32_or_u = 0x39,
    i64_rmw_xor = 0x3b,
    i64_rmw8_xor_u = 0x3e,
    i64_rmw16_xor_u = 0x3f,
    i64_rmw32_xor_u = 0x40,
    i64_rmw_xchg = 0x42,
    i64_rmw8_xchg_u = 0x45,
    i64_rmw16_xchg_u = 0x46,
    i64_rmw32_xchg_u = 0x47,
    i64_rmw_cmpxchg = 0x49,
    i64_rmw8_cmpxchg_u = 0x4c,
    i64_rmw16_cmpxchg_u = 0x4d,
    i64_rmw32_cmpxchg_u = 0x4e,
    _,
};

pub const ValType = enum(u8) { i32 = 0x7f, i64 = 0x7e, v128 = 0x7b, _ };
/// The block type of a structured instruction without results.
pub const void_block = 0x40;

/// Appends wasm bytes to a fixed buffer. Running out of space sets `overflow` and drops the
/// rest, so callers check once at the end.
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn bytes(w: *Writer, s: []const u8) void {
        if (w.buf.len - w.len < s.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..s.len], s);
        w.len += s.len;
    }

    pub fn byte(w: *Writer, b: u8) void {
        w.bytes(&.{b});
    }

    pub fn uleb(w: *Writer, v: u64) void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(x & 0x7f);
            x >>= 7;
            if (x == 0) return w.byte(b);
            w.byte(b | 0x80);
        }
    }

    pub fn sleb(w: *Writer, v: i64) void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(@as(u64, @bitCast(x)) & 0x7f);
            x >>= 7;
            if ((x == 0 and b & 0x40 == 0) or (x == -1 and b & 0x40 != 0)) return w.byte(b);
            w.byte(b | 0x80);
        }
    }

    /// Reserves a 5-byte LEB for the size of what follows; `patch` fills it in.
    pub fn reserve(w: *Writer) usize {
        const at = w.len;
        w.bytes(&.{ 0, 0, 0, 0, 0 });
        return at;
    }

    pub fn patch(w: *Writer, at: usize) void {
        if (w.overflow) return;
        var v: u32 = @intCast(w.len - at - 5);
        for (0..5) |k| {
            w.buf[at + k] = @as(u8, @truncate(v & 0x7f)) | if (k < 4) @as(u8, 0x80) else 0;
            v >>= 7;
        }
    }

    pub fn op(w: *Writer, o: Op) void {
        w.byte(@intFromEnum(o));
    }

    pub fn i32Const(w: *Writer, v: u32) void {
        w.op(.i32_const);
        w.sleb(@as(i32, @bitCast(v)));
    }

    pub fn i64Const(w: *Writer, v: u64) void {
        w.op(.i64_const);
        w.sleb(@bitCast(v));
    }

    pub fn local(w: *Writer, o: Op, index: u32) void {
        w.op(o);
        w.uleb(index);
    }

    /// A load or store with a memarg (alignment as log2, offset; a u64 with memory64).
    pub fn mem(w: *Writer, o: Op, align_log2: u8, offset: u64) void {
        w.op(o);
        w.byte(align_log2);
        w.uleb(offset);
    }

    /// An instruction of the threads proposal: the prefix and the opcode (a memarg follows
    /// for accesses, a zero byte for `fence`).
    pub fn atomic(w: *Writer, o: AtomicOp) void {
        w.op(.atomic);
        w.uleb(@intFromEnum(o));
    }

    pub fn written(w: *const Writer) []const u8 {
        return w.buf[0..w.len];
    }
};

/// Where the JIT finds things in the wasm memory, and the address width.
pub const Layout = struct {
    memory64: bool,
    /// Wasm address of guest RAM (the guest-physical `ram_base`).
    ram: u64,
    ram_len: u64,
    /// Guest-physical address of the first RAM byte.
    ram_base: u64,
    /// Wasm address of `CodeMap.pages`.
    code_map: u64,
    /// Wasm address of cpu/crc32.zig `tables`.
    crc_tables: u64 = 0,
    /// Wasm address of cpu/a64/crypto.zig `tables`.
    aes_tables: u64 = 0,
    /// Whether the host's relaxed multiply-adds round once (web/jit.js `fusedMadd`).
    fma: bool = false,

    pub fn addrType(l: Layout) ValType {
        return if (l.memory64) .i64 else .i32;
    }
};

/// How a region accesses memory: decided by the translation context of its blocks.
pub const Regime = struct {
    /// Through the fast TLB (MMU or alignment checks on), else by physical address.
    tlb: bool = false,
    /// The EL whose fast TLB normal accesses use (LDTR/STTR use EL0's).
    el: u1 = 1,
    /// The translation context of the blocks (a64/decode.zig `Context` as bits): the links
    /// the region takes are for it.
    ctx: u16 = 0,
};

/// The region function's result (mirrored by `jit/module.zig`).
pub const Exit = enum(u32) {
    /// `state.pc` is the next block to run.
    next = 0,
    /// The instruction at `state.pc` must be interpreted.
    slow = 1,
    /// `first_link` + i: `state.pc` is the next block to run, and link i
    /// (`BlockCache.Links.table`) says how to enter its region.
    _,
};
pub const first_link = 2;

// Local indices of a region function: the parameters, then the locals.
const l_state = 0;
/// The local holding the state pointer (for jit/emit_simd.zig).
pub const state_local = l_state;
/// The v128 locals of a region that has `simd` ops, scratch for jit/emit_simd.zig.
pub const n_vscratch = 12;
/// The FPSR flags that inline code raises through accumulators (`Fn.raise`), and their bits.
pub const Flag = enum(u2) {
    ixc,
    qc,
    ufc,

    fn shift(flag: Flag) u6 {
        return switch (flag) {
            .ixc => 4,
            .qc => 27,
            .ufc => 3,
        };
    }
};
const n_flags = 3;
/// The labels that `Fn.ifExact` opens.
pub const exact_levels = 2;
/// The SIMD&FP registers of `State.v` (V0-V31 and the scratch registers).
const n_vregs = 32 + 4;
const l_entry = 1;
const l_delta = 2;
const l_mask = 3;
const n_params = 4;
// The i64 locals.
const l_nzcv = n_params;
const l_insns = n_params + 1;
const l_pc = l_insns + 1;
const l_off = l_insns + 2;
/// The operands of the lazy flags (a, b, c of `nzcv_adc`, a of `nzcv_logic`).
const l_flags = l_insns + 3;
const n_scratch = 7;
const l_scratch = l_insns + 6;
const n_i64 = l_scratch + n_scratch - n_params;
// The i32 locals.
const l_kind = n_params + n_i64;
const l_cur = l_kind + 1;
const l_flags_kind = l_kind + 2;
/// Non-zero if FPCR rules out the inline FP's fast path.
const l_fpcr_slow = l_kind + 3;
/// The instruction a slow exit leaves before, as an index in its block.
const l_slow_insn = l_kind + 4;
const n_i32 = 5;
/// The address of a fast TLB entry or a link (an i32 or an i64, as addresses are).
const l_entry_addr = l_kind + n_i32;
/// The v128 locals of a region with SIMD&FP ops: the scratch, the flag accumulators, the V
/// registers. The i32 scratch of its inline code follows (`Fn.ilocal`), then the i64 locals
/// of the values (`Fn.l_values`).
const l_v128 = l_entry_addr + 1;
/// The i32 scratch locals of a region with SIMD&FP ops (for jit/emit_simd.zig).
pub const n_iscratch = 9;
/// The most bytes of the locals' declarations.
const max_locals_bytes = 32;

/// What the lazy flags are (the i32 local `l_flags_kind`): NZCV holds them already, or they
/// are those of a flag op on the `l_flags` operands.
const FlagsKind = enum(u32) { nzcv, adc_x, adc_w, logic_x, logic_w };

/// Per-op state while emitting one block, kept by the caller (one entry per IR op).
pub const Scratch = struct {
    vals: [ir.max_block_ops]Val,
    /// The buffer that `VRegs.find` emits the inline code of a `simd` op into, to see which
    /// registers it reads.
    probe: [4 * emit_simd.max_inline_bytes]u8,
    /// The op whose computation a value is (follows register forwarding), for fusing.
    origin: [ir.max_block_ops]ir.Ref,
    /// Register reads that have to be copied, because the block writes the register later.
    copy: [ir.max_block_ops]bool,
    /// Flag ops that are only recorded (lazy flags), not computed.
    lazy: [ir.max_block_ops]bool,
    /// The last op that reads a value (`ops.len`: the block's exit), and its value local.
    last: [ir.max_block_ops]u32,
    slot: [ir.max_block_ops]u32,
    /// The accesses that `findRuns` joined: the bytes that op k checks for its whole run (0 if
    /// it has none), and op k's offset in the run whose check it relies on (0 if it checks).
    span: [ir.max_block_ops]u8,
    delta: [ir.max_block_ops]u8,
    /// The offsets in the function body (from its locals' declarations on) of the `br_if`s that
    /// are mostly taken, the first `n_hints` of them: the module's branch hints
    /// (jit/module.zig), so V8 puts the code they skip out of the way of the code that runs.
    hints: [max_hints]u32,
    n_hints: u32,

    pub const max_hints = 4096;
};

/// How to push a value.
const Val = union(enum) {
    imm: u64,
    /// A register's local (NZCV's, or a looping block's): the block does not write it again.
    reg: u32,
    /// The value's own local.
    local,
};

const m32 = 0xffff_ffff;

/// A block of a region: its IR, its VA in the region's frame, and the index of its page among
/// the region's pages (a bit of `mask`).
pub const RegionBlock = struct {
    block: *const ir.Block,
    pc: u64,
    page: u8,
};

/// Emits the code entry (size, locals, body) of the region function for `blocks`.
pub fn function(w: *Writer, layout: Layout, regime: Regime, blocks: []const RegionBlock, scratch: *Scratch) void {
    std.debug.assert(blocks.len > 0);
    var nzcv_touched = false;
    var nzcv_written = false;
    for (blocks) |rb| for (rb.block.ops) |op| switch (op) {
        .get => |r| nzcv_touched = nzcv_touched or r == .nzcv,
        .set => |o| nzcv_written = nzcv_written or o.reg == .nzcv,
        else => {},
    };

    const has_simd = for (blocks) |rb| {
        if (for (rb.block.ops) |op| {
            if (op == .simd or op == .vload or op == .vstore) break true;
        } else false) break true;
    } else false;
    const vregs: VRegs = if (has_simd) .find(blocks, scratch, l_v128 + n_vscratch + n_flags, layout.fma) else .{};
    const n_v128 = if (has_simd) n_vscratch + n_flags + vregs.count else 0;

    const size_at = w.reserve();
    // The locals' declarations go here once the body says how many value locals it needs.
    const locals_at = w.len;
    w.bytes(&@as([max_locals_bytes]u8, @splat(0)));
    var f: Fn = .{
        .w = w,
        .layout = layout,
        .regime = regime,
        .blocks = blocks,
        .scratch = scratch,
        .l_v128 = l_v128,
        .l_flags = l_v128 + n_vscratch,
        .l_values = l_v128 + n_v128 + @as(u32, if (has_simd) n_iscratch else 0),
        .has_simd = has_simd,
        .vregs = vregs,
    };
    scratch.n_hints = 0;
    f.body(nzcv_touched or nzcv_written, nzcv_written);
    w.op(.end);

    // The fixed i64s, the i32s, the address, the v128s if there are SIMD&FP ops, the values.
    var buf: [max_locals_bytes]u8 = undefined;
    var d: Writer = .{ .buf = &buf };
    d.uleb(if (has_simd) 6 else 4);
    d.uleb(n_i64);
    d.byte(@intFromEnum(ValType.i64));
    d.uleb(n_i32);
    d.byte(@intFromEnum(ValType.i32));
    d.uleb(1);
    d.byte(@intFromEnum(layout.addrType()));
    if (has_simd) {
        d.uleb(n_v128);
        d.byte(@intFromEnum(ValType.v128));
        d.uleb(n_iscratch);
        d.byte(@intFromEnum(ValType.i32));
    }
    d.uleb(f.n_values);
    d.byte(@intFromEnum(ValType.i64));
    std.debug.assert(!d.overflow);
    if (w.overflow) return;
    const body_at = locals_at + max_locals_bytes;
    std.mem.copyForwards(u8, w.buf[locals_at + d.len ..], w.buf[body_at..w.len]);
    @memcpy(w.buf[locals_at..][0..d.len], d.written());
    w.len -= max_locals_bytes - d.len;
    w.patch(size_at);
    // (Recorded where they were in the buffer.)
    for (scratch.hints[0..scratch.n_hints]) |*at| at.* = at.* - @as(u32, @intCast(body_at)) + @as(u32, @intCast(d.len));
}

/// Writes the body (size first) of every region module's second function (function 2,
/// jit/module.zig): `(func (param addr))`, which swaps the two ways of the fast TLB set at that
/// address (cpu/state.zig `FastTlb.lookup`).
pub fn swapWays(w: *Writer) void {
    const size_at = w.reserve();
    // One i64 local: the field on its way.
    w.bytes(&.{ 1, 1, @intFromEnum(ValType.i64) });
    const way_bytes = @sizeOf(FastTlb.Entry);
    var field: u32 = 0;
    while (field < way_bytes) : (field += 8) {
        w.local(.local_get, 0);
        w.mem(.i64_load, 3, field);
        w.local(.local_set, 1);
        w.local(.local_get, 0);
        w.local(.local_get, 0);
        w.mem(.i64_load, 3, way_bytes + field);
        w.mem(.i64_store, 3, field);
        w.local(.local_get, 0);
        w.local(.local_get, 1);
        w.mem(.i64_store, 3, way_bytes + field);
    }
    w.op(.end);
    w.patch(size_at);
}

fn bit(r: Reg) u64 {
    return @as(u64, 1) << @intCast(@intFromEnum(r));
}

/// The SIMD&FP registers a region keeps in v128 locals: those its inline code reads.
const VRegs = struct {
    /// The local of each register, or `none`.
    local: [n_vregs]u32 = @splat(none),
    count: u32 = 0,

    const none = std.math.maxInt(u32);

    /// The registers that the `simd` ops (emitted as the region will, into the probe buffer)
    /// and the `vstore`s of `blocks` read, as locals from `first` on.
    fn find(blocks: []const RegionBlock, scratch: *Scratch, first: u32, fma: bool) VRegs {
        var w: Writer = .{ .buf = &scratch.probe };
        var probe: emit_simd.Probe = .{ .w = &w };
        probe.layout.fma = fma;
        for (blocks) |rb| for (rb.block.ops, 0..) |op, k| switch (op) {
            .simd => |o| {
                w.len = 0;
                emit_simd.emitOp(&probe, @intCast(k), o);
                std.debug.assert(!w.overflow);
            },
            .vstore => |o| probe.reads |= @as(u64, 1) << @intCast(o.reg),
            else => {},
        };
        var v: VRegs = .{};
        for (0..n_vregs) |r| if (probe.reads >> @intCast(r) & 1 != 0) {
            v.local[r] = first + v.count;
            v.count += 1;
        };
        return v;
    }
};

const state_regs = @offsetOf(State, "regs");
const state_pc = @offsetOf(State, "pc");
const state_insns = @offsetOf(State, "insns");
const state_limit = @offsetOf(State, "limit");
const state_irq = @offsetOf(State, "irq");
const state_links = @offsetOf(State, "links");
const state_v = @offsetOf(State, "v");
const state_nzcv = state_regs + 8 * @as(u32, @intFromEnum(Reg.nzcv));
const state_fpcr = state_regs + 8 * @as(u32, @intFromEnum(Reg.fpcr));
const state_fpsr = state_regs + 8 * @as(u32, @intFromEnum(Reg.fpsr));
/// FPCR bits that must be clear for the inline FP's fast path: RMode and FZ
/// (cpu/fp_fast.zig `applies`), FZ16 (jit/emit_fp16.zig keeps denormals), and AHP (the inline
/// conversions to and from half precision are IEEE's).
const fpcr_slow: u64 = fp.fpcr_ahp | fp.fpcr_fz | fp.fpcr_fz16 | 3 << fp.fpcr_rmode_shift;
const state_fast_tlb = @offsetOf(State, "fast_tlb") + @offsetOf(FastTlb, "el");

const Fn = struct {
    w: *Writer,
    layout: Layout,
    regime: Regime,
    blocks: []const RegionBlock,
    scratch: *Scratch,
    /// The first v128 scratch local (if the region has SIMD&FP ops).
    l_v128: u32,
    /// The flag accumulators (`Flag`).
    l_flags: u32,
    /// The first value local, and how many the blocks use.
    l_values: u32,
    n_values: u32 = 0,
    /// The value locals that are free in the block being emitted (a bit each).
    free_values: [ir.max_block_ops / 64 + 1]u64 = undefined,
    has_simd: bool,
    vregs: VRegs,
    /// The flags that inline code raised.
    raised: u3 = 0,
    /// Open structured instructions inside the function body.
    depth: u32 = 0,
    /// The block being emitted.
    index: u32 = 0,
    block: *const ir.Block = undefined,
    /// The `simd` op that jit/emit_simd.zig emitted together with the one before it, if any.
    fused: ?ir.Ref = null,
    /// Where the block is in the region's frame, and its page there.
    frame: u64 = 0,
    page: u8 = 0,
    /// The level of the `loop` around a block that branches to itself, if it does.
    self_loop: ?u32 = null,
    /// The level of the block's slow-exit tail (if the block has slow exits).
    slow_tail: ?u32 = null,
    /// The locals of the registers a block that loops keeps in locals while it runs, and the
    /// ones it writes (stored to `state` whenever it leaves).
    cached: [Reg.count]?u32 = @splat(null),
    cached_written: u64 = 0,
    /// The value each register holds, if the current block wrote it.
    known: [Reg.count]?ir.Ref = undefined,

    /// The most return sites an indirect branch compares its target with.
    const max_return_sites = 8;

    // Label levels (`depth` right after opening them).
    const exit_level = 1;
    const loop_level = 2;
    fn blockLevel(f: *const Fn, j: usize) u32 {
        return @intCast(2 + f.blocks.len - j);
    }

    fn br(f: *Fn, level: u32) void {
        f.w.op(.br);
        f.w.uleb(f.depth - level);
    }

    fn open(f: *Fn, o: Op, block_type: u8) void {
        f.w.op(o);
        f.w.byte(block_type);
        f.depth += 1;
    }

    fn close(f: *Fn) void {
        f.w.op(.end);
        f.depth -= 1;
    }

    /// A `br_if` to `level` that is mostly taken, with a branch hint that says so.
    fn brIfLikely(f: *Fn, level: u32) void {
        const sc = f.scratch;
        if (sc.n_hints < Scratch.max_hints) {
            sc.hints[sc.n_hints] = @intCast(f.w.len);
            sc.n_hints += 1;
        }
        f.w.op(.br_if);
        f.w.uleb(f.depth - level);
    }

    fn body(f: *Fn, nzcv_touched: bool, nzcv_written: bool) void {
        const w = f.w;
        if (nzcv_touched) {
            w.local(.local_get, l_state);
            w.mem(.i64_load, 3, state_nzcv);
            w.local(.local_set, l_nzcv);
        }
        w.local(.local_get, l_state);
        w.mem(.i64_load, 3, state_insns);
        w.local(.local_set, l_insns);
        w.local(.local_get, l_entry);
        w.local(.local_set, l_cur);
        if (f.has_simd) {
            f.loadFpcr();
            f.loadVRegs(simd.all_registers);
        }

        f.open(.block, void_block); // exit
        f.open(.loop, void_block); // dispatch
        for (0..f.blocks.len) |_| f.open(.block, void_block);
        w.local(.local_get, l_cur);
        w.op(.br_table);
        w.uleb(f.blocks.len);
        for (0..f.blocks.len) |j| w.uleb(j);
        w.uleb(0);
        for (f.blocks, 0..) |rb, i| {
            f.close();
            f.index = @intCast(i);
            f.block = rb.block;
            f.fused = null;
            f.frame = rb.pc;
            f.page = rb.page;
            f.emitBlock();
        }
        f.close(); // loop
        f.close(); // exit

        if (nzcv_written) {
            f.materializeFlags();
            w.local(.local_get, l_state);
            w.local(.local_get, l_nzcv);
            w.mem(.i64_store, 3, state_nzcv);
        }
        f.flushFlags(f.raised);
        w.local(.local_get, l_state);
        w.local(.local_get, l_pc);
        w.mem(.i64_store, 3, state_pc);
        w.local(.local_get, l_state);
        w.local(.local_get, l_insns);
        w.mem(.i64_store, 3, state_insns);
        w.local(.local_get, l_kind);
        w.op(.i32_eqz);
        f.open(.@"if", void_block);
        f.chain();
        f.close();
        w.local(.local_get, l_kind);
    }

    /// Returns `first_link` + the index of the link to `pc` if the region can go on there:
    /// see the file's comment.
    fn chain(f: *Fn) void {
        const w = f.w;
        const l = f.layout;
        const ctx: u64 = f.regime.ctx;
        f.pushNothingToDo();
        f.open(.@"if", void_block);
        // The slot: block_cache.zig `linkSlot`.
        w.local(.local_get, l_pc);
        w.i64Const(2);
        w.op(.i64_shr_u);
        w.i64Const(ctx << 40);
        w.op(.i64_xor);
        w.i64Const(0x9e37_79b9_7f4a_7c15);
        w.op(.i64_mul);
        w.i64Const(64 - @ctz(@as(u64, BlockCache.links_len)));
        w.op(.i64_shr_u);
        w.op(.i32_wrap_i64);
        w.local(.local_tee, l_cur);
        w.i32Const(@ctz(@as(u32, @sizeOf(BlockCache.Link))));
        w.op(.i32_shl);
        if (l.memory64) w.op(.i64_extend_i32_u);
        f.links();
        w.op(if (l.memory64) .i64_add else .i32_add);
        w.local(.local_set, l_entry_addr);
        const table = @offsetOf(BlockCache.Links, "table");
        w.local(.local_get, l_entry_addr);
        w.mem(.i64_load, 3, table + @offsetOf(BlockCache.Link, "va"));
        w.local(.local_get, l_pc);
        w.op(.i64_eq);
        w.local(.local_get, l_entry_addr);
        w.mem(.i64_load, 3, table + @offsetOf(BlockCache.Link, "tag"));
        f.links();
        w.mem(.i64_load, 3, @offsetOf(BlockCache.Links, "keys") + 8 * (ctx & 1));
        w.i64Const(ctx);
        w.op(.i64_or);
        w.op(.i64_eq);
        w.op(.i32_and);
        f.open(.@"if", void_block);
        w.local(.local_get, l_cur);
        w.i32Const(first_link);
        w.op(.i32_add);
        w.op(.@"return");
        f.close();
        f.close();
    }

    /// Pushes 1 if the dispatcher would find nothing to do here: the budget isn't used up, no other
    /// vCPU kicked this one (cpu/smp.zig), and no interrupt is pending (masked or not).
    fn pushNothingToDo(f: *Fn) void {
        const w = f.w;
        w.local(.local_get, l_insns);
        w.local(.local_get, l_state);
        w.atomic(.i64_load);
        w.byte(3);
        w.uleb(state_limit);
        w.op(.i64_lt_u);
        w.local(.local_get, l_state);
        w.mem(.i32_load, 2, state_irq);
        w.op(.i32_eqz);
        w.op(.i32_and);
    }

    /// Pushes the address of the vCPU's links (`State.links`).
    fn links(f: *Fn) void {
        f.w.local(.local_get, l_state);
        if (f.layout.memory64) f.w.mem(.i64_load, 3, state_links) else f.w.mem(.i32_load, 2, state_links);
    }

    fn emitBlock(f: *Fn) void {
        const w = f.w;
        const b = f.block;
        const s = f.scratch;
        // A block that branches to itself loops in place, without the dispatch.
        f.self_loop = null;
        const loops = switch (b.exit) {
            .jump => |pc| pc == b.pc,
            .branch => |branch| branch.nonzero == b.pc or branch.zero == b.pc,
            .indirect, .undefined, .system => false,
        };
        f.free_values = @splat(std.math.maxInt(u64));
        // A block that loops keeps the registers it uses in locals while it runs.
        f.cached = @splat(null);
        f.cached_written = 0;
        if (loops) {
            for (b.ops) |op| switch (op) {
                .get => |r| f.cache(r),
                .set => |o| {
                    f.cache(o.reg);
                    if (o.reg != .nzcv) f.cached_written |= bit(o.reg);
                },
                else => {},
            };
        }
        // Slow exits branch to the block's tail with the instruction's index (`slowExit`),
        // after its code: `after` skips the tail.
        f.slow_tail = null;
        const after = f.depth + 1;
        if (hasSlowExit(b)) {
            f.open(.block, void_block); // after
            f.open(.block, void_block); // the tail
            f.slow_tail = f.depth;
        }
        if (loops) {
            f.open(.loop, void_block);
            f.self_loop = f.depth;
        }
        w.local(.local_get, l_insns);
        w.i64Const(b.insns);
        w.op(.i64_add);
        w.local(.local_set, l_insns);

        // Register reads followed by a write of the same register in this block are copied.
        var later: u64 = 0;
        var k = b.ops.len;
        while (k > 0) {
            k -= 1;
            switch (b.ops[k]) {
                .get => |r| s.copy[k] = later & bit(r) != 0,
                .set => |o| later |= bit(o.reg),
                else => {},
            }
        }
        f.analyzeFlags();
        f.findRuns();

        // A value's local is free again after its last reader. Addresses that nothing reads (of
        // joined accesses, and an exit's that `emitExit` has as a constant) are left out: from the
        // end, so chains of additions are.
        const n: u32 = @intCast(b.ops.len);
        @memset(s.last[0..n], 0);
        @memset(s.slot[0..n], no_slot);
        var buf: [max_reads]ir.Ref = undefined;
        switch (b.exit) {
            .branch => |branch| s.last[s.origin[branch.cond]] = n,
            .indirect => |r| if (b.ops[r] != .pcrel) {
                s.last[s.origin[r]] = n;
            },
            .jump, .undefined, .system => {},
        }
        k = n;
        while (k > 0) {
            k -= 1;
            if (f.unread(k)) continue;
            for (f.reads(@intCast(k), &buf)) |d| s.last[d] = @max(s.last[d], @as(u32, @intCast(k)));
        }
        f.known = @splat(null);
        for (b.ops, 0..) |op, i| {
            if (f.unread(i)) continue;
            f.emitOp(@intCast(i), op);
            for (f.reads(@intCast(i), &buf)) |d| f.release(d, @intCast(i));
        }
        f.emitExit();
        if (loops) f.close();
        if (f.slow_tail != null) {
            f.br(after);
            f.close();
            f.slow_tail = null;
            f.flushCached();
            // state.pc = the instruction's PC, and its block's count is taken back from it on.
            f.pushPc(b.pc);
            w.local(.local_get, l_slow_insn);
            w.op(.i64_extend_i32_u);
            w.i64Const(2);
            w.op(.i64_shl);
            w.op(.i64_add);
            w.local(.local_set, l_pc);
            w.i32Const(@intFromEnum(Exit.slow));
            w.local(.local_set, l_kind);
            w.local(.local_get, l_insns);
            w.i64Const(b.insns);
            w.op(.i64_sub);
            w.local(.local_get, l_slow_insn);
            w.op(.i64_extend_i32_u);
            w.op(.i64_add);
            w.local(.local_set, l_insns);
            f.br(exit_level);
            f.close();
        }
    }

    /// Whether op `k` is an address that nothing reads.
    fn unread(f: *const Fn, k: usize) bool {
        return switch (f.block.ops[k]) {
            .add, .pcrel => f.scratch.last[k] == 0,
            else => false,
        };
    }

    /// Keeps register `r` in a local while the block runs (loaded now, before its loop).
    fn cache(f: *Fn, r: Reg) void {
        if (r == .nzcv or f.cached[@intFromEnum(r)] != null) return;
        const l = f.l_values + f.takeValue();
        f.cached[@intFromEnum(r)] = l;
        f.w.local(.local_get, l_state);
        f.w.mem(.i64_load, 3, state_regs + 8 * @as(u64, @intFromEnum(r)));
        f.w.local(.local_set, l);
    }

    /// Stores the cached registers the block writes to `state`, before it leaves.
    fn flushCached(f: *Fn) void {
        const w = f.w;
        for (f.cached, 0..) |cached, r| {
            const l = cached orelse continue;
            if (f.cached_written >> @intCast(r) & 1 == 0) continue;
            w.local(.local_get, l_state);
            w.local(.local_get, l);
            w.mem(.i64_store, 3, state_regs + 8 * r);
        }
    }

    /// Whether a block can take a slow exit: its memory accesses, and exits the engine
    /// performs.
    fn hasSlowExit(b: *const ir.Block) bool {
        if (b.exit == .undefined or b.exit == .system) return true;
        for (b.ops) |op| switch (op) {
            .load, .store, .store_excl, .atomic, .cas, .vload, .vstore => return true,
            else => {},
        };
        return false;
    }

    const no_slot = std.math.maxInt(u32);
    const max_reads = 4 * 7;

    /// The values (as their `origin`) whose locals op `k` may read: its operands, and, for a
    /// flag op it reads, that op's operands (a condition or NZCV write may read them in its
    /// place), and the operand of a NOT among those (`fusion` compares with it). A joined access
    /// doesn't read its address.
    fn reads(f: *const Fn, k: ir.Ref, buf: *[max_reads]ir.Ref) []const ir.Ref {
        const s = f.scratch;
        var n: usize = 0;
        var ops: [4]ir.Ref = undefined;
        const all = operands(f.block.ops[k], &ops);
        for (if (s.delta[k] != 0) all[1..] else all) |ref| {
            const d = s.origin[ref];
            buf[n] = d;
            n += 1;
            const flag_op = f.block.ops[d];
            if (flag_op != .nzcv_adc and flag_op != .nzcv_logic) continue;
            var flag_ops: [4]ir.Ref = undefined;
            for (operands(flag_op, &flag_ops)) |r| {
                const e = s.origin[r];
                buf[n] = e;
                n += 1;
                switch (f.block.ops[e]) {
                    .not => |o| {
                        buf[n] = s.origin[o.a];
                        n += 1;
                    },
                    else => {},
                }
            }
        }
        return buf[0..n];
    }

    /// A local for value `k`: the first free one.
    fn takeValue(f: *Fn) u32 {
        for (&f.free_values, 0..) |*word, i| if (word.* != 0) {
            const b: u6 = @intCast(@ctz(word.*));
            word.* &= ~(@as(u64, 1) << b);
            const slot: u32 = @intCast(i * 64 + b);
            f.n_values = @max(f.n_values, slot + 1);
            return slot;
        };
        unreachable;
    }

    /// Frees value `d`'s local if op `i` is its last reader.
    fn release(f: *Fn, d: ir.Ref, i: u32) void {
        const s = f.scratch;
        if (s.last[d] != i or s.slot[d] == no_slot) return;
        f.free_values[s.slot[d] / 64] |= @as(u64, 1) << @intCast(s.slot[d] % 64);
        s.slot[d] = no_slot;
    }

    /// Finds the flag ops of the block whose value only goes to NZCV and to conditions that
    /// `fusedCond` handles: those can be lazy. Also fills `origin` as `emitOp` will.
    fn analyzeFlags(f: *Fn) void {
        const s = f.scratch;
        const ops = f.block.ops;
        f.known = @splat(null);
        for (ops, 0..) |op, k| {
            s.origin[k] = @intCast(k);
            s.lazy[k] = op == .nzcv_adc or op == .nzcv_logic;
            switch (op) {
                .get => |r| if (f.known[@intFromEnum(r)]) |v| {
                    s.origin[k] = s.origin[v];
                },
                .set => |o| f.known[@intFromEnum(o.reg)] = o.v,
                else => {},
            }
        }
        for (ops) |op| {
            var buf: [4]ir.Ref = undefined;
            for (operands(op, &buf)) |ref| {
                const d = s.origin[ref];
                if (!s.lazy[d]) continue;
                const ok = switch (op) {
                    .set => |o| o.reg == .nzcv,
                    .cond => |o| f.fusable(o.cond, ops[d]),
                    else => false,
                };
                if (!ok) s.lazy[d] = false;
            }
        }
        switch (f.block.exit) {
            .branch => |b| s.lazy[s.origin[b.cond]] = false,
            .indirect => |r| s.lazy[s.origin[r]] = false,
            .jump, .undefined, .system => {},
        }
    }

    /// Finds the accesses of one instruction to consecutive bytes (LDP, STP, LD1 and ST1 of
    /// several registers, DC ZVA): the first checks all of the bytes (one TLB lookup), and the
    /// others use its address, which stays in `l_off` between them. Joining the accesses of
    /// several instructions would save more lookups, but makes Linux slower: each of them needs
    /// its own way out then.
    fn findRuns(f: *Fn) void {
        const s = f.scratch;
        const ops = f.block.ops;
        @memset(s.span[0..ops.len], 0);
        @memset(s.delta[0..ops.len], 0);
        var first: usize = 0;
        var run: ?Access = null;
        for (ops, 0..) |op, k| {
            const a = Access.of(op) orelse switch (op) {
                .imm, .get, .set, .add => continue,
                else => {
                    run = null;
                    continue;
                },
            };
            if (run) |r| if (a.insn == r.insn and a.store == r.store and a.unpriv == r.unpriv and
                r.bytes + a.bytes <= max_span and f.offsetFrom(r.addr, a.addr) == r.bytes)
            {
                s.delta[k] = r.bytes;
                s.span[first] = r.bytes + a.bytes;
                run.?.bytes += a.bytes;
                continue;
            };
            first = k;
            run = a;
        }
    }

    /// The most bytes one check covers: DC ZVA's block, or LD1's four registers.
    const max_span = 64;

    /// A plain load or store.
    const Access = struct {
        addr: ir.Ref,
        bytes: u8,
        insn: u8,
        store: bool,
        unpriv: bool = false,

        fn of(op: ir.Op) ?Access {
            return switch (op) {
                .load => |o| .{ .addr = o.addr, .bytes = o.size.bytes(), .insn = o.insn, .store = false, .unpriv = o.unpriv },
                .store => |o| .{ .addr = o.addr, .bytes = o.size.bytes(), .insn = o.insn, .store = true, .unpriv = o.unpriv },
                .vload => |o| .{ .addr = o.addr, .bytes = o.bytes, .insn = o.insn, .store = false },
                .vstore => |o| .{ .addr = o.addr, .bytes = o.bytes, .insn = o.insn, .store = true },
                else => null,
            };
        }
    };

    /// How far value `ref` is after value `from`, if it is that plus constants.
    fn offsetFrom(f: *const Fn, from: ir.Ref, ref: ir.Ref) ?u64 {
        const s = f.scratch;
        var at = s.origin[ref];
        var offset: u64 = 0;
        while (at != s.origin[from]) switch (f.block.ops[at]) {
            .add => |o| {
                if (o.width != .x) return null;
                offset +%= switch (f.opAt(o.b)) {
                    .imm => |v| v,
                    else => return null,
                };
                at = s.origin[o.a];
            },
            else => return null,
        };
        return offset;
    }

    /// Computes NZCV from the lazy flags, if they are lazy.
    fn materializeFlags(f: *Fn) void {
        const w = f.w;
        w.local(.local_get, l_flags_kind);
        f.open(.@"if", void_block);
        w.local(.local_get, l_flags_kind);
        w.i32Const(@intFromEnum(FlagsKind.logic_x));
        w.op(.i32_lt_u);
        f.open(.@"if", @intFromEnum(ValType.i64));
        for ([_]ir.Width{ .x, .w }, 0..) |width, i| {
            if (i == 0) {
                w.local(.local_get, l_flags_kind);
                w.i32Const(@intFromEnum(FlagsKind.adc_x));
                w.op(.i32_eq);
                f.open(.@"if", @intFromEnum(ValType.i64));
            } else w.op(.@"else");
            for (0..3) |j| {
                w.local(.local_get, l_flags + @as(u32, @intCast(j)));
                if (j < 2) f.mask(width);
                w.local(.local_set, l_scratch + @as(u32, @intCast(j)));
            }
            f.adcFlags(width);
        }
        f.close();
        w.op(.@"else");
        for ([_]ir.Width{ .x, .w }, 0..) |width, i| {
            if (i == 0) {
                w.local(.local_get, l_flags_kind);
                w.i32Const(@intFromEnum(FlagsKind.logic_x));
                w.op(.i32_eq);
                f.open(.@"if", @intFromEnum(ValType.i64));
            } else w.op(.@"else");
            w.local(.local_get, l_flags);
            w.local(.local_set, l_scratch);
            f.logicFlags(width);
        }
        f.close();
        f.close();
        w.local(.local_set, l_nzcv);
        w.i32Const(@intFromEnum(FlagsKind.nzcv));
        w.local(.local_set, l_flags_kind);
        f.close();
    }
    pub fn push(f: *Fn, ref: ir.Ref) void {
        switch (f.scratch.vals[ref]) {
            .imm => |v| f.w.i64Const(v),
            .reg => |l| f.w.local(.local_get, l),
            .local => f.w.local(.local_get, f.l_values + f.scratch.slot[f.scratch.origin[ref]]),
        }
    }

    /// Stores the i64 on the stack as value `k`.
    pub fn result(f: *Fn, k: ir.Ref) void {
        f.scratch.slot[k] = f.takeValue();
        f.w.local(.local_set, f.l_values + f.scratch.slot[k]);
        f.scratch.vals[k] = .local;
        f.scratch.origin[k] = k;
    }

    // For jit/emit_simd.zig and jit/emit_fp.zig.

    /// Op `k` has no (general-purpose) result.
    pub fn noResult(f: *Fn, k: ir.Ref) void {
        f.scratch.vals[k] = .{ .imm = 0 };
        f.scratch.origin[k] = k;
    }

    /// Calls the engine's helper for `simd` op `o`, which pushes its i64 result. `state.v` is
    /// exact already (registers are written through); the locals of what the helper writes
    /// are loaded again after it. FPSR and FPCR are made exact for, and read again after, an
    /// MRS or MSR of them.
    pub fn helper(f: *Fn, o: ir.Simd) void {
        const w = f.w;
        const status = isStatusRegister(o.insn);
        if (status) f.flushFlags(std.math.maxInt(u3));
        w.local(.local_get, l_state);
        w.i32Const(o.insn);
        w.i32Const(o.aux);
        f.push(o.a);
        w.op(.call);
        w.uleb(0);
        if (status) f.loadFpcr();
        f.loadVRegs(simd.writes(o.insn, o.aux));
    }

    fn isStatusRegister(insn: u32) bool {
        return insn >> 22 == 0b1101010100;
    }

    /// Loads the locals of the cached registers in `regs` from `state.v`.
    fn loadVRegs(f: *Fn, regs: u64) void {
        const w = f.w;
        for (f.vregs.local, 0..) |l, r| {
            if (l == VRegs.none or regs >> @intCast(r) & 1 == 0) continue;
            w.local(.local_get, l_state);
            emit_simd.op(w, .v128_load);
            w.byte(4);
            w.uleb(state_v + 16 * r);
            w.local(.local_set, l);
        }
    }

    fn loadFpcr(f: *Fn) void {
        const w = f.w;
        w.local(.local_get, l_state);
        w.mem(.i64_load, 3, state_fpcr);
        w.i64Const(fpcr_slow);
        w.op(.i64_and);
        w.op(.i32_wrap_i64);
        w.local(.local_set, l_fpcr_slow);
    }

    /// FPSR |= the flags in `which` that were raised; clears their accumulators. (Before an MRS
    /// or MSR, all of them: blocks emitted later may run before it, through a back edge.)
    fn flushFlags(f: *Fn, which: u3) void {
        const w = f.w;
        if (which == 0) return;
        w.local(.local_get, l_state);
        w.local(.local_get, l_state);
        w.mem(.i64_load, 3, state_fpsr);
        for ([_]Flag{ .ixc, .qc, .ufc }) |flag| {
            if (which >> @intFromEnum(flag) & 1 == 0) continue;
            const l = f.l_flags + @intFromEnum(flag);
            w.local(.local_get, l);
            emit_simd.op(w, .v128_any_true);
            w.op(.i64_extend_i32_u);
            w.i64Const(flag.shift());
            w.op(.i64_shl);
            w.op(.i64_or);
            emit_simd.constant(w, 0);
            w.local(.local_set, l);
        }
        w.mem(.i64_store, 3, state_fpsr);
    }

    // The interface of jit/emit_simd.zig and jit/emit_fp.zig to the SIMD&FP state.

    /// Pushes Vn.
    pub fn getV(f: *Fn, n: u8) void {
        const l = f.vregs.local[n];
        if (l != VRegs.none) return f.w.local(.local_get, l);
        f.w.local(.local_get, l_state);
        emit_simd.op(f.w, .v128_load);
        f.w.byte(4);
        f.w.uleb(state_v + 16 * @as(u64, n));
    }

    /// Vd = the v128 on top (with the state local below it).
    pub fn storeV(f: *Fn, d: u8) void {
        const l = f.vregs.local[d];
        if (l != VRegs.none) f.w.local(.local_tee, l);
        emit_simd.op(f.w, .v128_store);
        f.w.byte(4);
        f.w.uleb(state_v + 16 * @as(u64, d));
    }

    /// Pushes non-zero (an i32) if FPCR rules out the inline FP's fast path.
    pub fn fpcrSlow(f: *Fn) void {
        f.w.local(.local_get, l_fpcr_slow);
    }

    /// Raises `flag` if any lane of the v128 mask on the stack is set (consumes it).
    pub fn raise(f: *Fn, flag: Flag) void {
        const l = f.l_flags + @intFromEnum(flag);
        f.w.local(.local_get, l);
        emit_simd.op(f.w, .v128_or);
        f.w.local(.local_set, l);
        f.raised |= @as(u3, 1) << @intFromEnum(flag);
    }

    /// Opens an `if` for when IXC isn't set yet, neither in `state.fpsr` nor raised here since
    /// (`ifEnd` closes it): what the code in it finds out is of no use otherwise. IXC stays set
    /// until the guest clears it, so the code mostly doesn't run, and the accumulator keeps what
    /// `state.fpsr` said.
    pub fn ifExact(f: *Fn) void {
        const w = f.w;
        const l = f.l_flags + @intFromEnum(Flag.ixc);
        for (0..2) |i| {
            if (i == 1) {
                w.local(.local_get, l_state);
                w.mem(.i64_load, 3, state_fpsr);
                w.i64Const(fp.ixc);
                w.op(.i64_and);
                emit_simd.op(w, .i64x2_splat);
                w.local(.local_set, l);
            }
            w.local(.local_get, l);
            emit_simd.op(w, .v128_any_true);
            w.op(.i32_eqz);
            w.op(.@"if");
            w.byte(void_block);
        }
    }

    /// Closes `ifExact`'s, which has `exact_levels` labels.
    pub fn ifEnd(f: *Fn) void {
        for (0..exact_levels) |_| f.w.op(.end);
    }

    /// v128 scratch local `i`.
    pub fn vlocal(f: *const Fn, i: u32) u32 {
        std.debug.assert(i < n_vscratch);
        return f.l_v128 + i;
    }

    /// The ops of the block being emitted.
    pub fn opsOf(f: *const Fn) []const ir.Op {
        return f.block.ops;
    }

    /// i32 scratch local `i`.
    pub fn ilocal(f: *const Fn, i: u32) u32 {
        std.debug.assert(f.has_simd and i < n_iscratch);
        return f.l_values - n_iscratch + i;
    }

    /// Pushes 1 if condition `c` holds for the NZCV value `nzcv`, else 0 (an i64).
    pub fn condition(f: *Fn, nzcv: ir.Ref, c: ir.Cond) void {
        f.cond(.{ .nzcv = nzcv, .cond = c });
    }

    fn mask(f: *Fn, width: ir.Width) void {
        if (width == .w) {
            f.w.i64Const(m32);
            f.w.op(.i64_and);
        }
    }

    fn opAt(f: *const Fn, ref: ir.Ref) ir.Op {
        return f.block.ops[f.scratch.origin[ref]];
    }

    fn emitOp(f: *Fn, k: ir.Ref, op: ir.Op) void {
        const w = f.w;
        const s = f.scratch;
        switch (op) {
            .imm => |v| {
                s.vals[k] = .{ .imm = v };
                s.origin[k] = k;
            },
            .pcrel => |v| {
                f.pushPc(v);
                f.result(k);
            },
            .get => |r| {
                if (f.known[@intFromEnum(r)]) |v| {
                    s.vals[k] = s.vals[v];
                    s.origin[k] = s.origin[v];
                    return;
                }
                if (f.cached[@intFromEnum(r)]) |l| {
                    if (s.copy[k]) {
                        w.local(.local_get, l);
                        f.result(k);
                    } else {
                        s.vals[k] = .{ .reg = l };
                        s.origin[k] = k;
                    }
                    return;
                }
                if (r != .nzcv) {
                    w.local(.local_get, l_state);
                    w.mem(.i64_load, 3, state_regs + 8 * @as(u64, @intFromEnum(r)));
                    return f.result(k);
                }
                f.materializeFlags();
                if (s.copy[k]) {
                    w.local(.local_get, l_nzcv);
                    f.result(k);
                } else {
                    s.vals[k] = .{ .reg = l_nzcv };
                    s.origin[k] = k;
                }
            },
            .set => |o| {
                f.known[@intFromEnum(o.reg)] = o.v;
                if (o.reg == .nzcv) return f.setFlags(o.v);
                if (f.cached[@intFromEnum(o.reg)]) |l| {
                    f.push(o.v);
                    return w.local(.local_set, l);
                }
                w.local(.local_get, l_state);
                f.push(o.v);
                w.mem(.i64_store, 3, state_regs + 8 * @as(u64, @intFromEnum(o.reg)));
            },

            .add => |o| f.bin(k, o, .i64_add),
            .sub => |o| f.bin(k, o, .i64_sub),
            .mul => |o| f.bin(k, o, .i64_mul),
            .@"and" => |o| f.bin(k, o, .i64_and),
            .@"or" => |o| f.bin(k, o, .i64_or),
            .xor => |o| f.bin(k, o, .i64_xor),
            .shl => |o| {
                f.push(o.a);
                f.push(o.b);
                if (o.width == .w) {
                    w.i64Const(31);
                    w.op(.i64_and);
                }
                w.op(.i64_shl);
                f.mask(o.width);
                f.result(k);
            },
            .lshr => |o| {
                f.push(o.a);
                f.mask(o.width);
                f.push(o.b);
                if (o.width == .w) {
                    w.i64Const(31);
                    w.op(.i64_and);
                }
                w.op(.i64_shr_u);
                f.result(k);
            },
            .ashr => |o| f.shift32(k, o, .i64_shr_s, .i32_shr_s),
            .ror => |o| f.shift32(k, o, .i64_rotr, .i32_rotr),
            .udiv => |o| f.div(k, o, false),
            .sdiv => |o| f.div(k, o, true),
            .umulh => |o| f.mulh(k, o, false),
            .smulh => |o| f.mulh(k, o, true),

            .not => |o| {
                f.push(o.a);
                w.i64Const(std.math.maxInt(u64));
                w.op(.i64_xor);
                f.mask(o.width);
                f.result(k);
            },
            .clz => |o| {
                f.push(o.a);
                if (o.width == .w) {
                    w.op(.i32_wrap_i64);
                    w.op(.i32_clz);
                    w.op(.i64_extend_i32_u);
                } else w.op(.i64_clz);
                f.result(k);
            },
            .cls => |o| {
                // clz(a ^ (a >> 1)) - 1, with an arithmetic shift.
                if (o.width == .w) {
                    f.push(o.a);
                    w.op(.i32_wrap_i64);
                    f.push(o.a);
                    w.op(.i32_wrap_i64);
                    w.i32Const(1);
                    w.op(.i32_shr_s);
                    w.op(.i32_xor);
                    w.op(.i32_clz);
                    w.i32Const(1);
                    w.op(.i32_sub);
                    w.op(.i64_extend_i32_u);
                } else {
                    f.push(o.a);
                    f.push(o.a);
                    w.i64Const(1);
                    w.op(.i64_shr_s);
                    w.op(.i64_xor);
                    w.op(.i64_clz);
                    w.i64Const(1);
                    w.op(.i64_sub);
                }
                f.result(k);
            },
            .rbit => |o| {
                f.push(o.a);
                f.mask(o.width);
                w.local(.local_set, l_scratch);
                const shift: u6 = if (o.width == .w) 32 else 0;
                f.swapBits(1, @as(u64, 0x5555_5555_5555_5555) >> shift);
                f.swapBits(2, @as(u64, 0x3333_3333_3333_3333) >> shift);
                f.swapBits(4, @as(u64, 0x0f0f_0f0f_0f0f_0f0f) >> shift);
                f.byteSwap(o.width, false);
                f.result(k);
            },
            .rev => |o| {
                f.push(o.a);
                f.mask(o.width);
                w.local(.local_set, l_scratch);
                f.byteSwap(o.width, false);
                f.result(k);
            },
            .rev16 => |o| {
                f.push(o.a);
                w.i64Const(8);
                w.op(.i64_shr_u);
                w.i64Const(0x00ff_00ff_00ff_00ff);
                w.op(.i64_and);
                f.push(o.a);
                w.i64Const(8);
                w.op(.i64_shl);
                w.i64Const(0xff00_ff00_ff00_ff00);
                w.op(.i64_and);
                w.op(.i64_or);
                f.mask(o.width);
                f.result(k);
            },
            .rev32 => |o| {
                f.push(o.a);
                w.local(.local_set, l_scratch);
                f.byteSwap(.x, true);
                f.mask(o.width);
                f.result(k);
            },
            .sext => |o| {
                f.push(o.a);
                switch (o.from) {
                    .b8 => w.op(.i64_extend8_s),
                    .b16 => w.op(.i64_extend16_s),
                    .b32 => w.op(.i64_extend32_s),
                    .b64 => {},
                }
                f.mask(o.width);
                f.result(k);
            },
            .zext => |o| {
                f.push(o.a);
                if (o.from != .b64) {
                    w.i64Const((@as(u64, 1) << @intCast(o.from.bits())) - 1);
                    w.op(.i64_and);
                }
                f.mask(o.width);
                f.result(k);
            },

            .adc => |o| {
                f.push(o.a);
                f.push(o.b);
                w.op(.i64_add);
                f.push(o.c);
                w.op(.i64_add);
                f.mask(o.width);
                f.result(k);
            },
            .nzcv_adc => |o| {
                s.origin[k] = k;
                if (s.lazy[k]) return;
                f.push(o.a);
                if (o.width == .w) f.mask(.w);
                w.local(.local_set, l_scratch);
                f.push(o.b);
                if (o.width == .w) f.mask(.w);
                w.local(.local_set, l_scratch + 1);
                f.push(o.c);
                w.local(.local_set, l_scratch + 2);
                f.adcFlags(o.width);
                f.result(k);
            },
            .nzcv_logic => |o| {
                s.origin[k] = k;
                if (s.lazy[k]) return;
                f.push(o.a);
                w.local(.local_set, l_scratch);
                f.logicFlags(o.width);
                f.result(k);
            },
            .cond => |o| {
                if (!f.fusedCond(o)) f.cond(o);
                f.result(k);
            },
            .select => |o| {
                f.push(o.t);
                f.push(o.f);
                f.push(o.c);
                w.i64Const(0);
                w.op(.i64_ne);
                w.op(.select);
                f.mask(o.width);
                f.result(k);
            },

            .load => |o| {
                const at = f.access(k, o.addr, o.size.bytes(), o.insn, false, o.unpriv);
                const loads = [4][2]Op{
                    .{ .i64_load8_u, .i64_load8_s },
                    .{ .i64_load16_u, .i64_load16_s },
                    .{ .i64_load32_u, .i64_load32_s },
                    .{ .i64_load, .i64_load },
                };
                w.mem(loads[@intFromEnum(o.size)][@intFromBool(o.signed)], 0, at);
                if (o.signed) f.mask(o.width);
                f.result(k);
            },
            .store => |o| {
                const at = f.access(k, o.addr, o.size.bytes(), o.insn, true, o.unpriv);
                f.push(o.v);
                const stores = [4]Op{ .i64_store8, .i64_store16, .i64_store32, .i64_store };
                w.mem(stores[@intFromEnum(o.size)], 0, at);
            },
            .store_excl => |o| f.storeExcl(k, o),
            .atomic => |o| f.atomicRmw(k, o),
            .cas => |o| f.cas(k, o),
            .crc32 => |o| f.crc32(k, o),
            // After the checks (no partial transfers): a load writes the register (its local
            // and `state.v`), with the rest cleared; a store reads it.
            .vload => |o| {
                const at = f.access(k, o.addr, o.bytes, o.insn, false, false);
                w.local(.local_set, l_entry_addr);
                w.local(.local_get, l_state);
                if (o.bytes == 16) {
                    w.local(.local_get, l_entry_addr);
                    emit_simd.op(w, .v128_load);
                    w.byte(0);
                    w.uleb(at);
                } else {
                    const loads = [4]Op{ .i64_load8_u, .i64_load16_u, .i64_load32_u, .i64_load };
                    emit_simd.constant(w, 0);
                    w.local(.local_get, l_entry_addr);
                    w.mem(loads[std.math.log2_int(u8, o.bytes)], 0, at);
                    emit_simd.op(w, .i64x2_replace_lane);
                    w.byte(0);
                }
                f.storeV(o.reg);
            },
            .vstore => |o| {
                const at = f.access(k, o.addr, o.bytes, o.insn, true, false);
                w.local(.local_set, l_entry_addr);
                w.local(.local_get, l_entry_addr);
                f.getV(o.reg);
                if (o.bytes == 16) {
                    emit_simd.op(w, .v128_store);
                    w.byte(0);
                    w.uleb(at);
                } else {
                    const stores = [4]Op{ .i64_store8, .i64_store16, .i64_store32, .i64_store };
                    emit_simd.op(w, .i64x2_extract_lane);
                    w.byte(0);
                    w.mem(stores[std.math.log2_int(u8, o.bytes)], 0, at);
                }
            },
            // Wasm SIMD where jit/emit_simd.zig knows the instruction, else the engine's helper
            // (imported function 0): it only touches what no local holds.
            .simd => |o| emit_simd.emitOp(f, k, o),
            .fence => {
                w.atomic(.fence);
                w.byte(0);
            },
        }
    }

    fn bin(f: *Fn, k: ir.Ref, o: ir.Bin, wasm_op: Op) void {
        f.push(o.a);
        f.push(o.b);
        f.w.op(wasm_op);
        f.mask(o.width);
        f.result(k);
    }

    /// ASR and ROR: the 32-bit forms need the 32-bit wasm op.
    fn shift32(f: *Fn, k: ir.Ref, o: ir.Bin, op64: Op, op32: Op) void {
        const w = f.w;
        f.push(o.a);
        if (o.width == .w) {
            w.op(.i32_wrap_i64);
            f.push(o.b);
            w.op(.i32_wrap_i64);
            w.op(op32);
            w.op(.i64_extend_i32_u);
        } else {
            f.push(o.b);
            w.op(op64);
        }
        f.result(k);
    }

    /// STXR/STLXR: an atomic compare-exchange where the address is marked. A misaligned one
    /// (an alignment fault) and the usual reasons of a store take the slow exit.
    fn storeExcl(f: *Fn, k: ir.Ref, o: ir.StoreExcl) void {
        const w = f.w;
        const bytes = o.size.bytes();
        if (bytes > 1) {
            f.push(o.addr);
            w.i64Const(bytes - 1);
            w.op(.i64_and);
            w.op(.i64_eqz);
            w.op(.i32_eqz);
            f.open(.@"if", void_block);
            f.slowExit(o.insn);
            f.close();
        }
        f.push(o.mark);
        f.push(o.addr);
        w.op(.i64_ne);
        f.open(.@"if", @intFromEnum(ValType.i64));
        w.i64Const(1);
        w.op(.@"else");
        f.address(o.addr, bytes, o.insn, true, false);
        f.push(o.expected);
        f.push(o.v);
        const ops = [4]AtomicOp{ .i64_rmw8_cmpxchg_u, .i64_rmw16_cmpxchg_u, .i64_rmw32_cmpxchg_u, .i64_rmw_cmpxchg };
        w.atomic(ops[@intFromEnum(o.size)]);
        w.byte(@intFromEnum(o.size));
        w.uleb(f.layout.ram);
        // The old value (zero-extended) against the expected one (as wide as the access).
        f.push(o.expected);
        if (bytes < 8) {
            w.i64Const((@as(u64, 1) << @intCast(8 * @as(u32, bytes))) - 1);
            w.op(.i64_and);
        }
        w.op(.i64_ne);
        w.op(.i64_extend_i32_u);
        f.close();
        f.result(k);
    }

    /// A misaligned atomic (an alignment fault) takes the slow exit, then the usual reasons of
    /// a store. Leaves the access's address (`l_off`, as an address) on the stack.
    fn atomicAddress(f: *Fn, addr: ir.Ref, size: ir.Size, insn: u8) void {
        const w = f.w;
        const bytes = size.bytes();
        if (bytes > 1) {
            f.push(addr);
            w.i64Const(bytes - 1);
            w.op(.i64_and);
            w.op(.i64_eqz);
            w.op(.i32_eqz);
            f.open(.@"if", void_block);
            f.slowExit(insn);
            f.close();
        }
        f.address(addr, bytes, insn, true, false);
    }

    /// The access's address again, from `l_off`.
    fn offAddress(f: *Fn) void {
        f.w.local(.local_get, l_off);
        if (!f.layout.memory64) f.w.op(.i32_wrap_i64);
    }

    fn atomicMemarg(f: *Fn, o: AtomicOp, size: ir.Size) void {
        f.w.atomic(o);
        f.w.byte(@intFromEnum(size));
        f.w.uleb(f.layout.ram);
    }

    /// LDADD, LDCLR, LDEOR, LDSET, SWP: the wasm read-modify-write instruction (LDCLR is an
    /// AND with the complement). The max/min: a compare-exchange loop.
    fn atomicRmw(f: *Fn, k: ir.Ref, o: ir.Atomic) void {
        const w = f.w;
        f.atomicAddress(o.addr, o.size, o.insn);
        const z = @intFromEnum(o.size);
        const direct: ?[4]AtomicOp = switch (o.op) {
            .add => .{ .i64_rmw8_add_u, .i64_rmw16_add_u, .i64_rmw32_add_u, .i64_rmw_add },
            .clr => .{ .i64_rmw8_and_u, .i64_rmw16_and_u, .i64_rmw32_and_u, .i64_rmw_and },
            .eor => .{ .i64_rmw8_xor_u, .i64_rmw16_xor_u, .i64_rmw32_xor_u, .i64_rmw_xor },
            .set => .{ .i64_rmw8_or_u, .i64_rmw16_or_u, .i64_rmw32_or_u, .i64_rmw_or },
            .swp => .{ .i64_rmw8_xchg_u, .i64_rmw16_xchg_u, .i64_rmw32_xchg_u, .i64_rmw_xchg },
            .smax, .smin, .umax, .umin => null,
        };
        if (direct) |ops| {
            f.push(o.v);
            if (o.op == .clr) {
                w.i64Const(std.math.maxInt(u64));
                w.op(.i64_xor);
            }
            f.atomicMemarg(ops[z], o.size);
            f.result(k);
            return;
        }
        // old = the memory value (a guess: the compare-exchange checks it), then until the
        // compare-exchange finds old there: new = op(old, v), old = what it found.
        const old = l_scratch;
        const found = l_scratch + 1;
        const v = l_scratch + 2;
        const loads = [4]Op{ .i64_load8_u, .i64_load16_u, .i64_load32_u, .i64_load };
        w.mem(loads[z], 0, f.layout.ram);
        w.local(.local_set, old);
        // The operand as the comparison sees it: sign- or zero-extended from the size.
        const signed = o.op == .smax or o.op == .smin;
        f.push(o.v);
        if (z < 3) {
            if (signed) {
                w.op(([3]Op{ .i64_extend8_s, .i64_extend16_s, .i64_extend32_s })[z]);
            } else {
                w.i64Const((@as(u64, 1) << @intCast(8 * @as(u32, o.size.bytes()))) - 1);
                w.op(.i64_and);
            }
        }
        w.local(.local_set, v);
        f.open(.loop, void_block);
        const loop = f.depth;
        f.offAddress();
        w.local(.local_get, old);
        // Keep old where it wins: old >= v for max, old <= v for min.
        w.local(.local_get, old);
        w.local(.local_get, v);
        w.local(.local_get, old);
        if (signed and z < 3) w.op(([3]Op{ .i64_extend8_s, .i64_extend16_s, .i64_extend32_s })[z]);
        w.local(.local_get, v);
        w.op(switch (o.op) {
            .smax => .i64_ge_s,
            .smin => .i64_le_s,
            .umax => .i64_ge_u,
            .umin => .i64_le_u,
            else => unreachable,
        });
        w.op(.select);
        f.atomicMemarg(([4]AtomicOp{ .i64_rmw8_cmpxchg_u, .i64_rmw16_cmpxchg_u, .i64_rmw32_cmpxchg_u, .i64_rmw_cmpxchg })[z], o.size);
        w.local(.local_tee, found);
        w.local(.local_get, old);
        w.op(.i64_ne);
        f.open(.@"if", void_block);
        w.local(.local_get, found);
        w.local(.local_set, old);
        f.br(loop);
        f.close();
        f.close();
        w.local(.local_get, old);
        f.result(k);
    }

    /// CAS: a compare-exchange, whose result is the old value (zero-extended), as CAS's.
    fn cas(f: *Fn, k: ir.Ref, o: ir.Cas) void {
        f.atomicAddress(o.addr, o.size, o.insn);
        f.push(o.expected);
        f.push(o.v);
        f.atomicMemarg(([4]AtomicOp{ .i64_rmw8_cmpxchg_u, .i64_rmw16_cmpxchg_u, .i64_rmw32_cmpxchg_u, .i64_rmw_cmpxchg })[@intFromEnum(o.size)], o.size);
        f.result(k);
    }

    /// CRC32 and CRC32C through cpu/crc32.zig's tables, four bytes at a time (slicing by 4):
    /// x = crc ^ data; crc = (crc >> 8n) ^ table[n-1][x's byte 0] ^ ... ^ table[0][byte n-1].
    fn crc32(f: *Fn, k: ir.Ref, o: ir.Crc) void {
        const w = f.w;
        const crc = l_scratch;
        const data = l_scratch + 1;
        const x = l_scratch + 2;
        f.push(o.a);
        w.i64Const(0xffff_ffff);
        w.op(.i64_and);
        w.local(.local_set, crc);
        f.push(o.b);
        w.local(.local_set, data);
        const n: u32 = @min(o.size.bytes(), 4);
        for (0..@as(u32, if (o.size == .b64) 2 else 1)) |chunk| {
            if (chunk == 1) {
                w.local(.local_get, data);
                w.i64Const(32);
                w.op(.i64_shr_u);
                w.local(.local_set, data);
            }
            w.local(.local_get, crc);
            w.local(.local_get, data);
            w.op(.i64_xor);
            w.local(.local_set, x);
            if (n < 4) {
                w.local(.local_get, crc);
                w.i64Const(8 * n);
                w.op(.i64_shr_u);
            } else w.i64Const(0);
            for (0..n) |j| {
                w.local(.local_get, x);
                if (j != 0) {
                    w.i64Const(8 * j);
                    w.op(.i64_shr_u);
                }
                w.i64Const(0xff);
                w.op(.i64_and);
                w.i64Const(2);
                w.op(.i64_shl);
                if (!f.layout.memory64) w.op(.i32_wrap_i64);
                w.mem(.i64_load32_u, 2, f.layout.crc_tables + crc32_tables.tableOffset(o.c, n - 1 - @as(u32, @intCast(j))));
                w.op(.i64_xor);
            }
            w.local(.local_set, crc);
        }
        w.local(.local_get, crc);
        f.result(k);
    }

    /// UDIV/SDIV: x / 0 = 0 and INT_MIN / -1 = INT_MIN, where wasm would trap.
    fn div(f: *Fn, k: ir.Ref, o: ir.Bin, signed: bool) void {
        const w = f.w;
        const w32 = o.width == .w;
        f.push(o.b);
        if (w32) {
            w.op(.i32_wrap_i64);
            w.op(.i32_eqz);
        } else w.op(.i64_eqz);
        f.open(.@"if", @intFromEnum(ValType.i64));
        w.i64Const(0);
        w.op(.@"else");
        if (signed) {
            f.push(o.b);
            if (w32) {
                w.op(.i32_wrap_i64);
                w.i32Const(m32);
                w.op(.i32_eq);
            } else {
                w.i64Const(std.math.maxInt(u64));
                w.op(.i64_eq);
            }
            f.open(.@"if", @intFromEnum(ValType.i64));
            if (w32) {
                w.i32Const(0);
                f.push(o.a);
                w.op(.i32_wrap_i64);
                w.op(.i32_sub);
                w.op(.i64_extend_i32_u);
            } else {
                w.i64Const(0);
                f.push(o.a);
                w.op(.i64_sub);
            }
            w.op(.@"else");
        }
        f.push(o.a);
        if (w32) w.op(.i32_wrap_i64);
        f.push(o.b);
        if (w32) {
            w.op(.i32_wrap_i64);
            w.op(if (signed) .i32_div_s else .i32_div_u);
            w.op(.i64_extend_i32_u);
        } else w.op(if (signed) .i64_div_s else .i64_div_u);
        if (signed) f.close();
        f.close();
        f.result(k);
    }

    /// The high 64 bits of the 128-bit product, from 32-bit halves.
    fn mulh(f: *Fn, k: ir.Ref, o: ir.Bin, signed: bool) void {
        const w = f.w;
        const a = l_scratch;
        const b = l_scratch + 1;
        const a_lo = l_scratch + 2;
        const a_hi = l_scratch + 3;
        const b_lo = l_scratch + 4;
        const b_hi = l_scratch + 5;
        const mid = l_scratch + 6;
        f.push(o.a);
        w.local(.local_set, a);
        f.push(o.b);
        w.local(.local_set, b);
        for ([_][2]u32{ .{ a, a_lo }, .{ b, b_lo } }) |p| {
            w.local(.local_get, p[0]);
            w.i64Const(m32);
            w.op(.i64_and);
            w.local(.local_set, p[1]);
            w.local(.local_get, p[0]);
            w.i64Const(32);
            w.op(.i64_shr_u);
            w.local(.local_set, p[1] + 1);
        }
        // mid = a_hi * b_lo + (a_lo * b_lo >> 32)
        w.local(.local_get, a_hi);
        w.local(.local_get, b_lo);
        w.op(.i64_mul);
        w.local(.local_get, a_lo);
        w.local(.local_get, b_lo);
        w.op(.i64_mul);
        w.i64Const(32);
        w.op(.i64_shr_u);
        w.op(.i64_add);
        w.local(.local_set, mid);
        // a_lo = a_lo * b_hi + (mid & m32)
        w.local(.local_get, a_lo);
        w.local(.local_get, b_hi);
        w.op(.i64_mul);
        w.local(.local_get, mid);
        w.i64Const(m32);
        w.op(.i64_and);
        w.op(.i64_add);
        w.local(.local_set, a_lo);
        // a_hi * b_hi + (mid >> 32) + (a_lo >> 32)
        w.local(.local_get, a_hi);
        w.local(.local_get, b_hi);
        w.op(.i64_mul);
        w.local(.local_get, mid);
        w.i64Const(32);
        w.op(.i64_shr_u);
        w.op(.i64_add);
        w.local(.local_get, a_lo);
        w.i64Const(32);
        w.op(.i64_shr_u);
        w.op(.i64_add);
        if (signed) {
            // - (a < 0 ? b : 0) - (b < 0 ? a : 0)
            for ([_][2]u32{ .{ a, b }, .{ b, a } }) |p| {
                w.local(.local_get, p[0]);
                w.i64Const(63);
                w.op(.i64_shr_s);
                w.local(.local_get, p[1]);
                w.op(.i64_and);
                w.op(.i64_sub);
            }
        }
        f.result(k);
    }

    /// scratch = ((scratch >> n) & m) | ((scratch & m) << n)
    fn swapBits(f: *Fn, n: u6, m: u64) void {
        const w = f.w;
        w.local(.local_get, l_scratch);
        w.i64Const(n);
        w.op(.i64_shr_u);
        w.i64Const(m);
        w.op(.i64_and);
        w.local(.local_get, l_scratch);
        w.i64Const(m);
        w.op(.i64_and);
        w.i64Const(n);
        w.op(.i64_shl);
        w.op(.i64_or);
        w.local(.local_set, l_scratch);
    }

    /// Pushes the scratch with its bytes reversed (of the low 32 bits for `.w`). `words`
    /// reverses the bytes of each 32-bit half instead (REV32).
    fn byteSwap(f: *Fn, width: ir.Width, words: bool) void {
        const w = f.w;
        if (width == .w) {
            f.swapBits(8, 0x00ff_00ff);
            w.local(.local_get, l_scratch);
            w.op(.i32_wrap_i64);
            w.i32Const(16);
            w.op(.i32_rotr);
            w.op(.i64_extend_i32_u);
            return;
        }
        f.swapBits(8, 0x00ff_00ff_00ff_00ff);
        f.swapBits(16, 0x0000_ffff_0000_ffff);
        w.local(.local_get, l_scratch);
        if (!words) {
            w.i64Const(32);
            w.op(.i64_rotr);
        }
    }

    /// Writes NZCV with the flag op or value `v`: lazily if `v` is a lazy flag op.
    fn setFlags(f: *Fn, v: ir.Ref) void {
        const w = f.w;
        const s = f.scratch;
        const d = s.origin[v];
        if (!s.lazy[d]) {
            f.push(v);
            w.local(.local_set, l_nzcv);
            w.i32Const(@intFromEnum(FlagsKind.nzcv));
            w.local(.local_set, l_flags_kind);
            return;
        }
        const kind: FlagsKind = switch (f.block.ops[d]) {
            .nzcv_adc => |o| blk: {
                for ([_]ir.Ref{ o.a, o.b, o.c }, 0..) |ref, j| {
                    f.push(ref);
                    w.local(.local_set, l_flags + @as(u32, @intCast(j)));
                }
                break :blk if (o.width == .x) .adc_x else .adc_w;
            },
            .nzcv_logic => |o| blk: {
                f.push(o.a);
                w.local(.local_set, l_flags);
                break :blk if (o.width == .x) .logic_x else .logic_w;
            },
            else => unreachable,
        };
        w.i32Const(@intFromEnum(kind));
        w.local(.local_set, l_flags_kind);
    }

    /// Pushes the NZCV of a logical result in the scratch: N and Z, C = V = 0.
    fn logicFlags(f: *Fn, width: ir.Width) void {
        const w = f.w;
        w.local(.local_get, l_scratch);
        if (width == .w) {
            w.i64Const(1 << 31);
            w.op(.i64_and);
            w.local(.local_get, l_scratch);
            w.i64Const(m32);
            w.op(.i64_and);
        } else {
            w.i64Const(63);
            w.op(.i64_shr_u);
            w.i64Const(31);
            w.op(.i64_shl);
            w.local(.local_get, l_scratch);
        }
        w.op(.i64_eqz);
        w.op(.i64_extend_i32_u);
        w.i64Const(30);
        w.op(.i64_shl);
        w.op(.i64_or);
    }

    /// Pushes the NZCV of a + b + c, with a, b and c (0 or 1) in the first three scratch
    /// locals (a and b masked to 32 bits for `.w`).
    fn adcFlags(f: *Fn, width: ir.Width) void {
        const w = f.w;
        const a = l_scratch;
        const b = l_scratch + 1;
        const c = l_scratch + 2;
        const r = l_scratch + 3;
        w.local(.local_get, a);
        w.local(.local_get, b);
        w.op(.i64_add);
        w.local(.local_get, c);
        w.op(.i64_add);
        if (width == .w) {
            // The 33-bit sum is in c; its carry is bit 32.
            w.local(.local_tee, c);
            w.i64Const(m32);
            w.op(.i64_and);
            w.local(.local_tee, r);
            w.i64Const(1 << 31);
            w.op(.i64_and);
            w.local(.local_get, r);
            w.op(.i64_eqz);
            w.op(.i64_extend_i32_u);
            w.i64Const(30);
            w.op(.i64_shl);
            w.op(.i64_or);
            w.local(.local_get, c);
            w.i64Const(32);
            w.op(.i64_shr_u);
            w.i64Const(29);
            w.op(.i64_shl);
            w.op(.i64_or);
        } else {
            w.local(.local_tee, r);
            w.i64Const(63);
            w.op(.i64_shr_u);
            w.i64Const(31);
            w.op(.i64_shl);
            w.local(.local_get, r);
            w.op(.i64_eqz);
            w.op(.i64_extend_i32_u);
            w.i64Const(30);
            w.op(.i64_shl);
            w.op(.i64_or);
            // C = r < a, or r == a with a carry in.
            w.local(.local_get, r);
            w.local(.local_get, a);
            w.op(.i64_lt_u);
            w.local(.local_get, r);
            w.local(.local_get, a);
            w.op(.i64_eq);
            w.local(.local_get, c);
            w.op(.i32_wrap_i64);
            w.op(.i32_and);
            w.op(.i32_or);
            w.op(.i64_extend_i32_u);
            w.i64Const(29);
            w.op(.i64_shl);
            w.op(.i64_or);
        }
        // V = the sign bit of (a ^ r) & (b ^ r).
        w.local(.local_get, a);
        w.local(.local_get, r);
        w.op(.i64_xor);
        w.local(.local_get, b);
        w.local(.local_get, r);
        w.op(.i64_xor);
        w.op(.i64_and);
        w.i64Const(if (width == .w) 31 else 63);
        w.op(.i64_shr_u);
        w.i64Const(1);
        w.op(.i64_and);
        w.i64Const(28);
        w.op(.i64_shl);
        w.op(.i64_or);
    }

    /// ConditionHolds() on an NZCV value, as 0 or 1.
    fn cond(f: *Fn, o: ir.Test) void {
        const w = f.w;
        const c4 = @intFromEnum(o.cond);
        const Bit = struct {
            /// Pushes NZCV bit `n` (31 = N ... 28 = V) in bit 0, with garbage above.
            fn at(e: *Fn, nzcv: ir.Ref, n: u6) void {
                e.push(nzcv);
                e.w.i64Const(n);
                e.w.op(.i64_shr_u);
            }
        };
        switch (c4 >> 1) {
            0 => Bit.at(f, o.nzcv, 30), // Z
            1 => Bit.at(f, o.nzcv, 29), // C
            2 => Bit.at(f, o.nzcv, 31), // N
            3 => Bit.at(f, o.nzcv, 28), // V
            4 => { // C and not Z
                Bit.at(f, o.nzcv, 29);
                Bit.at(f, o.nzcv, 30);
                w.i64Const(std.math.maxInt(u64));
                w.op(.i64_xor);
                w.op(.i64_and);
            },
            5 => { // N == V
                Bit.at(f, o.nzcv, 31);
                Bit.at(f, o.nzcv, 28);
                w.op(.i64_xor);
                w.i64Const(1);
                w.op(.i64_xor);
            },
            6 => { // not Z and N == V
                Bit.at(f, o.nzcv, 30);
                Bit.at(f, o.nzcv, 31);
                Bit.at(f, o.nzcv, 28);
                w.op(.i64_xor);
                w.op(.i64_or);
                w.i64Const(1);
                w.op(.i64_xor);
            },
            7 => {
                w.i64Const(1);
                return;
            },
            else => unreachable,
        }
        w.i64Const(1);
        w.op(.i64_and);
        if (c4 & 1 == 1) {
            w.i64Const(1);
            w.op(.i64_xor);
        }
    }

    /// How `fusedCond` computes a condition without NZCV.
    const Fusion = union(enum) {
        /// a <op> b at the width (b = 0 if null).
        compare: struct { a: ir.Ref, b: ?ir.Ref, width: ir.Width, ops: [2]Op },
        constant: u64,
    };

    /// The shortcut for condition `cond` on the flags of the op `flags`, if there is one: for a
    /// compare (SUBS/CMP: a + ~y + 1) or a logical op (ANDS/TST).
    fn fusion(f: *const Fn, c4: ir.Cond, flags: ir.Op) ?Fusion {
        switch (flags) {
            .nzcv_adc => |adc| {
                const c = f.opAt(adc.c);
                if (c != .imm or c.imm != 1) return null;
                const not = f.opAt(adc.b);
                if (not != .not or not.not.width != .x) return null;
                const ops: [2]Op = switch (c4) {
                    .eq => .{ .i64_eq, .i32_eq },
                    .ne => .{ .i64_ne, .i32_ne },
                    .hs => .{ .i64_ge_u, .i32_ge_u },
                    .lo => .{ .i64_lt_u, .i32_lt_u },
                    .hi => .{ .i64_gt_u, .i32_gt_u },
                    .ls => .{ .i64_le_u, .i32_le_u },
                    .ge => .{ .i64_ge_s, .i32_ge_s },
                    .lt => .{ .i64_lt_s, .i32_lt_s },
                    .gt => .{ .i64_gt_s, .i32_gt_s },
                    .le => .{ .i64_le_s, .i32_le_s },
                    else => return null,
                };
                return .{ .compare = .{ .a = adc.a, .b = not.not.a, .width = adc.width, .ops = ops } };
            },
            .nzcv_logic => |logic| {
                // N and Z from a, C = V = 0.
                const ops: [2]Op = switch (c4) {
                    .eq => .{ .i64_eq, .i32_eq },
                    .ne => .{ .i64_ne, .i32_ne },
                    .mi, .lt => .{ .i64_lt_s, .i32_lt_s },
                    .pl, .ge => .{ .i64_ge_s, .i32_ge_s },
                    .gt => .{ .i64_gt_s, .i32_gt_s },
                    .le => .{ .i64_le_s, .i32_le_s },
                    .hs, .hi, .vs => return .{ .constant = 0 },
                    .lo, .ls, .vc => return .{ .constant = 1 },
                    .al, .nv => return null,
                };
                return .{ .compare = .{ .a = logic.a, .b = null, .width = logic.width, .ops = ops } };
            },
            else => return null,
        }
    }

    fn fusable(f: *const Fn, c4: ir.Cond, flags: ir.Op) bool {
        return f.fusion(c4, flags) != null;
    }

    /// Pushes a condition on flags set earlier in this block as a direct compare of the flag
    /// op's operands. False if there is no such shortcut.
    fn fusedCond(f: *Fn, o: ir.Test) bool {
        switch (f.fusion(o.cond, f.opAt(o.nzcv)) orelse return false) {
            .compare => |c| {
                f.compare(c.a, c.b, c.width, c.ops);
                f.w.op(.i64_extend_i32_u);
            },
            .constant => |v| f.w.i64Const(v),
        }
        return true;
    }

    /// Pushes `a <op> b` (b = 0 if null) at the given width, as an i32.
    fn compare(f: *Fn, a: ir.Ref, b: ?ir.Ref, width: ir.Width, ops: [2]Op) void {
        const w = f.w;
        f.push(a);
        if (width == .w) w.op(.i32_wrap_i64);
        if (b) |y| {
            f.push(y);
            if (width == .w) w.op(.i32_wrap_i64);
        } else if (width == .w) w.i32Const(0) else w.i64Const(0);
        w.op(ops[@intFromEnum(width)]);
    }

    /// `address` for load or store `k`, joined with the ones of its run (`findRuns`). Returns
    /// the memarg's offset.
    fn access(f: *Fn, k: ir.Ref, addr: ir.Ref, bytes: u8, insn: u8, store: bool, unpriv: bool) u64 {
        const s = f.scratch;
        if (s.delta[k] == 0) f.address(addr, @max(bytes, s.span[k]), insn, store, unpriv) else f.offAddress();
        return f.layout.ram + s.delta[k];
    }

    /// Pushes the wasm address of a guest RAM access (the RAM offset; the memarg adds the
    /// base), after leaving through the slow exit if it is not plain RAM.
    fn address(f: *Fn, addr: ir.Ref, bytes: u8, insn: u8, store: bool, unpriv: bool) void {
        const w = f.w;
        const l = f.layout;
        if (f.regime.tlb) return f.tlbAddress(addr, bytes, insn, store, unpriv);
        f.push(addr);
        w.i64Const(l.ram_base);
        w.op(.i64_sub);
        w.local(.local_tee, l_off);
        w.i64Const(l.ram_len - bytes);
        w.op(.i64_gt_u);
        f.open(.@"if", void_block);
        f.slowExit(insn);
        f.close();
        if (store) {
            // A store to a page with translated code: the interpreter does it and invalidates.
            // An unaligned store may reach into the next page too.
            f.codeMapAt(0);
            if (bytes != 1) {
                f.codeMapAt(bytes - 1);
                w.op(.i32_or);
            }
            f.open(.@"if", void_block);
            f.slowExit(insn);
            f.close();
        }
        f.offAddress();
    }

    /// `address` through the fast TLB: an entry of the VA page's set (EL0's table: way 0, then
    /// way 1) must have the page as its read (write) tag; the access must not cross into the
    /// next page, so the tag is compared with the page of its last byte, which is never in the
    /// set if it is the next page (cpu/state.zig `FastTlb.lookup`, `FastTlb.group`).
    fn tlbAddress(f: *Fn, addr: ir.Ref, bytes: u8, insn: u8, store: bool, unpriv: bool) void {
        const w = f.w;
        const l = f.layout;
        const addr_add: Op = if (l.memory64) .i64_add else .i32_add;
        const va = l_scratch;
        const el: u1 = if (unpriv) 0 else @intCast(f.regime.el);
        const table = state_fast_tlb + @as(u64, el) * @sizeOf([FastTlb.entries]FastTlb.Entry);
        const tag = table + @as(u64, if (store) @offsetOf(FastTlb.Entry, "write") else @offsetOf(FastTlb.Entry, "read"));
        const entry_bytes = @sizeOf(FastTlb.Entry);
        const ways = FastTlb.ways(el);
        // The set's first entry: state + table + the set's offset (`FastTlb.group`).
        const index = FastTlb.index[el];
        f.push(addr);
        w.local(.local_tee, va);
        w.i64Const(index.low.shift);
        w.op(.i64_shr_u);
        w.i64Const(index.low.mask);
        w.op(.i64_and);
        w.local(.local_get, va);
        w.i64Const(index.high.shift);
        w.op(.i64_shr_u);
        w.i64Const(index.high.mask);
        w.op(.i64_and);
        w.op(.i64_xor);
        if (!l.memory64) w.op(.i32_wrap_i64);
        w.local(.local_get, l_state);
        w.op(addr_add);
        if (ways == 1) {
            w.local(.local_tee, l_entry_addr);
            w.mem(.i64_load, 3, tag);
            f.pushLastPage(va, bytes);
            w.op(.i64_ne);
            f.open(.@"if", void_block);
            f.slowExit(insn);
            f.close();
        } else {
            w.local(.local_set, l_entry_addr);
            // Way 0 has the page: a branch past way 1, which a branch hint says is mostly taken
            // (TurboFan lays way 1 out of the way).
            f.open(.block, void_block);
            const found = f.depth;
            w.local(.local_get, l_entry_addr);
            w.mem(.i64_load, 3, tag);
            // The page, kept for way 1 (`l_off` is free until the address).
            f.pushLastPage(va, bytes);
            w.local(.local_tee, l_off);
            w.op(.i64_eq);
            f.brIfLikely(found);
            // Way 1 has it, or the access leaves.
            w.local(.local_get, l_entry_addr);
            w.mem(.i64_load, 3, tag + entry_bytes);
            w.local(.local_get, l_off);
            w.op(.i64_ne);
            f.open(.@"if", void_block);
            f.slowExit(insn);
            f.close();
            // Way 1 has it: it swaps with way 0 (function 2, `swapWays`), as the engine's
            // lookups do.
            w.local(.local_get, l_entry_addr);
            if (l.memory64) w.i64Const(table) else w.i32Const(@intCast(table));
            w.op(addr_add);
            w.op(.call);
            w.uleb(2);
            f.close();
        }
        w.local(.local_get, l_entry_addr);
        w.mem(.i64_load, 3, table + @offsetOf(FastTlb.Entry, "addend"));
        w.local(.local_get, va);
        w.op(.i64_add);
        w.local(.local_set, l_off);
        if (store) {
            // The whole access is on one page.
            f.codeMapAt(0);
            f.open(.@"if", void_block);
            f.slowExit(insn);
            f.close();
        }
        f.offAddress();
    }

    /// Pushes the page of the last byte of a `bytes`-byte access at the VA in local `va`.
    fn pushLastPage(f: *Fn, va: u32, bytes: u8) void {
        const w = f.w;
        w.local(.local_get, va);
        if (bytes != 1) {
            w.i64Const(bytes - 1);
            w.op(.i64_add);
        }
        w.i64Const(~@as(u64, 0xfff));
        w.op(.i64_and);
    }

    /// Pushes the code map byte of the page of RAM offset `off` + `delta`.
    fn codeMapAt(f: *Fn, delta: u64) void {
        const w = f.w;
        w.local(.local_get, l_off);
        if (delta != 0) {
            w.i64Const(delta);
            w.op(.i64_add);
        }
        w.i64Const(12);
        w.op(.i64_shr_u);
        if (!f.layout.memory64) w.op(.i32_wrap_i64);
        w.mem(.i32_load8_u, 0, f.layout.code_map);
    }

    /// Pushes the PC `pc` of the block at `Block.pc` where the block runs: in the frame,
    /// plus `delta`.
    fn pushPc(f: *Fn, pc: u64) void {
        f.w.i64Const(f.inFrame(pc));
        f.w.local(.local_get, l_delta);
        f.w.op(.i64_add);
    }

    /// Where a PC of the current block (as given for it at `Block.pc`) is in the frame.
    fn inFrame(f: *const Fn, pc: u64) u64 {
        return pc -% f.block.pc +% f.frame;
    }

    /// Leaves the region before instruction `insn` of the block, for the interpreter: through
    /// the block's tail, which sets `state.pc` and takes the block's later instructions back
    /// from the count.
    fn slowExit(f: *Fn, insn: u8) void {
        const w = f.w;
        w.i32Const(insn);
        w.local(.local_set, l_slow_insn);
        f.br(f.slow_tail.?);
    }

    /// Leaves the region with `state.pc` = `pc` (a PC of the current block).
    fn exitTo(f: *Fn, pc: u64) void {
        f.flushCached();
        f.pushPc(pc);
        f.w.local(.local_set, l_pc);
        f.br(exit_level);
    }

    /// An indirect branch to a return site of the region (a RET to a call of the region)
    /// continues there; else it leaves the region.
    fn returns(f: *Fn, target: ir.Ref) void {
        const w = f.w;
        var n: u32 = 0;
        for (f.blocks) |rb| {
            const site = rb.block.returnSite() orelse continue;
            const pc = site -% rb.block.pc +% rb.pc;
            if (f.indexOf(pc) == null) continue;
            if (n == max_return_sites) break;
            n += 1;
            f.push(target);
            w.local(.local_get, l_delta);
            w.op(.i64_sub);
            w.i64Const(pc);
            w.op(.i64_eq);
            f.open(.@"if", void_block);
            f.goto(pc -% f.frame +% f.block.pc, false);
            f.close();
        }
    }

    /// The block at frame VA `pc`.
    fn indexOf(f: *const Fn, pc: u64) ?u32 {
        for (f.blocks, 0..) |b, j| {
            if (b.pc == pc) return @intCast(j);
        }
        return null;
    }

    /// Continues at `pc` (a PC of the current block): inside the region if it is one of its
    /// blocks and that block's page is mapped where the region runs.
    fn goto(f: *Fn, pc: u64, can_fall_through: bool) void {
        const w = f.w;
        const j = f.indexOf(f.inFrame(pc)) orelse return f.exitTo(pc);
        const page = f.blocks[j].page;
        if (page != f.page) {
            w.local(.local_get, l_mask);
            w.i32Const(@as(u32, 1) << @intCast(page));
            w.op(.i32_and);
            w.op(.i32_eqz);
            f.open(.@"if", void_block);
            f.exitTo(pc);
            f.close();
        }
        const self = j == f.index and f.self_loop != null;
        if (!self) f.flushCached();
        if (j > f.index) {
            if (can_fall_through and j == f.index + 1) return;
            return f.br(f.blockLevel(j));
        }
        // A back edge: leave if the budget is used up, else loop or dispatch.
        w.local(.local_get, l_insns);
        w.local(.local_get, l_state);
        w.atomic(.i64_load);
        w.byte(3);
        w.uleb(state_limit);
        w.op(.i64_ge_u);
        f.open(.@"if", void_block);
        f.exitTo(pc);
        f.close();
        if (j == f.index) if (f.self_loop) |level| return f.br(level);
        w.i32Const(j);
        w.local(.local_set, l_cur);
        f.br(loop_level);
    }

    fn emitExit(f: *Fn) void {
        const w = f.w;
        switch (f.block.exit) {
            .jump => |pc| f.goto(pc, true),
            .branch => |b| {
                f.push(b.cond);
                w.i64Const(0);
                w.op(.i64_ne);
                f.open(.@"if", void_block);
                f.goto(b.nonzero, false);
                f.close();
                f.goto(b.zero, true);
            },
            .indirect => |r| switch (f.block.ops[r]) {
                // After a DAIF write or an ISB: on only if the dispatcher would have nothing to
                // do, which is to take an interrupt that is unmasked now, or to drop code that
                // another vCPU rewrote: that vCPU kicked this one before its DSB was done.
                // (TLB maintenance may be queued without a kick, but then nothing here can use what
                // it removes: vm/machine.zig `flushAll`.) A link makes the same check (`chain`).
                .pcrel => |pc| {
                    if (f.indexOf(f.inFrame(pc)) != null) {
                        f.pushNothingToDo();
                        w.op(.i32_eqz);
                        f.open(.@"if", void_block);
                        f.exitTo(pc);
                        f.close();
                    }
                    f.goto(pc, true);
                },
                else => {
                    f.returns(r);
                    f.push(r);
                    w.local(.local_set, l_pc);
                    f.br(exit_level);
                },
            },
            // It follows the block's instructions: the dispatcher takes its exception right
            // away, in the same step (as the interpreter does in check mode's reference).
            .undefined => |pc| {
                std.debug.assert(pc == f.block.pc +% 4 * @as(u64, f.block.insns));
                f.slowExit(@intCast(f.block.insns));
            },
            // The last instruction is the engine's: leave before it.
            .system => f.slowExit(@intCast(f.block.insns - 1)),
        }
    }
};

/// The values an op reads (at most four, stored in `buf`).
fn operands(op: ir.Op, buf: *[4]ir.Ref) []const ir.Ref {
    const n: usize = switch (op) {
        .imm, .pcrel, .get, .fence => 0,
        .set => |o| put(buf, .{o.v}),
        inline .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .lshr, .ashr, .ror, .udiv, .sdiv, .umulh, .smulh => |o| put(buf, .{ o.a, o.b }),
        inline .not, .clz, .cls, .rbit, .rev, .rev16, .rev32, .sext, .zext, .nzcv_logic => |o| put(buf, .{o.a}),
        inline .adc, .nzcv_adc => |o| put(buf, .{ o.a, o.b, o.c }),
        .cond => |o| put(buf, .{o.nzcv}),
        .select => |o| put(buf, .{ o.c, o.t, o.f }),
        .load => |o| put(buf, .{o.addr}),
        .store => |o| put(buf, .{ o.addr, o.v }),
        .store_excl => |o| put(buf, .{ o.addr, o.mark, o.expected, o.v }),
        .atomic => |o| put(buf, .{ o.addr, o.v }),
        .cas => |o| put(buf, .{ o.addr, o.expected, o.v }),
        .crc32 => |o| put(buf, .{ o.a, o.b }),
        .vload, .vstore => |o| put(buf, .{o.addr}),
        .simd => |o| put(buf, .{o.a}),
    };
    return buf[0..n];
}

fn put(buf: *[4]ir.Ref, refs: anytype) usize {
    inline for (refs, 0..) |r, i| buf[i] = r;
    return refs.len;
}

test "value locals are reused once their last reader is emitted" {
    // x0 = x0 + 1, 39 times over: each value is read only by the next add.
    var ops: [42]ir.Op = undefined;
    ops[0] = .{ .get = Reg.x(0) };
    ops[1] = .{ .imm = 1 };
    for (0..39) |i| ops[2 + i] = .{ .add = .{ .a = if (i == 0) 0 else @intCast(1 + i), .b = 1 } };
    ops[41] = .{ .set = .{ .reg = Reg.x(0), .v = 40 } };
    const block: ir.Block = .{ .pc = 0x1000, .insns = 39, .ops = &ops, .exit = .{ .jump = 0x2000 } };
    const scratch = try std.testing.allocator.create(Scratch);
    defer std.testing.allocator.destroy(scratch);
    var buf: [4096]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const layout: Layout = .{ .memory64 = false, .ram = 0x10_0000, .ram_len = 1 << 20, .ram_base = 0x4000_0000, .code_map = 0x1000 };
    function(&w, layout, .{}, &.{.{ .block = &block, .pc = 0x1000, .page = 0 }}, scratch);
    try std.testing.expect(!w.overflow);
    // After the body's size: the local groups. The last one is the values': the two the adds
    // take turns with.
    var at: usize = 5;
    const groups = buf[at];
    at += 1;
    var count: u8 = 0;
    for (0..groups) |_| {
        count = buf[at];
        try std.testing.expect(count < 0x80);
        at += 2;
    }
    try std.testing.expectEqual(@as(u8, @intFromEnum(ValType.i64)), buf[at - 1]);
    try std.testing.expectEqual(2, count);
}
