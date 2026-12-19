//! The IR interpreter: the reference backend and the oracle for differential tests of the JIT.

const std = @import("std");
const ir = @import("ir.zig");
const State = @import("../cpu/state.zig").State;
const machine = @import("../vm/machine.zig");
const exception = @import("../cpu/exception.zig");
const mmu = @import("../cpu/mmu.zig");
const lower_sys = @import("../cpu/a64/lower_sys.zig");
const smp = @import("../cpu/smp.zig");
const simd = @import("../cpu/a64/simd.zig");
const exclusive = @import("../cpu/exclusive.zig");
const atomic = @import("../cpu/atomic.zig");
const crc32 = @import("../cpu/crc32.zig");

/// Executes one block on the vCPU at `state.pc` (the block may have been translated at another
/// VA: ir.zig) and sets `state.pc` to its successor, or to the exception vector if an
/// instruction took an exception (the instructions before it have been executed, and
/// `state.insns`, which the caller advanced by the whole block, is corrected). On a stop,
/// `state.pc` is the PC of the instruction that stopped.
pub fn exec(block: *const ir.Block, m: *machine.Machine, cpu: machine.Vcpu) ?machine.Stop {
    const state = cpu.state;
    const v = &cpu.cache.values;
    const start = state.pc;
    // How far the block runs from where it was translated.
    const delta = start -% block.pc;
    // The ops by reference: copies of them cost a quarter of the time here.
    // (Each op's value slot alongside it: one bounds check for the block, not one per op.)
    for (block.ops, v[0..block.ops.len]) |*op, *value| {
        value.* = switch (op.*) {
            .imm => |*x| x.*,
            .pcrel => |*x| x.* +% delta,
            .get => |*r| state.get(r.*),
            .set => |*o| blk: {
                state.set(o.reg, v[o.v]);
                break :blk 0;
            },

            .add => |*o| trunc(o.width, v[o.a] +% v[o.b]),
            .sub => |*o| trunc(o.width, v[o.a] -% v[o.b]),
            .mul => |*o| trunc(o.width, v[o.a] *% v[o.b]),
            .@"and" => |*o| trunc(o.width, v[o.a] & v[o.b]),
            .@"or" => |*o| trunc(o.width, v[o.a] | v[o.b]),
            .xor => |*o| trunc(o.width, v[o.a] ^ v[o.b]),
            .shl => |*o| switch (o.width) {
                .x => v[o.a] << @truncate(v[o.b]),
                .w => @as(u32, @truncate(v[o.a])) << @truncate(v[o.b]),
            },
            .lshr => |*o| switch (o.width) {
                .x => v[o.a] >> @truncate(v[o.b]),
                .w => @as(u32, @truncate(v[o.a])) >> @truncate(v[o.b]),
            },
            .ashr => |*o| switch (o.width) {
                .x => @bitCast(@as(i64, @bitCast(v[o.a])) >> @truncate(v[o.b])),
                .w => @as(u32, @bitCast(@as(i32, @bitCast(@as(u32, @truncate(v[o.a])))) >> @truncate(v[o.b]))),
            },
            .ror => |*o| switch (o.width) {
                .x => std.math.rotr(u64, v[o.a], v[o.b] % 64),
                .w => std.math.rotr(u32, @truncate(v[o.a]), v[o.b] % 32),
            },
            .udiv => |*o| switch (o.width) {
                .x => udiv(u64, v[o.a], v[o.b]),
                .w => udiv(u32, @truncate(v[o.a]), @truncate(v[o.b])),
            },
            .sdiv => |*o| switch (o.width) {
                .x => sdiv(i64, v[o.a], v[o.b]),
                .w => sdiv(i32, v[o.a], v[o.b]),
            },
            .umulh => |*o| @truncate(@as(u128, v[o.a]) * v[o.b] >> 64),
            .smulh => |*o| @truncate(@as(u128, @bitCast(@as(i128, @as(i64, @bitCast(v[o.a]))) * @as(i64, @bitCast(v[o.b])))) >> 64),

            .not => |*o| trunc(o.width, ~v[o.a]),
            .clz => |*o| switch (o.width) {
                .x => @clz(v[o.a]),
                .w => @clz(@as(u32, @truncate(v[o.a]))),
            },
            .cls => |*o| switch (o.width) {
                .x => cls(i64, v[o.a]),
                .w => cls(i32, v[o.a]),
            },
            .rbit => |*o| switch (o.width) {
                .x => @bitReverse(v[o.a]),
                .w => @bitReverse(@as(u32, @truncate(v[o.a]))),
            },
            .rev => |*o| switch (o.width) {
                .x => @byteSwap(v[o.a]),
                .w => @byteSwap(@as(u32, @truncate(v[o.a]))),
            },
            .rev16 => |*o| trunc(o.width, (v[o.a] >> 8 & 0x00ff_00ff_00ff_00ff) | (v[o.a] << 8 & 0xff00_ff00_ff00_ff00)),
            .rev32 => |*o| std.math.rotr(u64, @byteSwap(v[o.a]), 32) & ones(o.width),
            .sext => |*o| trunc(o.width, signExtend(v[o.a], o.from)),
            .zext => |*o| trunc(o.width, v[o.a] & ones64(o.from.bits())),

            .adc => |*o| trunc(o.width, v[o.a] +% v[o.b] +% v[o.c]),
            .nzcv_adc => |*o| switch (o.width) {
                .x => addFlags(u64, v[o.a], v[o.b], @truncate(v[o.c])),
                .w => addFlags(u32, @truncate(v[o.a]), @truncate(v[o.b]), @truncate(v[o.c])),
            },
            .nzcv_logic => |*o| switch (o.width) {
                .x => nz(u64, v[o.a]),
                .w => nz(u32, @truncate(v[o.a])),
            },
            .cond => |*o| @intFromBool(holds(v[o.nzcv], o.cond)),
            .select => |*o| trunc(o.width, if (v[o.c] != 0) v[o.t] else v[o.f]),

            .load => |*o| blk: {
                const x = m.loadFast(cpu, v[o.addr], o.size, o.unpriv) orelse switch (m.load(cpu, v[o.addr], o.size, o.unpriv)) {
                    .ok => |x| x,
                    .fault => |f| return abort(block, state, start, o.insn, v[o.addr], f, .read),
                    .bus_error => |pa| return busError(block, state, start, o.insn, pa),
                };
                break :blk trunc(o.width, if (o.signed) signExtend(x, o.size) else x);
            },
            .store => |*o| blk: {
                if (!m.storeFast(cpu, v[o.addr], o.size, v[o.v], o.unpriv)) switch (m.store(cpu, v[o.addr], o.size, v[o.v], o.unpriv)) {
                    .ok => {},
                    .fault => |f| return abort(block, state, start, o.insn, v[o.addr], f, .write),
                    .bus_error => |pa| return busError(block, state, start, o.insn, pa),
                };
                break :blk 0;
            },
            .store_excl => |*o| switch (exclusive.storeOne(m, cpu, v[o.addr], v[o.mark], v[o.expected], v[o.v], o.size)) {
                .ok => |status| status,
                .fault => |f| return abort(block, state, start, o.insn, v[o.addr], f, .write),
                .bus_error => |pa| return busError(block, state, start, o.insn, pa),
            },
            .atomic => |*o| switch (atomic.rmw(m, cpu, v[o.addr], o.op, v[o.v], o.size)) {
                .ok => |old| old,
                .fault => |f| return abort(block, state, start, o.insn, v[o.addr], f, .write),
                .bus_error => |pa| return busError(block, state, start, o.insn, pa),
            },
            .cas => |*o| switch (atomic.cas(m, cpu, v[o.addr], v[o.expected], v[o.v], o.size)) {
                .ok => |old| old,
                .fault => |f| return abort(block, state, start, o.insn, v[o.addr], f, .write),
                .bus_error => |pa| return busError(block, state, start, o.insn, pa),
            },
            .crc32 => |*o| crc32.update(@truncate(v[o.a]), v[o.b], o.size, o.c),
            .vload => |*o| blk: {
                // Both halves of a 16-byte load before the register changes.
                var halves: [2]u64 = .{ 0, 0 };
                for (0..(o.bytes + 7) / 8) |h| {
                    const size: ir.Size = if (o.bytes >= 8) .b64 else @enumFromInt(std.math.log2_int(u8, o.bytes));
                    const va = v[o.addr] +% 8 * h;
                    halves[h] = switch (m.load(cpu, va, size, false)) {
                        .ok => |x| x,
                        .fault => |f| return abort(block, state, start, o.insn, va, f, .read),
                        .bus_error => |pa| return busError(block, state, start, o.insn, pa),
                    };
                }
                state.v[o.reg] = @as(u128, halves[1]) << 64 | halves[0];
                break :blk 0;
            },
            .vstore => |*o| blk: {
                const x = state.v[o.reg];
                for (0..(o.bytes + 7) / 8) |h| {
                    const size: ir.Size = if (o.bytes >= 8) .b64 else @enumFromInt(std.math.log2_int(u8, o.bytes));
                    const va = v[o.addr] +% 8 * h;
                    switch (m.store(cpu, va, size, @truncate(x >> @intCast(64 * h)), false)) {
                        .ok => {},
                        .fault => |f| return abort(block, state, start, o.insn, va, f, .write),
                        .bus_error => |pa| return busError(block, state, start, o.insn, pa),
                    }
                }
                break :blk 0;
            },
            .simd => |*o| simd.exec(state, o.insn, o.aux, v[o.a]),
            .fence => blk: {
                smp.fence();
                break :blk 0;
            },
        };
    }
    switch (block.exit) {
        .jump => |pc| state.pc = pc +% delta,
        .branch => |br| state.pc = (if (v[br.cond] != 0) br.nonzero else br.zero) +% delta,
        .indirect => |r| state.pc = v[r],
        .undefined => |pc| exception.takeSync(state, .unknown, 0, pc +% delta),
        .system => |sys| {
            state.pc = sys.pc +% delta;
            // (The instruction runs as it would on its own: vm/machine.zig `Bus.defer_devices`.)
            m.bus.defer_devices = false;
            return lower_sys.execute(m, cpu, sys.insn);
        },
    }
    return null;
}

/// Instruction `insn` of the block, which started at `start`, did not complete: neither it nor
/// the rest of the block counts. Returns its PC.
fn unwind(block: *const ir.Block, state: *State, start: u64, insn: u8) u64 {
    state.insns -= block.insns - insn;
    return start +% 4 * @as(u64, insn);
}

fn abort(block: *const ir.Block, state: *State, start: u64, insn: u8, va: u64, fault: mmu.Fault, kind: exception.AbortKind) ?machine.Stop {
    const pc = unwind(block, state, start, insn);
    exception.takeAbort(state, fault, va, kind, pc);
    return null;
}

fn busError(block: *const ir.Block, state: *State, start: u64, insn: u8, pa: u64) machine.Stop {
    state.pc = unwind(block, state, start, insn);
    return .{ .bus_error = .{ .pc = state.pc, .addr = pa } };
}

fn ones(width: ir.Width) u64 {
    return switch (width) {
        .x => std.math.maxInt(u64),
        .w => std.math.maxInt(u32),
    };
}

fn ones64(bits: u8) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

fn trunc(width: ir.Width, x: u64) u64 {
    return x & ones(width);
}

fn signExtend(x: u64, from: ir.Size) u64 {
    return switch (from) {
        .b8 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(x)))))),
        .b16 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(x)))))),
        .b32 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(x)))))),
        .b64 => x,
    };
}

fn udiv(comptime T: type, a: T, b: T) T {
    return if (b == 0) 0 else a / b;
}

fn sdiv(comptime T: type, a: u64, b: u64) std.meta.Int(.unsigned, @bitSizeOf(T)) {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const x: T = @bitCast(@as(U, @truncate(a)));
    const y: T = @bitCast(@as(U, @truncate(b)));
    if (y == 0) return 0;
    if (y == -1) return @bitCast(0 -% x);
    return @bitCast(@divTrunc(x, y));
}

fn cls(comptime T: type, a: u64) u64 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const x: T = @bitCast(@as(U, @truncate(a)));
    return @as(u64, @clz(@as(U, @bitCast(x ^ (x >> 1))))) - 1;
}

const n_bit = 1 << 31;
const z_bit = 1 << 30;
const c_bit = 1 << 29;
const v_bit = 1 << 28;

/// NZCV of AddWithCarry(a, b, carry).
fn addFlags(comptime T: type, a: T, b: T, carry: u1) u64 {
    const s1 = @addWithOverflow(a, b);
    const s2 = @addWithOverflow(s1[0], carry);
    const r = s2[0];
    const overflow = ((a ^ r) & (b ^ r)) >> (@bitSizeOf(T) - 1) != 0;
    return nz(T, r) | @as(u64, s1[1] | s2[1]) * c_bit | @as(u64, @intFromBool(overflow)) * v_bit;
}

fn nz(comptime T: type, r: T) u64 {
    return @as(u64, r >> (@bitSizeOf(T) - 1)) * n_bit | @as(u64, @intFromBool(r == 0)) * z_bit;
}

/// ConditionHolds() from the Arm ARM.
pub fn holds(nzcv: u64, cond: ir.Cond) bool {
    const n = nzcv & n_bit != 0;
    const z = nzcv & z_bit != 0;
    const c = nzcv & c_bit != 0;
    const v = nzcv & v_bit != 0;
    const c4 = @intFromEnum(cond);
    const r = switch (c4 >> 1) {
        0 => z,
        1 => c,
        2 => n,
        3 => v,
        4 => c and !z,
        5 => n == v,
        6 => !z and n == v,
        7 => true,
        else => unreachable,
    };
    return if (c4 & 1 == 1 and cond != .nv) !r else r;
}

test addFlags {
    const t = std.testing;
    try t.expectEqual(z_bit | c_bit, addFlags(u64, 1, std.math.maxInt(u64), 0));
    try t.expectEqual(n_bit | v_bit, addFlags(u64, std.math.maxInt(i64), 1, 0));
    try t.expectEqual(z_bit | c_bit | v_bit, addFlags(u32, 0x8000_0000, 0x8000_0000, 0));
    try t.expectEqual(z_bit | c_bit, addFlags(u32, 5, ~@as(u32, 5), 1)); // 5 - 5
    try t.expectEqual(n_bit, addFlags(u32, 4, ~@as(u32, 5), 1)); // 4 - 5
    try t.expectEqual(n_bit | v_bit, addFlags(u64, std.math.maxInt(i64), 0, 1));
    try t.expectEqual(n_bit | c_bit, addFlags(u64, std.math.maxInt(u64), 1 << 63, 1));
}

test holds {
    const t = std.testing;
    try t.expect(holds(z_bit, .eq) and !holds(z_bit, .ne));
    try t.expect(holds(c_bit, .hi) and !holds(c_bit | z_bit, .hi) and holds(c_bit | z_bit, .ls));
    try t.expect(holds(n_bit | v_bit, .ge) and holds(n_bit, .lt) and holds(0, .gt));
    try t.expect(!holds(z_bit, .gt) and holds(z_bit, .le));
    try t.expect(holds(0, .al) and holds(0, .nv));
}

test cls {
    try std.testing.expectEqual(63, cls(i64, 0));
    try std.testing.expectEqual(63, cls(i64, std.math.maxInt(u64)));
    try std.testing.expectEqual(0, cls(i64, 1 << 62));
    try std.testing.expectEqual(31, cls(i32, 0xffff_ffff_0000_0000));
    try std.testing.expectEqual(2, cls(i32, 0xe000_0000));
}
