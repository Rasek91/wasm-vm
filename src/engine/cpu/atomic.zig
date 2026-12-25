//! The LSE atomics (FEAT_LSE, ARMv8.1): the atomic memory operations LDADD, LDCLR, LDEOR,
//! LDSET, LDSMAX, LDSMIN, LDUMAX, LDUMIN (and their ST aliases, Rt = XZR), SWP, CAS and CASP,
//! in every size and with every ordering (A, L, AL). Linux patches its own atomics, spinlocks
//! and refcounts to them once ID_AA64ISAR0 says they are there, and so does userspace built with
//! outline atomics (libgcc's `__aarch64_have_lse_atomics`).
//!
//! Each is one IR op: `atomic` (an atomic read-modify-write) or `cas` (an atomic compare-
//! exchange), with the old value as its result, so they stay inside JIT regions, where they are
//! wasm atomics on guest RAM (jit/emit.zig): LDADD, LDCLR, LDEOR, LDSET and SWP are the wasm
//! read-modify-write instructions, CAS is a compare-exchange, and the signed and unsigned
//! max/min are a compare-exchange loop. The interpreter does the same on RAM with compare-
//! exchanges (`rmw`, `cas`). Wasm atomics are sequentially consistent, which is stronger than
//! every ordering variant asks for, so acquire and release hold between vCPUs as they do for
//! the exclusives (cpu/exclusive.zig). CASP of two W registers is a 64-bit `cas`; CASP of two X
//! registers ends the block and runs in the engine (`casPair`), under the machine-wide lock of
//! the store-exclusive pairs (wasm has no 128-bit atomics).
//!
//! On a device (MMIO), where there is no atomicity to be had, an atomic is a load and a store.
//! A misaligned atomic takes an alignment fault (no FEAT_LSE2), and an atomic needs write
//! permission even where it doesn't store (a CAS that fails), as on hardware.

const std = @import("std");
const ir = @import("../ir/ir.zig");
const decode = @import("a64/decode.zig");
const state = @import("state.zig");
const exception = @import("exception.zig");
const machine = @import("../vm/machine.zig");
const mmu = @import("mmu.zig");

/// The atomic memory operations: size 111 V=0 00 A R 1 Rs o3 opc 00 Rn Rt.
const MemOp = packed struct(u32) { rt: u5, rn: u5, fixed2: u2, opc: u3, o3: bool, rs: u5, fixed1: u1, r: bool, a: bool, fixed: u6, size: u2 };
/// The load/store exclusive class, where CAS (o2 = 1) and CASP (o2 = 0, size 0x) have o1 = 1.
const Excl = packed struct(u32) { rt: u5, rn: u5, rt2: u5, o0: bool, rs: u5, o1: bool, l: bool, o2: bool, fixed: u6, size: u2 };

/// Lowers an atomic memory operation (bits 29:24 = 111000, bit 21 = 1, bits 11:10 = 00).
pub fn lowerMemOp(b: *ir.Builder, insn: u32) decode.Error!void {
    const i: MemOp = @bitCast(insn);
    std.debug.assert(i.fixed == 0b111000 and i.fixed1 == 1 and i.fixed2 == 0);
    if (i.o3 and i.opc == 0b100 and i.a and !i.r and i.rs == 31) {
        // LDAPR (FEAT_LRCPC) shares the space: a load-acquire that an earlier store-release may
        // be reordered after. It gets the full barrier of LDAR (cpu/exclusive.zig).
        decode.setX(b, i.rt, b.load(decode.getXSp(b, i.rn), @enumFromInt(i.size), false, .x));
        b.fence();
        return;
    }
    // With o3 set else only SWP (opc 0); ST64B and the others are not implemented.
    const op: ir.AtomicOp = if (i.o3) (if (i.opc == 0) .swp else return error.Undefined) else @enumFromInt(i.opc);
    const old = b.atomic(op, decode.getXSp(b, i.rn), decode.getX(b, i.rs), @enumFromInt(i.size));
    decode.setX(b, i.rt, old);
}

/// Lowers CAS and CASP (the load/store exclusive class with o1 = 1, and o2 = 1 for CAS or a
/// size of 0x for CASP).
pub fn lowerCas(b: *ir.Builder, insn: u32, pc: u64) decode.Error!void {
    const i: Excl = @bitCast(insn);
    std.debug.assert(i.fixed == 0b001000 and i.o1);
    if (i.rt2 != 31) return error.Undefined;
    const addr = decode.getXSp(b, i.rn);
    if (i.o2) { // CAS
        const old = b.cas(addr, decode.getX(b, i.rs), decode.getX(b, i.rt), @enumFromInt(i.size));
        decode.setX(b, i.rs, old);
        return;
    }
    std.debug.assert(i.size < 2);
    // CASP: the registers are pairs starting at an even one.
    if (i.rs & 1 != 0 or i.rt & 1 != 0) return error.Undefined;
    if (i.size == 1) { // two X registers
        b.exit = .{ .system = .{ .pc = pc, .insn = insn } };
        return;
    }
    // Two W registers: one 64-bit compare-exchange, the first register in the low half.
    const expected = joinW(b, decode.getX(b, i.rs), decode.getX(b, i.rs + 1));
    const new = joinW(b, decode.getX(b, i.rt), decode.getX(b, i.rt + 1));
    const old = b.cas(addr, expected, new, .b64);
    decode.setX(b, i.rs, b.ext(.zext, old, .b32, .x));
    decode.setX(b, i.rs + 1, b.bin(.lshr, old, b.imm(32), .x));
}

fn joinW(b: *ir.Builder, lo: ir.Ref, hi: ir.Ref) ir.Ref {
    return b.bin(.@"or", b.ext(.zext, lo, .b32, .x), b.bin(.shl, hi, b.imm(32), .x), .x);
}

/// CASP of two X registers: what `casPair` performs (an `Exit.system` instruction).
pub fn isCasPair(insn: u32) bool {
    return insn & 0xffa0_7c00 == 0x4820_7c00;
}

/// The new memory value of `op` on `old` with operand `v`, both `size` bytes (zero-extended
/// in, the low `size` bytes count out).
pub fn apply(op: ir.AtomicOp, old: u64, v: u64, size: ir.Size) u64 {
    const sh: u6 = @intCast(64 - @as(u32, size.bits()));
    const vs: i64 = @as(i64, @bitCast(v << sh)) >> sh;
    const os: i64 = @as(i64, @bitCast(old << sh)) >> sh;
    const vu = (v << sh) >> sh;
    return switch (op) {
        .add => old +% v,
        .clr => old & ~v,
        .eor => old ^ v,
        .set => old | v,
        .smax => if (os >= vs) old else v,
        .smin => if (os <= vs) old else v,
        .umax => if (old >= vu) old else v,
        .umin => if (old <= vu) old else v,
        .swp => v,
    };
}

fn ones(size: ir.Size) u64 {
    return if (size == .b64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(size.bits())) - 1;
}

/// Performs the `atomic` op of the interpreter: returns the old value.
pub fn rmw(m: *machine.Machine, cpu: machine.Vcpu, va: u64, op: ir.AtomicOp, v: u64, size: ir.Size) machine.Access {
    if (va % size.bytes() != 0) return .{ .fault = .{ .kind = .alignment } };
    const pa = switch (m.atomicPa(cpu, va, size)) {
        .ok => |pa| pa,
        .fault => |f| return .{ .fault = f },
        .split => unreachable,
    };
    if (m.bus.isRam(pa)) {
        var old = m.bus.loadAtomicSized(pa, size).?;
        while (true) {
            const got = m.bus.exchangeIf(pa, size, old, apply(op, old, v, size)).?;
            if (got == old) break;
            old = got;
        }
        traceAccess(m, cpu, va, pa, size, apply(op, old, v, size));
        return .{ .ok = old };
    }
    // A device: no atomicity to be had, a load and a store.
    const old = switch (m.load(cpu, va, size, false)) {
        .ok => |old| old,
        else => |x| return x,
    };
    return switch (m.store(cpu, va, size, apply(op, old, v, size), false)) {
        .ok => .{ .ok = old },
        else => |x| x,
    };
}

/// Performs the `cas` op of the interpreter: returns the old value.
pub fn cas(m: *machine.Machine, cpu: machine.Vcpu, va: u64, expected: u64, v: u64, size: ir.Size) machine.Access {
    if (va % size.bytes() != 0) return .{ .fault = .{ .kind = .alignment } };
    const pa = switch (m.atomicPa(cpu, va, size)) {
        .ok => |pa| pa,
        .fault => |f| return .{ .fault = f },
        .split => unreachable,
    };
    if (m.bus.isRam(pa)) {
        const old = m.bus.exchangeIf(pa, size, expected, v).?;
        if (old == expected & ones(size)) traceAccess(m, cpu, va, pa, size, v);
        return .{ .ok = old };
    }
    const old = switch (m.load(cpu, va, size, false)) {
        .ok => |old| old,
        else => |x| return x,
    };
    if (old != expected & ones(size)) return .{ .ok = old };
    return switch (m.store(cpu, va, size, v, false)) {
        .ok => .{ .ok = old },
        else => |x| x,
    };
}

fn traceAccess(m: *machine.Machine, cpu: machine.Vcpu, va: u64, pa: u64, size: ir.Size, v: u64) void {
    const s = cpu.state;
    if (m.trace) |t| t.access(.{ .kind = .store, .size = size.bytes(), .el = s.el, .pc = va, .insns = s.insns, .to_pc = pa, .to_insns = v });
}

/// Performs CASP of two X registers at `state.pc` (an `Exit.system` instruction): compares
/// and stores both halves under the machine's pair lock.
pub fn casPair(m: *machine.Machine, cpu: machine.Vcpu, insn: u32) ?machine.Stop {
    const s = cpu.state;
    const pc = s.pc;
    const i: Excl = @bitCast(insn);
    const addr = if (i.rn == 31) s.get(.sp) else s.regs[i.rn];
    if (addr % 16 != 0) return abort(s, .{ .kind = .alignment }, addr, pc);
    const expected = [2]u64{ xt(s, i.rs), xt(s, i.rs + 1) };
    const values = [2]u64{ xt(s, i.rt), xt(s, i.rt + 1) };
    var old: [2]u64 = undefined;
    const pa = switch (m.atomicPa(cpu, addr, .b64)) {
        .ok => |pa| pa,
        .fault => |f| return abort(s, f, addr, pc),
        .split => unreachable,
    };
    if (m.bus.isRam(pa)) {
        m.pair_lock.acquire();
        defer m.pair_lock.release();
        old = .{ m.bus.loadAtomic(pa).?, m.bus.loadAtomic(pa + 8).? };
        if (old[0] == expected[0] and old[1] == expected[1]) {
            _ = m.bus.storeAtomic(pa, values[0]);
            _ = m.bus.storeAtomic(pa + 8, values[1]);
            if (m.trace) |t| t.access(.{ .kind = .store, .size = 16, .el = s.el, .pc = addr, .insns = s.insns, .to_pc = pa, .to_insns = values[0] });
        }
    } else {
        // A device: no atomicity to be had, compare and store.
        for (0..2) |k| {
            const at = addr +% 8 * k;
            old[k] = switch (m.load(cpu, at, .b64, false)) {
                .ok => |v| v,
                .fault => |f| return abort(s, f, at, pc),
                .bus_error => |bad| return .{ .bus_error = .{ .pc = pc, .addr = bad } },
            };
        }
        if (old[0] == expected[0] and old[1] == expected[1]) {
            for (0..2) |k| {
                const at = addr +% 8 * k;
                switch (m.store(cpu, at, .b64, values[k], false)) {
                    .ok => {},
                    .fault => |f| return abort(s, f, at, pc),
                    .bus_error => |bad| return .{ .bus_error = .{ .pc = pc, .addr = bad } },
                }
            }
        }
    }
    if (i.rs != 31) s.regs[i.rs] = old[0];
    if (i.rs + 1 != 31) s.regs[i.rs + 1] = old[1];
    s.pc = pc +% 4;
    return null;
}

fn xt(s: *const state.State, r: u5) u64 {
    return if (r == 31) 0 else s.regs[r];
}

fn abort(s: *state.State, f: mmu.Fault, va: u64, pc: u64) ?machine.Stop {
    exception.takeAbort(s, f, va, .write, pc);
    return null;
}

test apply {
    const t = std.testing;
    try t.expectEqual(0x1_0000_0000, apply(.add, 0xffff_ffff, 1, .b64));
    try t.expectEqual(0xf0, apply(.clr, 0xff, 0x0f, .b8));
    try t.expectEqual(0xff, apply(.eor, 0xf0, 0x0f, .b8));
    try t.expectEqual(0xff, apply(.set, 0xf0, 0x0f, .b8));
    // 0x80 is -128 as a byte: the signed max of it and 1 is 1, the unsigned max 0x80.
    try t.expectEqual(1, apply(.smax, 0x80, 1, .b8));
    try t.expectEqual(0x80, apply(.smin, 0x80, 1, .b8));
    try t.expectEqual(0x80, apply(.umax, 0x80, 1, .b8));
    try t.expectEqual(1, apply(.umin, 0x80, 1, .b8));
    // The operand's bits above the size don't count.
    try t.expectEqual(0x7fff, apply(.smax, 0x7fff, 0xffff_8000, .b16));
    try t.expectEqual(0xffff_8000, apply(.smin, 0x7fff, 0xffff_8000, .b16));
    try t.expectEqual(0xffff_ffff, apply(.umax, 0xffff_ffff, 0x1_0000_0000, .b32));
    try t.expectEqual(@as(u64, 1 << 63), apply(.smin, 0, 1 << 63, .b64));
    try t.expectEqual(0, apply(.smax, 0, 1 << 63, .b64));
    try t.expectEqual(5, apply(.swp, 9, 5, .b32));
}

test isCasPair {
    // Encodings from llvm-mc -mattr=+lse.
    try std.testing.expect(isCasPair(0x4820_7c82)); // casp x0, x1, x2, x3, [x4]
    try std.testing.expect(isCasPair(0x4860_fc82)); // caspal x0, x1, x2, x3, [x4]
    try std.testing.expect(!isCasPair(0x0820_7c82)); // casp w0, w1, w2, w3, [x4]
    try std.testing.expect(!isCasPair(0xc8a0_7c41)); // cas x0, x1, [x2]
}
