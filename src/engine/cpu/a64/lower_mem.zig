//! Lowering of the A64 integer loads and stores.
//!
//! Every form computes its address first, then does its accesses, then writes registers, so a
//! faulting access leaves the guest registers untouched.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const decode = @import("decode.zig");
const exclusive = @import("../exclusive.zig");
const atomic = @import("../atomic.zig");
const extended = @import("lower_int.zig").extended;
const Error = decode.Error;
const getX = decode.getX;
const getXSp = decode.getXSp;
const setX = decode.setX;
const setXSp = decode.setXSp;

const Literal = packed struct(u32) { rt: u5, imm19: u19, fixed: u6, opc: u2 };
const Pair = packed struct(u32) { rt: u5, rn: u5, rt2: u5, imm7: u7, load: bool, mode: Mode, fixed: u5, opc: u2 };
const UnsignedImm = packed struct(u32) { rt: u5, rn: u5, imm12: u12, opc: u2, fixed: u6, size: u2 };
const Imm9 = packed struct(u32) { rt: u5, rn: u5, mode: u2, imm9: u9, fixed1: u1, opc: u2, fixed: u6, size: u2 };
const RegOffset = packed struct(u32) { rt: u5, rn: u5, fixed2: u2, s: bool, option: u3, rm: u5, fixed1: u1, opc: u2, fixed: u6, size: u2 };

/// Addressing mode of the pair forms (bits 24:23).
const Mode = enum(u2) { no_allocate, post_index, offset, pre_index };

/// Loads and stores (op0 = x1x0).
pub fn loadStore(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    std.debug.assert(insn >> 26 & 1 == 0); // SIMD&FP registers: lower_fp.zig
    return switch (insn >> 27 & 7) {
        0b001 => if (insn >> 24 & 7 == 0) exclusive.lower(b, insn, pc) else error.Undefined,
        0b011 => switch (insn >> 24 & 3) {
            0b00 => literal(b, @bitCast(insn), pc),
            0b01 => if (insn >> 21 & 1 == 0 and insn >> 10 & 3 == 0) orderedUnscaled(b, @bitCast(insn)) else error.Undefined, // memory tags
            else => error.Undefined,
        },
        0b101 => pair(b, @bitCast(insn)),
        0b111 => if (insn >> 24 & 1 == 1)
            unsignedImm(b, @bitCast(insn))
        else if (insn >> 21 & 1 == 0)
            imm9(b, @bitCast(insn))
        else if (insn >> 10 & 3 == 0b10)
            regOffset(b, @bitCast(insn))
        else if (insn >> 10 & 3 == 0b00)
            atomic.lowerMemOp(b, insn)
        else
            error.Undefined, // PAC loads
        else => error.Undefined,
    };
}

/// What a single-register load/store does, from its size and opc fields.
const Access = struct {
    size: ir.Size,
    kind: enum { store, load, prefetch },
    signed: bool = false,
    /// Sign-extending loads to a W register zero-extend from bit 32.
    width: ir.Width = .x,
};

fn access(size: u2, opc: u2) ?Access {
    const s: ir.Size = @enumFromInt(size);
    return switch (opc) {
        0b00 => .{ .size = s, .kind = .store },
        0b01 => .{ .size = s, .kind = .load },
        0b10 => if (size == 3) .{ .size = s, .kind = .prefetch } else .{ .size = s, .kind = .load, .signed = true },
        0b11 => if (size >= 2) null else .{ .size = s, .kind = .load, .signed = true, .width = .w },
    };
}

fn transfer(b: *ir.Builder, a: Access, rt: u5, addr: ir.Ref) void {
    transferAs(b, a, rt, addr, false);
}

/// With EL0's permissions if `unpriv`.
fn transferAs(b: *ir.Builder, a: Access, rt: u5, addr: ir.Ref, unpriv: bool) void {
    switch (a.kind) {
        .store => b.storeAs(addr, getX(b, rt), a.size, unpriv),
        .load => setX(b, rt, b.loadAs(addr, a.size, a.signed, a.width, unpriv)),
        .prefetch => unreachable, // PRFM and PRFUM are hints; callers emit nothing
    }
}

pub fn plus(b: *ir.Builder, base: ir.Ref, offset: u64) ir.Ref {
    return if (offset == 0) base else b.bin(.add, base, b.imm(offset), .x);
}

/// LDR (literal), LDRSW (literal), PRFM (literal).
fn literal(b: *ir.Builder, i: Literal, pc: u64) Error!void {
    const offset: u64 = @bitCast(@as(i64, @as(i19, @bitCast(i.imm19))) * 4);
    const addr = b.pcRel(pc +% offset);
    switch (i.opc) {
        0b00 => setX(b, i.rt, b.load(addr, .b32, false, .x)),
        0b01 => setX(b, i.rt, b.load(addr, .b64, false, .x)),
        0b10 => setX(b, i.rt, b.load(addr, .b32, true, .x)),
        0b11 => {},
    }
}

/// LDP, STP, LDPSW, LDNP, STNP.
fn pair(b: *ir.Builder, i: Pair) Error!void {
    const signed = i.opc == 0b01; // LDPSW
    if (i.opc == 0b11 or (signed and (!i.load or i.mode == .no_allocate))) return error.Undefined;
    const size: ir.Size = if (i.opc == 0b10) .b64 else .b32;
    const offset: u64 = @bitCast(@as(i64, @as(i7, @bitCast(i.imm7))) * size.bytes());

    const base = getXSp(b, i.rn);
    const addr = if (i.mode == .post_index) base else plus(b, base, offset);
    const addr2 = plus(b, addr, size.bytes());
    if (i.load) {
        const v1 = b.load(addr, size, signed, .x);
        const v2 = b.load(addr2, size, signed, .x);
        setX(b, i.rt, v1);
        setX(b, i.rt2, v2);
    } else {
        b.store(addr, getX(b, i.rt), size);
        b.store(addr2, getX(b, i.rt2), size);
    }
    switch (i.mode) {
        .post_index => setXSp(b, i.rn, plus(b, base, offset)),
        .pre_index => setXSp(b, i.rn, addr),
        .offset, .no_allocate => {},
    }
}

/// LDR/STR (unsigned immediate), scaled by the access size.
fn unsignedImm(b: *ir.Builder, i: UnsignedImm) Error!void {
    const a = access(i.size, i.opc) orelse return error.Undefined;
    if (a.kind == .prefetch) return;
    const addr = plus(b, getXSp(b, i.rn), @as(u64, i.imm12) << i.size);
    transfer(b, a, i.rt, addr);
}

/// LDUR/STUR (unscaled), the post- and pre-index forms, and LDTR/STTR (unprivileged).
fn imm9(b: *ir.Builder, i: Imm9) Error!void {
    const a = access(i.size, i.opc) orelse return error.Undefined;
    const offset: u64 = @bitCast(@as(i64, @as(i9, @bitCast(i.imm9))));
    const base = getXSp(b, i.rn);
    switch (i.mode) {
        0b00 => if (a.kind != .prefetch) transfer(b, a, i.rt, plus(b, base, offset)),
        0b01, 0b11 => {
            if (a.kind == .prefetch) return error.Undefined;
            const post = i.mode == 0b01;
            const updated = plus(b, base, offset);
            transfer(b, a, i.rt, if (post) base else updated);
            setXSp(b, i.rn, updated);
        },
        // LDTR/STTR: at EL1 with EL0's permissions.
        0b10 => {
            if (a.kind == .prefetch) return error.Undefined;
            transferAs(b, a, i.rt, plus(b, base, offset), true);
        },
    }
}

/// LDAPUR(S) and STLUR (FEAT_LRCPC2): LDUR and STUR with the ordering of LDAPR and STLR, as
/// cpu/exclusive.zig orders LDAR and STLR.
fn orderedUnscaled(b: *ir.Builder, i: Imm9) Error!void {
    const a = access(i.size, i.opc) orelse return error.Undefined;
    const addr = plus(b, getXSp(b, i.rn), @bitCast(@as(i64, @as(i9, @bitCast(i.imm9)))));
    switch (a.kind) {
        .load => {
            transfer(b, a, i.rt, addr);
            b.fence();
        },
        .store => {
            b.fence();
            transfer(b, a, i.rt, addr);
            b.fence();
        },
        .prefetch => return error.Undefined,
    }
}

/// LDR/STR (register offset): Rn + extend(Rm) << (S ? log2(size) : 0).
fn regOffset(b: *ir.Builder, i: RegOffset) Error!void {
    const a = access(i.size, i.opc) orelse return error.Undefined;
    if (i.option & 0b010 == 0) return error.Undefined;
    if (a.kind == .prefetch) return;
    const offset = extended(b, getX(b, i.rm), i.option, if (i.s) i.size else 0);
    transfer(b, a, i.rt, b.bin(.add, getXSp(b, i.rn), offset, .x));
}
