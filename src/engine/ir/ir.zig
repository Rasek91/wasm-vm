//! The intermediate representation that the A64 decoder lowers to and that the interpreter and
//! the wasm JIT execute.
//!
//! Design:
//! - One `Block` per guest basic block: straight-line `ops` followed by one `Exit`. A block ends
//!   at a branch, before an undefined instruction, after an instruction the engine performs
//!   (`Exit.system`), at a 4 KiB page boundary, or after `max_block_insns` instructions. PC only
//!   changes at the exit, so no op reads or writes it.
//! - Blocks are position independent: the same code runs at every VA it is mapped at (shared
//!   libraries and executables at a different base in every process, ASLR). The PC-relative
//!   values a block uses (`pcrel` ops, the exits' targets, the PCs of its instructions) are
//!   given for the block at `Block.pc`, where it was translated; running it at `Block.pc + d`
//!   moves them all by `d`.
//! - Ops are in SSA form by position: op `i` defines value `i` (a u64), and operands (`Ref`) name
//!   earlier ops of the same block. Ops without a result (`set`, `store`) define an unused value.
//! - Guest state is only touched by `get`/`set` of a `Reg` (X0–X30, SP, NZCV and the system
//!   registers without side effects). The flags are an ordinary register holding NZCV in its
//!   PSTATE bit positions, written by an explicit `set` after a flag op (`nzcv_adc`,
//!   `nzcv_logic`). A JIT can keep every `Reg` in a wasm local and write back only the dirty
//!   ones at exits.
//! - The SIMD&FP registers, FPCR and FPSR are the exception: only `vload`, `vstore` and `simd`
//!   touch them, in `State` (never through `get`/`set`), so they need no write-back.
//! - XZR does not exist here: the decoder turns reads of XZR into `imm 0` and drops writes.
//! - `width = .w` gives an op 32-bit semantics: it only looks at the low 32 bits of its operands
//!   where that matters (shifts, division, flags, ...) and zero-extends its result.
//! - Memory ops carry the index of their guest instruction, so a faulting access can report the
//!   exact guest PC. All `set`s of an instruction come after its loads, so the guest state is
//!   precise at every fault, which then becomes an exception. Addresses are virtual; how they
//!   translate depends on the context the block was lowered in (a64/decode.zig `Context`).

const std = @import("std");
const Reg = @import("../cpu/state.zig").Reg;

/// The value defined by an earlier op of the same block (its index).
pub const Ref = u16;

/// The most guest instructions in one block.
pub const max_block_insns = 64;
/// The most ops lowering one guest instruction may emit.
pub const max_insn_ops = 24;
/// The most ops in one block.
pub const max_block_ops = max_block_insns * max_insn_ops;

/// The values of a block's ops while the interpreter runs it. Kept per vCPU by the caller, since
/// a local array of this size would be filled with 0xaa on every call in safe builds.
pub const Values = [max_block_ops]u64;

pub const Width = enum(u1) { x, w };

/// Memory access size.
pub const Size = enum(u2) {
    b8,
    b16,
    b32,
    b64,

    pub fn bytes(s: Size) u8 {
        return @as(u8, 1) << @intFromEnum(s);
    }

    pub fn bits(s: Size) u8 {
        return 8 * s.bytes();
    }
};

/// A64 condition codes.
pub const Cond = enum(u4) { eq, ne, hs, lo, mi, pl, vs, vc, hi, ls, ge, lt, gt, le, al, nv };

pub const Bin = struct { a: Ref, b: Ref, width: Width = .x };
pub const Un = struct { a: Ref, width: Width = .x };
pub const Tri = struct { a: Ref, b: Ref, c: Ref, width: Width = .x };
/// Sign or zero extension from the low `from` bits.
pub const Ext = struct { a: Ref, from: Size, width: Width = .x };
pub const Set = struct { reg: Reg, v: Ref };
pub const Test = struct { nzcv: Ref, cond: Cond };
pub const Select = struct { c: Ref, t: Ref, f: Ref, width: Width = .x };
/// Memory accesses use the permissions of the block's EL, or EL0's if `unpriv` (LDTR/STTR).
pub const Load = struct { addr: Ref, size: Size, signed: bool = false, width: Width = .x, unpriv: bool = false, insn: u8 };
pub const Store = struct { addr: Ref, v: Ref, size: Size, unpriv: bool = false, insn: u8 };
/// A store-exclusive of one register (cpu/exclusive.zig): `mark` and `expected` are the
/// exclusive monitor's address and value.
pub const StoreExcl = struct { addr: Ref, mark: Ref, expected: Ref, v: Ref, size: Size, insn: u8 };
/// The operation of an `atomic` op (the LSE atomic memory operations, cpu/atomic.zig).
pub const AtomicOp = enum(u4) {
    add,
    /// AND NOT (LDCLR).
    clr,
    eor,
    /// OR (LDSET).
    set,
    smax,
    smin,
    umax,
    umin,
    swp,
};
/// LDADD and the others, SWP: `size` bytes at `addr` become `op`(old, v), atomically.
pub const Atomic = struct { addr: Ref, v: Ref, size: Size, op: AtomicOp, insn: u8 };
/// CAS: the `size` bytes at `addr` become `v` if they are `expected`, atomically.
pub const Cas = struct { addr: Ref, expected: Ref, v: Ref, size: Size, insn: u8 };
/// CRC32B/H/W/X (CRC32CB/H/W/X if `c`): the CRC `a` (32 bits) updated with the low `size`
/// bytes of `b`.
pub const Crc = struct { a: Ref, b: Ref, size: Size, c: bool };
/// A load or store of SIMD&FP register `reg` (cpu/state.zig `State.v`): `bytes` is 1, 2, 4, 8
/// or 16. Loads clear the rest of the register.
pub const VMem = struct { addr: Ref, reg: u8, bytes: u8, insn: u8 };
/// An FP/AdvSIMD instruction, performed by cpu/a64/simd.zig `exec` on the SIMD&FP registers,
/// FPCR and FPSR, with `a` as its general-purpose operand; its value is the general-purpose
/// result. `aux` is the element of a structure load or store.
pub const Simd = struct { insn: u32, a: Ref, aux: u8 = 0 };

pub const Op = union(enum) {
    /// A constant.
    imm: u64,
    /// A PC-relative constant (ADR, ADRP, BL's return address, literal addresses): this value
    /// when the block runs at `Block.pc`, moved with the block otherwise.
    pcrel: u64,
    /// Reads a guest register.
    get: Reg,
    /// Writes a guest register.
    set: Set,

    add: Bin,
    sub: Bin,
    mul: Bin,
    @"and": Bin,
    @"or": Bin,
    xor: Bin,
    /// Shifts and rotates take the amount modulo the width, like LSLV/LSRV/ASRV/RORV.
    shl: Bin,
    lshr: Bin,
    ashr: Bin,
    ror: Bin,
    /// Division rounds toward zero. x / 0 = 0 and INT_MIN / -1 = INT_MIN, like UDIV/SDIV.
    udiv: Bin,
    sdiv: Bin,
    /// The high 64 bits of the 128-bit product (64-bit only).
    umulh: Bin,
    smulh: Bin,

    not: Un,
    /// Count leading zero bits / leading bits equal to the sign bit (excluding the sign bit).
    clz: Un,
    cls: Un,
    /// Reverse the bits / the bytes / the bytes of each 16-bit or 32-bit part.
    rbit: Un,
    rev: Un,
    rev16: Un,
    rev32: Un,
    sext: Ext,
    zext: Ext,

    /// a + b + c, where c is 0 or 1 (the carry in).
    adc: Tri,
    /// NZCV of a + b + c, as `adc` computes it.
    nzcv_adc: Tri,
    /// NZCV of a logical result: N and Z from `a`, C = V = 0.
    nzcv_logic: Un,
    /// 1 if `cond` holds for the NZCV value, else 0.
    cond: Test,
    /// c != 0 ? t : f
    select: Select,

    /// Loads `size` bytes (little-endian) and zero- or sign-extends them.
    load: Load,
    store: Store,
    /// STXR, STLXR: an alignment fault unless `addr` is aligned to `size`; then, if `addr` is
    /// `mark` and memory still holds `expected` there, stores `v`, as one atomic
    /// compare-exchange (a full barrier). Its value is 0 if it stored, else 1.
    store_excl: StoreExcl,
    /// An alignment fault unless `addr` is aligned to `size`; then one atomic read-modify-write
    /// (a full barrier). Its value is the old memory value, zero-extended.
    atomic: Atomic,
    /// An alignment fault unless `addr` is aligned to `size`; then one atomic compare-exchange
    /// (a full barrier; a write access even if it doesn't store). Its value is the old memory
    /// value, zero-extended.
    cas: Cas,
    crc32: Crc,
    vload: VMem,
    vstore: VMem,
    simd: Simd,
    /// A full memory barrier between the vCPUs (DMB, DSB, acquire/release ordering).
    fence,
};

/// What happens after the ops of a block. Every variant names its successor statically except
/// `indirect`, so a JIT can find and compile the static successors of a block. The PCs are
/// those of the block at `Block.pc` (they move with it).
pub const Exit = union(enum) {
    /// Continue at this guest PC (direct branch or fall-through).
    jump: u64,
    /// Continue at `nonzero` if the value `cond` is non-zero, else at `zero`.
    branch: struct { cond: Ref, nonzero: u64, zero: u64 },
    /// Continue at the address in this value (BR/BLR/RET). One to a `pcrel` value (ISB, DAIF
    /// writes) goes through the engine's dispatcher if that has anything to do.
    indirect: Ref,
    /// The instruction at this PC is unallocated or not supported yet: it takes an Unknown
    /// reason exception.
    undefined: u64,
    /// The instruction at `pc` (the last of the block) needs the engine: exception generation,
    /// ERET, system register writes that change the execution context, TLB maintenance, ...
    /// (a64/lower_sys.zig `execute`). It counts as part of the block.
    system: struct { pc: u64, insn: u32 },
};

pub const Block = struct {
    /// The guest PC of the first instruction.
    pc: u64,
    /// The number of guest instructions executed by the block (not counting an undefined one).
    insns: u32,
    ops: []const Op,
    exit: Exit,

    /// True for `b .`: a block that does nothing but jump to itself.
    pub fn isSelfLoop(block: *const Block) bool {
        return block.ops.len == 0 and block.exit == .jump and block.exit.jump == block.pc;
    }

    /// Where the callee returns to if the block ends with a call (BL, BLR: X30 is set to the
    /// PC after the block), given for the block at `pc`.
    pub fn returnSite(block: *const Block) ?u64 {
        const end = block.pc +% 4 * @as(u64, block.insns);
        for (block.ops) |op| switch (op) {
            .set => |s| if (s.reg == Reg.x(30)) switch (block.ops[s.v]) {
                .pcrel => |v| if (v == end) return end,
                else => {},
            },
            else => {},
        };
        return null;
    }
};

/// Appends the ops of one block to caller-provided storage.
///
/// Values the block already has are not emitted again: a register read after an earlier read or
/// write of it in the block is that value (the JIT keeps registers in locals anyway, but the
/// interpreter executes every op), and a constant is the earlier op with the same constant.
/// Registers only change through `set` (ir.zig's design), so this holds for the rest of the
/// block.
pub const Builder = struct {
    pc: u64,
    ops: []Op,
    len: usize = 0,
    insns: u32 = 0,
    exit: ?Exit = null,
    /// The value of each register so far (`none` if the block didn't read or write it yet).
    regs: [Reg.count]Ref = @splat(none),
    /// Recent constants, direct-mapped by value (`ref` `none` if unused).
    imms: [imm_slots]struct { v: u64, ref: Ref } = @splat(.{ .v = 0, .ref = none }),

    const none = std.math.maxInt(Ref);
    const imm_slots = 16;

    pub fn init(pc: u64, storage: []Op) Builder {
        std.debug.assert(storage.len >= max_insn_ops);
        return .{ .pc = pc, .ops = storage };
    }

    /// True if one more guest instruction is guaranteed to fit.
    pub fn hasRoom(b: *const Builder) bool {
        return b.ops.len - b.len >= max_insn_ops;
    }

    pub fn block(b: *const Builder) Block {
        return .{ .pc = b.pc, .insns = b.insns, .ops = b.ops[0..b.len], .exit = b.exit.? };
    }

    pub fn emit(b: *Builder, op: Op) Ref {
        b.ops[b.len] = op;
        b.len += 1;
        return @intCast(b.len - 1);
    }

    /// Drops the ops from `mark` on (an instruction that turned out to be lowered another way).
    pub fn rewind(b: *Builder, mark: usize) void {
        b.len = mark;
        // Values from before `mark` are still right, but which register holds which isn't:
        // read them again.
        b.regs = @splat(none);
        b.imms = @splat(.{ .v = 0, .ref = none });
    }

    pub fn imm(b: *Builder, v: u64) Ref {
        const slot = &b.imms[@intCast((v *% 0x9e37_79b9_7f4a_7c15) >> (64 - @ctz(@as(u64, imm_slots))))];
        if (slot.ref != none and slot.v == v) return slot.ref;
        const ref = b.emit(.{ .imm = v });
        slot.* = .{ .v = v, .ref = ref };
        return ref;
    }

    /// A PC-relative constant: `v` for the block at `b.pc`.
    pub fn pcRel(b: *Builder, v: u64) Ref {
        return b.emit(.{ .pcrel = v });
    }

    pub fn get(b: *Builder, reg: Reg) Ref {
        const known = &b.regs[@intFromEnum(reg)];
        if (known.* == none) known.* = b.emit(.{ .get = reg });
        return known.*;
    }

    pub fn set(b: *Builder, reg: Reg, v: Ref) void {
        _ = b.emit(.{ .set = .{ .reg = reg, .v = v } });
        b.regs[@intFromEnum(reg)] = v;
    }

    pub fn bin(b: *Builder, comptime tag: std.meta.Tag(Op), x: Ref, y: Ref, width: Width) Ref {
        return b.emit(@unionInit(Op, @tagName(tag), .{ .a = x, .b = y, .width = width }));
    }

    pub fn un(b: *Builder, comptime tag: std.meta.Tag(Op), x: Ref, width: Width) Ref {
        return b.emit(@unionInit(Op, @tagName(tag), .{ .a = x, .width = width }));
    }

    pub fn tri(b: *Builder, comptime tag: std.meta.Tag(Op), x: Ref, y: Ref, z: Ref, width: Width) Ref {
        return b.emit(@unionInit(Op, @tagName(tag), .{ .a = x, .b = y, .c = z, .width = width }));
    }

    pub fn ext(b: *Builder, comptime tag: std.meta.Tag(Op), x: Ref, from: Size, width: Width) Ref {
        return b.emit(@unionInit(Op, @tagName(tag), .{ .a = x, .from = from, .width = width }));
    }

    pub fn cond(b: *Builder, nzcv: Ref, c: Cond) Ref {
        return b.emit(.{ .cond = .{ .nzcv = nzcv, .cond = c } });
    }

    pub fn select(b: *Builder, c: Ref, t: Ref, f: Ref, width: Width) Ref {
        return b.emit(.{ .select = .{ .c = c, .t = t, .f = f, .width = width } });
    }

    /// A load by the guest instruction being lowered.
    pub fn load(b: *Builder, addr: Ref, size: Size, signed: bool, width: Width) Ref {
        return b.loadAs(addr, size, signed, width, false);
    }

    pub fn store(b: *Builder, addr: Ref, v: Ref, size: Size) void {
        b.storeAs(addr, v, size, false);
    }

    /// A load with EL0's permissions if `unpriv`.
    pub fn loadAs(b: *Builder, addr: Ref, size: Size, signed: bool, width: Width, unpriv: bool) Ref {
        return b.emit(.{ .load = .{ .addr = addr, .size = size, .signed = signed, .width = width, .unpriv = unpriv, .insn = b.insnIndex() } });
    }

    pub fn storeAs(b: *Builder, addr: Ref, v: Ref, size: Size, unpriv: bool) void {
        _ = b.emit(.{ .store = .{ .addr = addr, .v = v, .size = size, .unpriv = unpriv, .insn = b.insnIndex() } });
    }

    pub fn storeExcl(b: *Builder, addr: Ref, mark: Ref, expected: Ref, v: Ref, size: Size) Ref {
        return b.emit(.{ .store_excl = .{ .addr = addr, .mark = mark, .expected = expected, .v = v, .size = size, .insn = b.insnIndex() } });
    }

    pub fn atomic(b: *Builder, op: AtomicOp, addr: Ref, v: Ref, size: Size) Ref {
        return b.emit(.{ .atomic = .{ .addr = addr, .v = v, .size = size, .op = op, .insn = b.insnIndex() } });
    }

    pub fn cas(b: *Builder, addr: Ref, expected: Ref, v: Ref, size: Size) Ref {
        return b.emit(.{ .cas = .{ .addr = addr, .expected = expected, .v = v, .size = size, .insn = b.insnIndex() } });
    }

    pub fn crc32(b: *Builder, a: Ref, v: Ref, size: Size, c: bool) Ref {
        return b.emit(.{ .crc32 = .{ .a = a, .b = v, .size = size, .c = c } });
    }

    pub fn vload(b: *Builder, addr: Ref, reg: u8, bytes: u8) void {
        _ = b.emit(.{ .vload = .{ .addr = addr, .reg = reg, .bytes = bytes, .insn = b.insnIndex() } });
    }

    pub fn vstore(b: *Builder, addr: Ref, reg: u8, bytes: u8) void {
        _ = b.emit(.{ .vstore = .{ .addr = addr, .reg = reg, .bytes = bytes, .insn = b.insnIndex() } });
    }

    pub fn simd(b: *Builder, insn: u32, a: Ref, aux: u8) Ref {
        return b.emit(.{ .simd = .{ .insn = insn, .a = a, .aux = aux } });
    }

    pub fn fence(b: *Builder) void {
        _ = b.emit(.fence);
    }

    fn insnIndex(b: *const Builder) u8 {
        return @intCast(b.insns);
    }
};

comptime {
    std.debug.assert(@sizeOf(Op) <= 16);
    std.debug.assert(max_block_ops <= std.math.maxInt(Ref));
}

test Builder {
    var storage: [max_insn_ops]Op = undefined;
    var b: Builder = .init(0x4000_0000, &storage);
    const x = b.get(.x(1));
    const y = b.imm(5);
    b.set(.x(0), b.bin(.add, x, y, .w));
    b.exit = .{ .jump = 0x4000_0004 };
    b.insns = 1;

    const block = b.block();
    try std.testing.expectEqual(4, block.ops.len);
    try std.testing.expectEqual(Op{ .add = .{ .a = 0, .b = 1, .width = .w } }, block.ops[2]);
    try std.testing.expect(!block.isSelfLoop());
}

test "Builder: a register or constant the block already has is not emitted again" {
    var storage: [2 * max_insn_ops]Op = undefined;
    var b: Builder = .init(0x4000_0000, &storage);
    const x1 = b.get(.x(1));
    const five = b.imm(5);
    const sum = b.bin(.add, x1, five, .x);
    b.set(.x(0), sum);
    // X1 again is the value read, X0 the value written, 5 the constant.
    try std.testing.expectEqual(x1, b.get(.x(1)));
    try std.testing.expectEqual(sum, b.get(.x(0)));
    try std.testing.expectEqual(five, b.imm(5));
    try std.testing.expectEqual(4, b.len);
    // After a write, a register is the value written.
    b.set(.x(1), five);
    try std.testing.expectEqual(five, b.get(.x(1)));
    // Other registers and constants are new ops.
    try std.testing.expectEqual(5, b.get(.x(2)));
    try std.testing.expectEqual(6, b.imm(6));
    try std.testing.expectEqual(Op{ .get = .x(2) }, b.ops[5]);

    // An instruction lowered another way after all: its ops go, and so does what the builder
    // knew (its writes may be among them).
    const mark = b.len;
    b.set(.x(3), b.imm(7));
    b.rewind(mark);
    try std.testing.expectEqual(mark, b.len);
    try std.testing.expectEqual(Op{ .get = .x(3) }, b.ops[b.get(.x(3))]);
    try std.testing.expectEqual(Op{ .get = .x(1) }, b.ops[b.get(.x(1))]);
    try std.testing.expectEqual(Op{ .imm = 5 }, b.ops[b.imm(5)]);
}
