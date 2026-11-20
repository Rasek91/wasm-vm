//! Stage 1 spike: a toy A64 interpreter + a JIT that emits one wasm module per batch of
//! basic blocks. Throwaway code. Built twice: wasm32 (usize = u32) and wasm64 (usize = u64).
//!
//! Subset: add/adds/sub/subs (imm, shifted reg LSL), ldr/str x (unsigned imm offset),
//! b, b.cond (EQ/NE in the JIT, all in the interpreter). `b .` halts.
const std = @import("std");

const is64 = @sizeOf(usize) == 8;

/// One vCPU. Lives in the shared memory at an address chosen by JS.
pub const State = extern struct {
    x: [32]u64, // x31 is SP
    pc: u64, // offset 256
    nzcv: u64, // offset 264, PSTATE.NZCV in bits 31..28
    exit: u32, // offset 272: 0 budget, 1 halt, 2 block cache miss, 3 undefined insn
    irq: u32, // offset 276: the JIT polls this on every loop back-edge
};

comptime {
    std.debug.assert(@offsetOf(State, "pc") == 256);
    std.debug.assert(@offsetOf(State, "exit") == 272);
}

const exit_budget = 0;
const exit_halt = 1;
const exit_miss = 2;
const exit_undef = 3;

/// guest physical address 0 maps to this wasm address (shared by all instances: it's in memory).
var ram_base: usize = 0;

export fn init(base: usize) void {
    ram_base = base;
}

/// Each Worker's engine instance starts with the same __stack_pointer, so every vCPU worker
/// has to move its shadow stack somewhere private before running.
export fn set_stack(top: usize) void {
    asm volatile (
        \\local.get %[top]
        \\global.set __stack_pointer
        :
        : [top] "r" (top),
    );
}

export fn get_stack() usize {
    return asm volatile (
        \\global.get __stack_pointer
        \\local.set %[ret]
        : [ret] "=r" (-> usize),
    );
}

inline fn guest(addr: u64) usize {
    return ram_base +% @as(usize, @truncate(addr));
}

inline fn load64(addr: u64) u64 {
    return @as(*align(1) const u64, @ptrFromInt(guest(addr))).*;
}

inline fn store64(addr: u64, v: u64) void {
    @as(*align(1) u64, @ptrFromInt(guest(addr))).* = v;
}

inline fn fetch(pc: u64) u32 {
    return @as(*align(1) const u32, @ptrFromInt(guest(pc))).*;
}

// ---------------------------------------------------------------------------------------
// decode (shared by the interpreter and the JIT)

const Op = enum(u8) { add, adds, sub, subs, ldr, str, b, bcond, undef };

const Insn = struct {
    op: Op,
    rd: u5 = 0,
    rn: u5 = 0,
    rm: u5 = 0,
    imm_form: bool = false,
    imm: u64 = 0, // add/sub immediate, ldr/str byte offset, LSL amount for reg forms
    target: u64 = 0, // branch target
    cond: u4 = 0,
};

fn decode(pc: u64, w: u32) Insn {
    const rd: u5 = @truncate(w);
    const rn: u5 = @truncate(w >> 5);
    const rm: u5 = @truncate(w >> 16);
    switch (w >> 24) {
        0x91, 0xb1, 0xd1, 0xf1 => if (w & 0x0080_0000 == 0) {
            const imm12: u64 = (w >> 10) & 0xfff;
            return .{
                .op = addSubOp(w >> 24),
                .rd = rd,
                .rn = rn,
                .imm_form = true,
                .imm = if (w & 0x0040_0000 != 0) imm12 << 12 else imm12,
            };
        },
        0x8b, 0xab, 0xcb, 0xeb => if (w & 0x00e0_0000 == 0) { // LSL, bit 21 clear
            return .{ .op = addSubOp(w >> 24), .rd = rd, .rn = rn, .rm = rm, .imm = (w >> 10) & 63 };
        },
        0xf9 => {
            const off: u64 = ((w >> 10) & 0xfff) * 8;
            return switch ((w >> 22) & 3) {
                1 => .{ .op = .ldr, .rd = rd, .rn = rn, .imm = off },
                0 => .{ .op = .str, .rd = rd, .rn = rn, .imm = off },
                else => .{ .op = .undef },
            };
        },
        0x14...0x17 => {
            const imm26: i64 = @as(i26, @bitCast(@as(u26, @truncate(w))));
            return .{ .op = .b, .target = pc +% @as(u64, @bitCast(imm26 * 4)) };
        },
        0x54 => if (w & 0x10 == 0) {
            const imm19: i64 = @as(i19, @bitCast(@as(u19, @truncate(w >> 5))));
            return .{ .op = .bcond, .cond = @truncate(w), .target = pc +% @as(u64, @bitCast(imm19 * 4)) };
        },
        else => {},
    }
    return .{ .op = .undef };
}

fn addSubOp(top: u32) Op {
    return switch (top & 0x60) {
        0x00 => .add,
        0x20 => .adds,
        0x40 => .sub,
        else => .subs,
    };
}

fn flagsSub(a: u64, b: u64, r: u64) u64 {
    return (r >> 63) << 31 | @as(u64, @intFromBool(r == 0)) << 30 |
        @as(u64, @intFromBool(a >= b)) << 29 | (((a ^ b) & (a ^ r)) >> 63) << 28;
}

fn flagsAdd(a: u64, b: u64, r: u64) u64 {
    return (r >> 63) << 31 | @as(u64, @intFromBool(r == 0)) << 30 |
        @as(u64, @intFromBool(r < a)) << 29 | ((~(a ^ b) & (a ^ r)) >> 63) << 28;
}

fn condHolds(cond: u4, nzcv: u64) bool {
    const n = nzcv >> 31 & 1 != 0;
    const z = nzcv >> 30 & 1 != 0;
    const c = nzcv >> 29 & 1 != 0;
    const v = nzcv >> 28 & 1 != 0;
    const r = switch (cond >> 1) {
        0 => z,
        1 => c,
        2 => n,
        3 => v,
        4 => c and !z,
        5 => n == v,
        6 => !z and n == v,
        else => true,
    };
    return if (cond & 1 != 0 and cond != 15) !r else r;
}

// ---------------------------------------------------------------------------------------
// interpreter

/// Runs up to max_steps instructions, returns the number executed.
export fn interp_run(st: *State, max_steps: u64) u64 {
    var pc = st.pc;
    var nzcv = st.nzcv;
    const x = &st.x;
    var n: u64 = 0;
    st.exit = exit_budget;
    while (n < max_steps) : (n += 1) {
        const i = decode(pc, fetch(pc));
        pc +%= 4;
        switch (i.op) {
            .add, .adds, .sub, .subs => {
                // Immediate forms read SP for register 31, register forms read XZR.
                const a = if (i.imm_form or i.rn != 31) x[i.rn] else 0;
                const b = if (i.imm_form) i.imm else if (i.rm == 31) 0 else x[i.rm] << @intCast(i.imm);
                const sub = i.op == .sub or i.op == .subs;
                const r = if (sub) a -% b else a +% b;
                const sets_flags = i.op == .adds or i.op == .subs;
                if (sets_flags) nzcv = if (sub) flagsSub(a, b, r) else flagsAdd(a, b, r);
                if (i.rd != 31 or (i.imm_form and !sets_flags)) x[i.rd] = r;
            },
            .ldr => {
                const v = load64(x[i.rn] +% i.imm);
                if (i.rd != 31) x[i.rd] = v;
            },
            .str => store64(x[i.rn] +% i.imm, if (i.rd == 31) 0 else x[i.rd]),
            .b => {
                if (i.target == pc -% 4) {
                    pc -%= 4;
                    st.exit = exit_halt;
                    n += 1;
                    break;
                }
                pc = i.target;
            },
            .bcond => if (condHolds(i.cond, nzcv)) {
                pc = i.target;
            },
            .undef => {
                pc -%= 4;
                st.exit = exit_undef;
                break;
            },
        }
    }
    st.pc = pc;
    st.nzcv = nzcv;
    return n;
}

// ---------------------------------------------------------------------------------------
// JIT dispatcher

/// A JIT block: takes the vCPU state, returns the next guest pc (guest code lives below
/// 4 GB in the spike) or `halt_pc`.
const Block = *const fn (*State) callconv(.c) u32;
const halt_pc: u32 = 1;

const cache_bits = 14;
const Entry = extern struct { pc: u32, idx: u32 };
/// pc -> table index. In the shared memory, so it is shared by all vCPU workers.
var cache: [1 << cache_bits]Entry = @splat(.{ .pc = 0, .idx = 0 });

inline fn slot(pc: u32) *Entry {
    return &cache[(pc >> 2) & ((1 << cache_bits) - 1)];
}

export fn jit_reset() void {
    @memset(&cache, .{ .pc = 0, .idx = 0 });
}

/// Runs up to max_blocks blocks, returns the number executed. st.exit says why it stopped.
export fn jit_run(st: *State, max_blocks: u64) u64 {
    var pc: u32 = @truncate(st.pc);
    var n: u64 = 0;
    st.exit = exit_budget;
    while (n < max_blocks) : (n += 1) {
        const e = slot(pc);
        if (e.pc != pc or e.idx == 0) {
            st.exit = exit_miss;
            break;
        }
        const f: Block = @ptrFromInt(e.idx);
        pc = f(st);
        if (pc == halt_pc) {
            st.exit = exit_halt;
            return n + 1; // the block stored st.pc itself
        }
    }
    st.pc = pc;
    return n;
}

/// engine -> JIT block -> engine, n times: the dispatcher call overhead.
export fn call_bench(st: *State, idx: usize, n: u32) u32 {
    const f: Block = @ptrFromInt(idx);
    var sum: u32 = 0;
    for (0..n) |_| sum +%= f(st);
    return sum;
}

fn localBlock(st: *State) callconv(.c) u32 {
    return @truncate(st.pc);
}

/// The same loop through a function pointer inside the engine module, for comparison.
export fn local_call_bench(st: *State, n: u32) u32 {
    var f: Block = &localBlock;
    std.mem.doNotOptimizeAway(&f);
    var sum: u32 = 0;
    for (0..n) |_| sum +%= f(st);
    return sum;
}

/// Collects up to max block start pcs reachable from pc through static branch targets
/// (breadth first), skipping blocks already in the cache. Returns the count.
export fn jit_discover(pc: u32, max: u32, out: [*]u32) u32 {
    var n: u32 = 0;
    out[n] = pc;
    n += 1;
    var i: u32 = 0;
    while (i < n and n < max) : (i += 1) {
        var p = out[i];
        var len: u32 = 0;
        while (len < max_block_insns) : (len += 1) {
            const insn = decode(p, fetch(p));
            p +%= 4;
            switch (insn.op) {
                .b, .bcond => {
                    const t: u32 = @truncate(insn.target);
                    if (insn.op == .bcond) n = addPc(out, n, max, p);
                    n = addPc(out, n, max, t);
                    break;
                },
                .undef => break,
                else => {},
            }
        }
    }
    return n;
}

fn addPc(out: [*]u32, n: u32, max: u32, pc: u32) u32 {
    if (n >= max) return n;
    for (out[0..n]) |p| if (p == pc) return n;
    const e = slot(pc);
    if (e.pc == pc and e.idx != 0) return n;
    out[n] = pc;
    return n + 1;
}

// ---------------------------------------------------------------------------------------
// JIT emitter: wasm module bytes

const max_block_insns = 64;

const Emitter = struct {
    buf: [*]u8,
    pos: usize = 0,

    fn byte(e: *Emitter, b: u8) void {
        e.buf[e.pos] = b;
        e.pos += 1;
    }
    fn bytes(e: *Emitter, bs: []const u8) void {
        @memcpy(e.buf[e.pos..][0..bs.len], bs);
        e.pos += bs.len;
    }
    fn uleb(e: *Emitter, v: u64) void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(x & 0x7f);
            x >>= 7;
            if (x == 0) return e.byte(b);
            e.byte(b | 0x80);
        }
    }
    fn sleb(e: *Emitter, v: i64) void {
        var x = v;
        while (true) {
            const b: u8 = @truncate(@as(u64, @bitCast(x)) & 0x7f);
            x >>= 7;
            if ((x == 0 and b & 0x40 == 0) or (x == -1 and b & 0x40 != 0)) return e.byte(b);
            e.byte(b | 0x80);
        }
    }
    /// Reserves a 5-byte padded LEB length, returns its position for `patch`.
    fn reserve(e: *Emitter) usize {
        const at = e.pos;
        e.pos += 5;
        return at;
    }
    fn patch(e: *Emitter, at: usize) void {
        var v: u32 = @intCast(e.pos - at - 5);
        for (0..5) |k| {
            e.buf[at + k] = @as(u8, @truncate(v & 0x7f)) | if (k < 4) @as(u8, 0x80) else 0;
            v >>= 7;
        }
    }
    fn op(e: *Emitter, o: u8) void {
        e.byte(o);
    }
    fn local(e: *Emitter, o: u8, idx: u32) void {
        e.byte(o);
        e.uleb(idx);
    }
    fn i64c(e: *Emitter, v: u64) void {
        e.byte(0x42);
        e.sleb(@bitCast(v));
    }
    fn i32c(e: *Emitter, v: u32) void {
        e.byte(0x41);
        e.sleb(@as(i32, @bitCast(v)));
    }
    /// A memarg; with memory64 the offset LEB may exceed 32 bits.
    fn mem(e: *Emitter, o: u8, align_log2: u8, offset: u64) void {
        e.byte(o);
        e.byte(align_log2);
        e.uleb(offset);
    }
};

// local indices in a block function
const l_st = 0;
fn lReg(r: u5) u32 {
    return 1 + @as(u32, r);
}
const l_nzcv = 33;
const l_a = 34;
const l_b = 35;
const l_r = 36;
const l_pc = 37; // i32
const l_ent = 38; // address type: the TLB entry
const addr_type: u8 = if (is64) 0x7e else 0x7f;

const flag_loop = 1; // compile a block that branches to its own start as a wasm loop
const flag_poll = 2; // poll st.irq on loop back-edges
const flag_tlb = 8; // softmmu-style TLB lookup on every load/store (the TLB is at st + 4096)

/// Emits one module holding the blocks at pcs[0..count]; function i is placed at table
/// index table_base + i through an active element segment, and registered in the cache.
/// Returns the module length in bytes.
export fn jit_emit(pcs: [*]const u32, count: u32, table_base: usize, out: [*]u8, flags: u32, mem_pages_max: u64) usize {
    var e: Emitter = .{ .buf = out };
    e.bytes("\x00asm\x01\x00\x00\x00");

    // type section: (func (param addr) (result i32))
    e.byte(1);
    var at = e.reserve();
    e.bytes(&.{ 1, 0x60, 1, addr_type, 1, 0x7f });
    e.patch(at);

    // import section: e.m (shared memory), e.t (the engine's funcref table)
    e.byte(2);
    at = e.reserve();
    e.uleb(2);
    e.bytes(&.{ 1, 'e', 1, 'm', 0x02 });
    e.byte(if (is64) 0x07 else 0x03); // has max | shared | memory64
    e.uleb(1);
    e.uleb(mem_pages_max);
    e.bytes(&.{ 1, 'e', 1, 't', 0x01, 0x70 });
    e.byte(if (is64) 0x04 else 0x00); // table64, no max
    e.uleb(0);
    e.patch(at);

    // function section
    e.byte(3);
    at = e.reserve();
    e.uleb(count);
    for (0..count) |_| e.byte(0);
    e.patch(at);

    // element section: active, table 0, offset table_base
    e.byte(9);
    at = e.reserve();
    e.uleb(1);
    e.byte(0);
    if (is64) e.i64c(table_base) else e.i32c(@intCast(table_base));
    e.byte(0x0b);
    e.uleb(count);
    for (0..count) |k| e.uleb(k);
    e.patch(at);

    // code section
    e.byte(10);
    at = e.reserve();
    e.uleb(count);
    for (0..count) |k| {
        emitBlock(&e, pcs[k], flags);
        const s = slot(pcs[k]);
        s.* = .{ .pc = pcs[k], .idx = @intCast(table_base + k) };
    }
    e.patch(at);
    return e.pos;
}

fn emitBlock(e: *Emitter, start: u32, flags: u32) void {
    // Decode the block first, so register loads/stores go to a prologue/epilogue.
    var insns: [max_block_insns]Insn = undefined;
    var n: usize = 0;
    var used: u32 = 0;
    var written: u32 = 0;
    var flags_read = false;
    var flags_written = false;
    var pc = start;
    while (n < max_block_insns) {
        const i = decode(pc, fetch(pc));
        if (i.op == .undef) break;
        insns[n] = i;
        n += 1;
        pc +%= 4;
        switch (i.op) {
            .add, .adds, .sub, .subs => {
                if (i.imm_form or i.rn != 31) used |= bit(i.rn);
                if (!i.imm_form and i.rm != 31) used |= bit(i.rm);
                if (i.op == .adds or i.op == .subs) flags_written = true;
                if (i.rd != 31 or (i.imm_form and i.op != .adds and i.op != .subs)) written |= bit(i.rd);
            },
            .ldr => {
                used |= bit(i.rn);
                if (i.rd != 31) written |= bit(i.rd);
            },
            .str => used |= bit(i.rn) | if (i.rd != 31) bit(i.rd) else 0,
            .bcond => {
                if (!flags_written) flags_read = true;
                break;
            },
            else => break,
        }
    }
    const last = if (n > 0) insns[n - 1] else Insn{ .op = .undef };
    const is_branch = last.op == .b or last.op == .bcond;
    const body_len = if (is_branch) n - 1 else n;
    const fall = start +% @as(u32, @intCast(n)) * 4;
    const is_loop = flags & flag_loop != 0 and last.op == .bcond and last.target == start;
    if (is_loop) {
        // the loop's registers are live in from the previous iteration
        used |= written;
        if (flags_written) flags_read = true;
    }

    const at = e.reserve();
    e.bytes(&.{ 3, 36, 0x7e, 1, 0x7f, 1, addr_type }); // locals: 36 x i64 (x0..x31, nzcv, a, b, r), pc, ent

    // prologue
    for (0..32) |r| if (used & bit(@intCast(r)) != 0) {
        e.local(0x20, l_st);
        e.mem(0x29, 3, r * 8);
        e.local(0x21, lReg(@intCast(r)));
    };
    if (flags_read) {
        e.local(0x20, l_st);
        e.mem(0x29, 3, 264);
        e.local(0x21, l_nzcv);
    }

    if (is_loop) {
        e.bytes(&.{ 0x02, 0x7f }); // block (result i32): next pc
        e.bytes(&.{ 0x03, 0x40 }); // loop
        if (flags & flag_poll != 0) {
            e.local(0x20, l_st);
            e.byte(0xfe);
            e.mem(0x10, 2, 276); // i32.atomic.load st.irq
            e.bytes(&.{ 0x04, 0x40 }); // if
            e.i32c(start);
            e.bytes(&.{ 0x0c, 2, 0x0b }); // br 2 (the block); end
        }
    }
    for (insns[0..body_len]) |i| emitInsn(e, i, flags);

    // epilogue + exit
    if (is_loop) {
        emitCond(e, last.cond);
        e.bytes(&.{ 0x0d, 0 }); // br_if loop
        e.byte(0x0b); // end loop
        e.i32c(fall);
        e.byte(0x0b); // end block
    } else if (last.op == .bcond) {
        e.i32c(@truncate(last.target));
        e.i32c(fall);
        emitCond(e, last.cond);
        e.byte(0x1b); // select
    } else if (last.op == .b and last.target == start + body_len * 4) {
        // `b .`: halt
        e.local(0x20, l_st);
        e.i64c(last.target);
        e.mem(0x37, 3, 256);
        e.i32c(halt_pc);
    } else if (last.op == .b) {
        e.i32c(@truncate(last.target));
    } else {
        e.i32c(fall);
    }
    e.local(0x21, l_pc);
    for (0..32) |r| if (written & bit(@intCast(r)) != 0) {
        e.local(0x20, l_st);
        e.local(0x20, lReg(@intCast(r)));
        e.mem(0x37, 3, r * 8);
    };
    if (flags_written) {
        e.local(0x20, l_st);
        e.local(0x20, l_nzcv);
        e.mem(0x37, 3, 264);
    }
    e.local(0x20, l_pc);
    e.byte(0x0b);
    e.patch(at);
}

fn bit(r: u5) u32 {
    return @as(u32, 1) << r;
}

/// Pushes the i32 condition (EQ/NE/AL only in the spike).
fn emitCond(e: *Emitter, cond: u4) void {
    switch (cond) {
        0, 1 => {
            e.local(0x20, l_nzcv);
            e.i64c(1 << 30);
            e.op(0x83); // i64.and
            e.op(0x50); // i64.eqz: 1 when Z is clear (NE)
            if (cond == 0) e.op(0x45); // i32.eqz: EQ
        },
        else => e.i32c(1),
    }
}

fn pushReg(e: *Emitter, r: u5, sp: bool) void {
    if (r == 31 and !sp) e.i64c(0) else e.local(0x20, lReg(r));
}

/// Pushes the wasm address of guest address x[rn] (+ imm, which the caller puts in the
/// memarg offset). With flag_tlb: QEMU-softmmu-like fast path, 256 direct-mapped entries of
/// {page tag, addend} at st + 4096; a tag miss traps (the spike has no slow path).
fn pushAddr(e: *Emitter, rn: u5, imm: u64, flags: u32) u64 {
    if (flags & flag_tlb == 0) {
        e.local(0x20, lReg(rn));
        if (!is64) e.op(0xa7); // i32.wrap_i64
        return imm;
    }
    e.local(0x20, lReg(rn));
    e.i64c(imm);
    e.op(0x7c);
    e.local(0x21, l_a); // a = guest address
    e.local(0x20, l_st);
    e.local(0x20, l_a);
    e.i64c(12);
    e.op(0x88);
    e.i64c(255);
    e.op(0x83);
    e.i64c(4);
    e.op(0x86);
    if (is64) e.op(0x7c) else {
        e.op(0xa7);
        e.op(0x6a); // i32.add
    }
    e.local(0x22, l_ent);
    e.mem(0x29, 3, 4096); // tag
    e.local(0x20, l_a);
    e.i64c(@bitCast(@as(i64, -4096)));
    e.op(0x83);
    e.op(0x52); // i64.ne
    e.bytes(&.{ 0x04, 0x40, 0x00, 0x0b }); // if unreachable end
    e.local(0x20, l_ent);
    e.mem(0x29, 3, 4096 + 8); // addend
    e.local(0x20, l_a);
    e.op(0x7c);
    if (!is64) e.op(0xa7);
    return 0;
}

fn emitInsn(e: *Emitter, i: Insn, flags: u32) void {
    switch (i.op) {
        .add, .adds, .sub, .subs => {
            const sub = i.op == .sub or i.op == .subs;
            const sets_flags = i.op == .adds or i.op == .subs;
            pushReg(e, i.rn, i.imm_form);
            if (sets_flags) e.local(0x22, l_a);
            if (i.imm_form) e.i64c(i.imm) else {
                pushReg(e, i.rm, false);
                if (i.imm != 0) {
                    e.i64c(i.imm);
                    e.op(0x86); // i64.shl
                }
            }
            if (sets_flags) e.local(0x22, l_b);
            e.op(if (sub) 0x7d else 0x7c);
            if (sets_flags) e.local(0x22, l_r);
            if (i.rd != 31 or (i.imm_form and !sets_flags)) e.local(0x21, lReg(i.rd)) else e.op(0x1a);
            if (sets_flags) emitFlags(e, sub);
        },
        .ldr => {
            const off = pushAddr(e, i.rn, i.imm, flags);
            e.mem(0x29, 3, ram_base + off);
            if (i.rd != 31) e.local(0x21, lReg(i.rd)) else e.op(0x1a);
        },
        .str => {
            const off = pushAddr(e, i.rn, i.imm, flags);
            pushReg(e, i.rd, false);
            e.mem(0x37, 3, ram_base + off);
        },
        else => unreachable,
    }
}

/// nzcv = N<<31 | Z<<30 | C<<29 | V<<28 from locals a, b, r.
fn emitFlags(e: *Emitter, sub: bool) void {
    e.local(0x20, l_r);
    e.i64c(63);
    e.op(0x88); // shr_u
    e.i64c(31);
    e.op(0x86); // shl
    e.local(0x20, l_r);
    e.op(0x50); // eqz
    e.op(0xad); // extend_i32_u
    e.i64c(30);
    e.op(0x86);
    e.op(0x84); // or
    if (sub) {
        e.local(0x20, l_a);
        e.local(0x20, l_b);
        e.op(0x5a); // ge_u
    } else {
        e.local(0x20, l_r);
        e.local(0x20, l_a);
        e.op(0x54); // lt_u
    }
    e.op(0xad);
    e.i64c(29);
    e.op(0x86);
    e.op(0x84);
    e.local(0x20, l_a);
    e.local(0x20, l_b);
    e.op(0x85); // xor
    if (!sub) {
        e.i64c(@bitCast(@as(i64, -1)));
        e.op(0x85); // not
    }
    e.local(0x20, l_a);
    e.local(0x20, l_r);
    e.op(0x85);
    e.op(0x83); // and
    e.i64c(63);
    e.op(0x88);
    e.i64c(28);
    e.op(0x86);
    e.op(0x84);
    e.local(0x21, l_nzcv);
}
