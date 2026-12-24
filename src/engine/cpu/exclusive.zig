//! Load/store exclusive (LDXR/STXR and their acquire/release and pair forms) and load-acquire /
//! store-release (LDAR/STLR), the ARMv8.0 synchronization primitives. Linux needs them even on
//! one CPU: every atomic, spinlock and refcount is an LDXR/STXR loop.
//!
//! The exclusive monitor is part of the vCPU state (`Reg.excl_*`): a load-exclusive marks its
//! address and remembers the value(s) it loaded, and lowers to plain IR (loads and `set`s), so
//! it stays inside JIT regions. A store-exclusive succeeds if the address is still marked and
//! memory still holds the loaded value(s), and always clears the mark: one of a register is an
//! IR op (`store_excl`, `storeOne` in the interpreter, a compare-exchange in JIT code), one of
//! a pair ends the block and runs in the engine (`store`). CLREX, exception entry and exception return clear the
//! mark too. Comparing values is what QEMU does as well (it can't see an A-B-A change, which
//! LDXR/STXR loops don't care about). On RAM the compare and the store are one atomic
//! compare-exchange (vm/machine.zig `storeExclusive`), which acts as the global monitor between
//! vCPUs: of several vCPUs racing on one location exactly one succeeds. A pair of 64-bit
//! registers is compared and stored under a machine-wide lock instead (wasm has no 128-bit
//! atomics), which is atomic against other store-exclusive pairs.
//!
//! Ordering: LDAR, LDAXR and LDAXP are followed by a fence, STLR has one before and after it,
//! and the compare-exchange is a full barrier itself, so acquire and release (RCsc) hold
//! between vCPUs whatever the host's memory model.
//! Not modeled: the alignment fault of a misaligned load-exclusive or load-acquire (Linux never
//! does one); misaligned store-exclusives do fault.

const std = @import("std");
const ir = @import("../ir/ir.zig");
const decode = @import("a64/decode.zig");
const state = @import("state.zig");
const exception = @import("exception.zig");
const machine = @import("../vm/machine.zig");
const atomic = @import("atomic.zig");

/// The load/store exclusive class (insn[29:24] = 0b001000).
const Excl = packed struct(u32) { rt: u5, rn: u5, rt2: u5, o0: bool, rs: u5, o1: bool, l: bool, o2: bool, fixed: u6, size: u2 };

/// Lowers the load/store exclusive class.
pub fn lower(b: *ir.Builder, insn: u32, pc: u64) decode.Error!void {
    const i: Excl = @bitCast(insn);
    if (i.fixed != 0b001000) return error.Undefined;
    const size: ir.Size = @enumFromInt(i.size);
    if (i.o2) {
        // LDAR, STLR. With o0 = 0 they are LDLAR/STLLR (LORegions), with o1 = 1 CAS (LSE).
        if (i.o1) return atomic.lowerCas(b, insn, pc);
        if (!i.o0) return error.Undefined;
        const addr = decode.getXSp(b, i.rn);
        if (i.l) {
            decode.setX(b, i.rt, b.load(addr, size, false, .x));
            b.fence();
        } else {
            b.fence();
            b.store(addr, decode.getX(b, i.rt), size);
            b.fence();
        }
        return;
    }
    if (i.o1 and i.size < 2) return atomic.lowerCas(b, insn, pc); // CASP (LSE)
    if (!i.l and i.o1) {
        b.exit = .{ .system = .{ .pc = pc, .insn = insn } };
        return;
    }
    if (!i.l) { // STXR, STLXR
        const status = b.storeExcl(decode.getXSp(b, i.rn), b.get(.excl_addr), b.get(.excl_lo), decode.getX(b, i.rt), size);
        b.set(.excl_addr, b.imm(state.excl_none));
        decode.setX(b, i.rs, status);
        return;
    }
    const addr = decode.getXSp(b, i.rn);
    if (i.o1) { // LDXP, LDAXP
        const e = pairElement(i.size);
        const lo = b.load(addr, e, false, .x);
        const hi = b.load(b.bin(.add, addr, b.imm(e.bytes()), .x), e, false, .x);
        decode.setX(b, i.rt, lo);
        decode.setX(b, i.rt2, hi);
        b.set(.excl_lo, lo);
        b.set(.excl_hi, hi);
    } else { // LDXR, LDAXR
        const v = b.load(addr, size, false, .x);
        decode.setX(b, i.rt, v);
        b.set(.excl_lo, v);
    }
    b.set(.excl_addr, addr);
    if (i.o0) b.fence(); // LDAXR, LDAXP
}

fn pairElement(size: u2) ir.Size {
    return if (size == 3) .b64 else .b32;
}

/// STXR, STLXR, STXP, STLXP: what `store` performs.
pub fn isStore(insn: u32) bool {
    return insn & 0x3fc0_0000 == 0x0800_0000 and (insn >> 21 & 1 == 0 or insn >> 31 == 1);
}

/// Performs the `store_excl` op of the interpreter: 0 if it stored, 1 if not.
pub fn storeOne(m: *machine.Machine, cpu: machine.Vcpu, addr: u64, mark: u64, expected: u64, v: u64, size: ir.Size) machine.Access {
    if (addr % size.bytes() != 0) return .{ .fault = .{ .kind = .alignment } };
    if (mark != addr) return .{ .ok = 1 };
    switch (m.storeExclusive(cpu, addr, size, 1, .{ expected, 0 }, .{ v, 0 })) {
        .stored => |stored| return .{ .ok = @intFromBool(!stored) },
        .fault => |f| return .{ .fault = f },
        .not_ram => {
            // A device: no atomicity to be had, compare and store.
            switch (m.load(cpu, addr, size, false)) {
                .ok => |old| if (old != expected) return .{ .ok = 1 },
                else => |x| return x,
            }
            return switch (m.store(cpu, addr, size, v, false)) {
                .ok => .{ .ok = 0 },
                .fault => |f| .{ .fault = f },
                .bus_error => |pa| .{ .bus_error = pa },
            };
        },
    }
}

/// Performs a store-exclusive pair at `state.pc` (an `Exit.system` instruction).
pub fn store(m: *machine.Machine, cpu: machine.Vcpu, insn: u32) ?machine.Stop {
    const s = cpu.state;
    const pc = s.pc;
    const i: Excl = @bitCast(insn);
    const addr = if (i.rn == 31) s.get(.sp) else s.regs[i.rn];
    const e: ir.Size = if (i.o1) pairElement(i.size) else @enumFromInt(i.size);
    const n: usize = if (i.o1) 2 else 1;
    if (addr % (e.bytes() * n) != 0) {
        exception.takeAbort(s, .{ .kind = .alignment }, addr, .write, pc);
        return null;
    }
    var status: u64 = 1;
    if (s.get(.excl_addr) == addr) {
        const expected = [2]u64{ s.get(.excl_lo), s.get(.excl_hi) };
        const values = [2]u64{ xt(s, i.rt), xt(s, i.rt2) };
        switch (m.storeExclusive(cpu, addr, e, @intCast(n), expected, values)) {
            .stored => |stored| status = @intFromBool(!stored),
            .fault => |f| return abort(s, f, addr, pc),
            .not_ram => {
                // A device: no atomicity to be had, compare and store.
                var same = true;
                for (0..n) |k| {
                    const at = addr +% k * e.bytes();
                    switch (m.load(cpu, at, e, false)) {
                        .ok => |v| same = same and v == expected[k],
                        .fault => |f| return abort(s, f, at, pc),
                        .bus_error => |pa| return .{ .bus_error = .{ .pc = pc, .addr = pa } },
                    }
                }
                if (same) {
                    for (0..n) |k| {
                        const at = addr +% k * e.bytes();
                        switch (m.store(cpu, at, e, values[k], false)) {
                            .ok => {},
                            .fault => |f| return abort(s, f, at, pc),
                            .bus_error => |pa| return .{ .bus_error = .{ .pc = pc, .addr = pa } },
                        }
                    }
                    status = 0;
                }
            },
        }
    }
    s.set(.excl_addr, state.excl_none);
    if (i.rs != 31) s.regs[i.rs] = status;
    s.pc = pc +% 4;
    return null;
}

fn xt(s: *const state.State, r: u5) u64 {
    return if (r == 31) 0 else s.regs[r];
}

fn abort(s: *state.State, f: @import("mmu.zig").Fault, va: u64, pc: u64) ?machine.Stop {
    exception.takeAbort(s, f, va, .write, pc);
    return null;
}

test isStore {
    // Encodings from llvm-mc.
    try std.testing.expect(isStore(0xc802_7c20)); // stxr w2, x0, [x1]
    try std.testing.expect(isStore(0x8802_fc20)); // stlxr w2, w0, [x1]
    try std.testing.expect(isStore(0x0802_7c20)); // stxrb w2, w0, [x1]
    try std.testing.expect(isStore(0xc822_0c20)); // stxp w2, x0, x3, [x1]
    try std.testing.expect(isStore(0x8822_8c20)); // stlxp w2, w0, w3, [x1]
    try std.testing.expect(!isStore(0xc85f_7c20)); // ldxr x0, [x1]
    try std.testing.expect(!isStore(0xc89f_fc20)); // stlr x0, [x1]
    try std.testing.expect(!isStore(0x0822_7c20)); // casp (v8.1): size 0 with o1
}
