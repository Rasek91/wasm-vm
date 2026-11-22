//! Architectural state of one vCPU.
//!
//! Nothing in the engine keeps CPU state in globals: every function gets the `State` it works on,
//! so each vCPU worker can run its own `State` on the shared memory.

const std = @import("std");

/// Registers as the IR names them. X0–X30 come first, so `regs[n]` is Xn.
pub const Reg = enum(u8) {
    sp = 31,
    /// The condition flags in their PSTATE position: N = bit 31, Z = 30, C = 29, V = 28.
    nzcv = 32,
    _,

    pub const count = 33;

    /// General-purpose register Xn (n < 31; register number 31 means XZR or SP, which the
    /// decoder resolves per encoding).
    pub fn x(n: u5) Reg {
        std.debug.assert(n < 31);
        return @enumFromInt(n);
    }
};

/// JIT code reads and writes the fields at fixed offsets (jit/emit.zig), so the layout is part of
/// the JIT ABI.
pub const State = extern struct {
    regs: [Reg.count]u64 = @splat(0),
    pc: u64 = 0,
    /// Not architectural: the guest instructions this vCPU has executed. It lives here so JIT
    /// code can count without calling back into the engine.
    insns: u64 = 0,

    pub fn get(s: *const State, r: Reg) u64 {
        return s.regs[@intFromEnum(r)];
    }

    pub fn set(s: *State, r: Reg, v: u64) void {
        s.regs[@intFromEnum(r)] = v;
    }
};

/// vCPU states are placed this far apart: the stage 1 spike measured a 30% slowdown with
/// 8 KiB, which went away with 16 KiB.
pub const stride = 16 << 10;

/// One vCPU's state padded to `stride`. Use arrays of these, aligned to `stride`.
pub const Slot = extern union {
    state: State,
    padding: [stride]u8,
};

comptime {
    std.debug.assert(@sizeOf(Slot) == stride);
}
