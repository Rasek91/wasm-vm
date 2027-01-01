//! The system registers of the ARMv8.0-A EL0/EL1 set: their encodings, where they live, who
//! may access them, which bits are writable, and the constant ID registers that describe the
//! guest CPU.
//!
//! Most registers are plain storage in `State.regs`: the decoder (a64/lower_sys.zig) lowers
//! MRS/MSR of those to IR `get`/`set` when the access is allowed at the block's EL, so JIT code
//! keeps them in locals. Writes that change how later instructions execute (the translation
//! regime, interrupt masking, the stack pointer selection) end the block and go through
//! `write` in the engine instead.

const std = @import("std");
const state = @import("state.zig");
const State = state.State;
const Reg = state.Reg;
const exception = @import("exception.zig");
const timer = @import("../dev/timer.zig");

/// A system register encoding: op0:op1:CRn:CRm:op2, which is exactly bits 20:5 of MRS/MSR.
pub const Enc = u16;

pub fn enc(op0: u2, op1: u3, crn: u4, crm: u4, op2: u3) Enc {
    return @as(Enc, op0) << 14 | @as(Enc, op1) << 11 | @as(Enc, crn) << 7 | @as(Enc, crm) << 3 | op2;
}

pub fn encOf(insn: u32) Enc {
    return @truncate(insn >> 5);
}

/// Where a register's value comes from.
pub const Storage = union(enum) {
    reg: Reg,
    /// Reads as this value; writes (if allowed) are ignored.
    constant: u64,
    /// Depends on PSTATE or has side effects: `read` and `write` handle it.
    special,
};

/// Access from EL0.
pub const El0 = enum {
    /// UNDEFINED at EL0.
    none,
    rw,
    /// Reads only; writes are UNDEFINED.
    ro,
    /// Reads trap to EL1 (EC 0x18) unless SCTLR_EL1.UCT is set.
    uct,
    /// Reads and writes trap unless SCTLR_EL1.UMA is set.
    uma,
    /// The counter and timer registers: CNTKCTL_EL1 decides (dev/timer.zig `el0Allowed`), so
    /// the engine checks EL0 accesses.
    timer,
};

pub const Info = struct {
    storage: Storage,
    read: bool = true,
    write: bool = true,
    el0: El0 = .none,
    /// Writable bits. The others read as `res1`.
    mask: u64 = ~@as(u64, 0),
    res1: u64 = 0,
    /// Writes need the engine: they end the block (see the module comment).
    engine_write: bool = false,
};

// SCTLR_EL1 bits.
pub const sctlr_m = 1 << 0;
pub const sctlr_a = 1 << 1;
pub const sctlr_uma = 1 << 9;
pub const sctlr_dze = 1 << 14;
pub const sctlr_uct = 1 << 15;
pub const sctlr_wxn = 1 << 19;
pub const sctlr_uci = 1 << 26;
/// Exceptions to EL1 leave PSTATE.PAN as it is (0: they set it).
pub const sctlr_span = 1 << 23;
/// RES1 in ARMv8.1: bits 29, 28, 22, 20 and 11.
pub const sctlr_res1 = 0x3050_0800;
/// SPAN was RES1 in ARMv8.0: a guest that doesn't know of PAN leaves it set.
pub const sctlr_reset = sctlr_res1 | sctlr_span;
/// M, A, C, SA, SA0, CP15BEN, ITD, SED, UMA, I, DZE, UCT, nTWI, nTWE, WXN, SPAN, UCI. No big-endian.
const sctlr_mask = 0x048d_d3bf;

// TCR_EL1 fields.
pub const tcr_epd0 = 1 << 7;
pub const tcr_a1 = 1 << 22;
pub const tcr_epd1 = 1 << 23;
pub const tcr_as = 1 << 36;
pub const tcr_tbi0 = 1 << 37;
pub const tcr_tbi1 = 1 << 38;
/// E0PD0/E0PD1 (FEAT_E0PD): EL0 accesses to the lower/upper half fault (cpu/mmu.zig).
pub const tcr_e0pd0 = 1 << 55;
pub const tcr_e0pd1 = 1 << 56;
/// T0SZ, EPD0, IRGN0, ORGN0, SH0, TG0, T1SZ, A1, EPD1, IRGN1, ORGN1, SH1, TG1, IPS, AS, TBI0/1.
const tcr_mask = 0x77_ffff_ffbf | tcr_e0pd0 | tcr_e0pd1;

const spsr_mask = 0xf070_03df;

// The guest CPU, as the ID registers describe it: ARMv8.0-A, AArch64 only at EL0 and EL1 (no
// EL2/EL3), 4K granule only, 48-bit PA, 16-bit ASIDs, no PMU, two breakpoints and watchpoints
// (the debug registers read as zero and ignore writes). FP and AdvSIMD with the half-precision
// arithmetic (cpu/a64/simd.zig); of the later and optional instructions only those of
// `id_aa64isar0` and `id_aa64isar1`. A guest that boots reads these
// once, and may be resumed from a snapshot by another build: features may only be added
// (vm/snapshot.zig "Other builds").
/// Implementer 0 (software), architecture "see the ID registers", part 0x057.
pub const midr = 0x000f_0570;
/// EL0 and EL1 AArch64 only; FP and AdvSIMD with FP16 (1: `fphp asimdhp`); CSV2 and CSV3: no speculation
/// across contexts or past faults, so Linux needs no Spectre-v2 or Meltdown (KPTI) mitigation.
const id_aa64pfr0 = 0x1100_0000_0011_0011;
const id_aa64dfr0 = 0x0010_1006; // ARMv8 debug, no PMU, 2 BRPs, 2 WRPs, 1 context comparator
const id_aa64mmfr0 = 0x0f00_0025; // PARange 48 bits, 16-bit ASIDs, TGran4 only
/// AES with PMULL (2), SHA1 (1), SHA2 with SHA-512 (2), CRC32 (1), LSE atomics (2), RDM (1),
/// SHA3 (1), DP (1: SDOT and UDOT), FHM (1: FMLAL and FMLSL), TS (1: FlagM): cpu/a64/crypto.zig, cpu/crc32.zig,
/// cpu/atomic.zig, cpu/a64/simd.zig, cpu/a64/lower_int.zig. Linux's HWCAPs then show `aes pmull
/// sha1 sha2 crc32 atomics asimdrdm sha3 asimddp sha512 asimdfhm flagm`.
pub const id_aa64isar0 = 0x0011_1001_1021_2120;
/// DPB (1: DC CVAP), JSCVT (1: FJCVTZS), FCMA (1: FCMLA and FCADD), LRCPC (2: LDAPR, LDAPUR and
/// STLUR): `dcpop jscvt fcma lrcpc ilrcpc`.
pub const id_aa64isar1 = 0x0021_1001;
/// PAN (2: with AT S1E1RP and S1E1WP): else kernels with CONFIG_ARM64_SW_TTBR0_PAN switch TTBR0 on
/// every entry, exit and access to user memory instead (cpu/exception.zig `setPan`).
const id_aa64mmfr1 = 2 << 20;
/// E0PD: with KASLR, Linux then keeps the kernel's mappings global instead of turning on KPTI.
const id_aa64mmfr2 = 1 << 60;
/// I/D minimum line 64 bytes, PIPT I-cache, IDC and DIC (no maintenance needed for coherence).
pub const ctr = 0xb444_c004;
/// DC ZVA zeroes 64 bytes.
pub const dczid = 4;
pub const dc_zva_bytes = 64;
/// Separate L1 I- and D-caches, LoUIS = LoC = LoUU = 1.
const clidr = 0x0920_0003;
/// 32 KiB, 4 ways, 64-byte lines.
const ccsidr = 127 << 13 | 3 << 3 | 2;

/// The register at `e`, or null if it is not implemented (UNDEFINED).
pub fn info(e: Enc) ?Info {
    return switch (e) {
        enc(3, 0, 0, 0, 0) => .{ .storage = .{ .constant = midr }, .write = false },
        enc(3, 0, 0, 0, 5) => .{ .storage = .{ .reg = .mpidr_el1 }, .write = false },
        enc(3, 0, 0, 0, 6) => .{ .storage = .{ .constant = 0 }, .write = false }, // REVIDR
        enc(3, 0, 1, 0, 0) => .{ .storage = .{ .reg = .sctlr_el1 }, .mask = sctlr_mask, .res1 = sctlr_res1, .engine_write = true },
        enc(3, 0, 1, 0, 1) => .{ .storage = .{ .constant = 0 } }, // ACTLR: RAZ/WI
        enc(3, 0, 1, 0, 2) => .{ .storage = .{ .reg = .cpacr_el1 }, .mask = 0x1030_0000, .engine_write = true }, // FPEN, TTA
        enc(3, 0, 2, 0, 0) => .{ .storage = .{ .reg = .ttbr0_el1 }, .mask = ~@as(u64, 1), .engine_write = true },
        enc(3, 0, 2, 0, 1) => .{ .storage = .{ .reg = .ttbr1_el1 }, .mask = ~@as(u64, 1), .engine_write = true },
        enc(3, 0, 2, 0, 2) => .{ .storage = .{ .reg = .tcr_el1 }, .mask = tcr_mask, .engine_write = true },
        enc(3, 0, 4, 0, 0) => .{ .storage = .{ .reg = .spsr_el1 }, .mask = spsr_mask },
        enc(3, 0, 4, 0, 1) => .{ .storage = .{ .reg = .elr_el1 } },
        enc(3, 0, 4, 1, 0) => .{ .storage = .special }, // SP_EL0
        enc(3, 0, 4, 2, 0) => .{ .storage = .special, .engine_write = true }, // SPSel
        enc(3, 0, 4, 2, 2) => .{ .storage = .special, .write = false }, // CurrentEL
        enc(3, 0, 4, 2, 3) => .{ .storage = .special, .engine_write = true }, // PAN
        enc(3, 3, 4, 2, 0) => .{ .storage = .{ .reg = .nzcv }, .el0 = .rw, .mask = 0xf000_0000 },
        // Unmasking may make a pending interrupt deliverable, so writes end the block.
        enc(3, 3, 4, 2, 1) => .{ .storage = .{ .reg = .daif }, .el0 = .uma, .mask = state.daif_all, .engine_write = true },
        enc(3, 3, 4, 4, 0) => .{ .storage = .{ .reg = .fpcr }, .el0 = .rw, .mask = 0x07c8_0000 },
        enc(3, 3, 4, 4, 1) => .{ .storage = .{ .reg = .fpsr }, .el0 = .rw, .mask = 0xf800_009f },
        enc(3, 0, 5, 1, 0), enc(3, 0, 5, 1, 1) => .{ .storage = .{ .constant = 0 } }, // AFSR0/1
        enc(3, 0, 5, 2, 0) => .{ .storage = .{ .reg = .esr_el1 }, .mask = 0xffff_ffff },
        enc(3, 0, 6, 0, 0) => .{ .storage = .{ .reg = .far_el1 } },
        enc(3, 0, 7, 4, 0) => .{ .storage = .{ .reg = .par_el1 } },
        enc(3, 0, 10, 2, 0) => .{ .storage = .{ .reg = .mair_el1 } },
        enc(3, 0, 10, 3, 0) => .{ .storage = .{ .constant = 0 } }, // AMAIR
        enc(3, 0, 12, 0, 0) => .{ .storage = .{ .reg = .vbar_el1 }, .mask = ~@as(u64, 0x7ff) },
        enc(3, 0, 12, 1, 0) => .{ .storage = .special, .write = false }, // ISR_EL1
        enc(3, 0, 13, 0, 1) => .{ .storage = .{ .reg = .contextidr_el1 }, .mask = 0xffff_ffff },
        enc(3, 0, 13, 0, 4) => .{ .storage = .{ .reg = .tpidr_el1 } },
        enc(3, 3, 13, 0, 2) => .{ .storage = .{ .reg = .tpidr_el0 }, .el0 = .rw },
        enc(3, 3, 13, 0, 3) => .{ .storage = .{ .reg = .tpidrro_el0 }, .el0 = .ro },
        // The generic timer. CNTFRQ_EL0 is only writable at the highest EL, EL1 here; writes
        // are ignored (the frequency is fixed).
        timer.cntfrq => .{ .storage = .{ .constant = timer.frequency }, .el0 = .timer },
        timer.cntkctl => .{ .storage = .{ .reg = .cntkctl_el1 }, .mask = 0x3ff },
        timer.cntpct, timer.cntvct => .{ .storage = .special, .write = false, .el0 = .timer },
        timer.cntp_tval, timer.cntp_ctl, timer.cntp_cval, timer.cntv_tval, timer.cntv_ctl, timer.cntv_cval => .{ .storage = .special, .el0 = .timer, .engine_write = true },
        enc(3, 3, 0, 0, 1) => .{ .storage = .{ .constant = ctr }, .write = false, .el0 = .uct },
        enc(3, 3, 0, 0, 7) => .{ .storage = .{ .constant = dczid }, .write = false, .el0 = .ro },
        enc(3, 1, 0, 0, 0) => .{ .storage = .special, .write = false }, // CCSIDR
        enc(3, 1, 0, 0, 1) => .{ .storage = .{ .constant = clidr }, .write = false },
        enc(3, 1, 0, 0, 7) => .{ .storage = .{ .constant = 0 }, .write = false }, // AIDR
        enc(3, 2, 0, 0, 0) => .{ .storage = .{ .reg = .csselr_el1 }, .mask = 0xf },
        // Debug: no external debugger and no self-hosted debug events, so apart from MDSCR the
        // registers read as zero and ignore writes.
        enc(2, 0, 0, 2, 2) => .{ .storage = .{ .reg = .mdscr_el1 }, .mask = 0xffff_ffff },
        enc(2, 0, 1, 0, 4) => .{ .storage = .{ .constant = 0 }, .read = false }, // OSLAR
        enc(2, 0, 1, 1, 4) => .{ .storage = .{ .constant = 0b1000 }, .write = false }, // OSLSR: OS lock implemented, unlocked
        enc(2, 0, 1, 0, 0) => .{ .storage = .{ .constant = 0 }, .write = false }, // MDRAR
        enc(2, 0, 7, 14, 6) => .{ .storage = .{ .constant = 0 }, .write = false }, // DBGAUTHSTATUS
        enc(2, 3, 0, 1, 0) => .{ .storage = .{ .constant = 0 }, .write = false }, // MDCCSR_EL0
        enc(2, 0, 1, 3, 4), // OSDLR
        enc(2, 0, 1, 4, 4), // DBGPRCR
        enc(2, 0, 7, 8, 6), // DBGCLAIMSET
        enc(2, 0, 7, 9, 6), // DBGCLAIMCLR
        enc(2, 0, 0, 2, 0), // MDCCINT
        enc(2, 0, 0, 0, 2), // OSDTRRX
        enc(2, 0, 0, 3, 2), // OSDTRTX
        enc(2, 0, 0, 6, 2), // OSECCR
        // DBGBVR, DBGBCR, DBGWVR, DBGWCR 0 and 1.
        enc(2, 0, 0, 0, 4)...enc(2, 0, 0, 0, 7),
        enc(2, 0, 0, 1, 4)...enc(2, 0, 0, 1, 7),
        => .{ .storage = .{ .constant = 0 } },
        // The ID register space (op0 = 3, op1 = 0, CRn = 0, CRm = 1..7): unassigned ones read as
        // zero.
        enc(3, 0, 0, 1, 0)...enc(3, 0, 0, 7, 7) => .{ .storage = .{ .constant = idRegister(@truncate(e >> 3), @truncate(e)) }, .write = false },
        else => null,
    };
}

/// The ID register op0 = 3, op1 = 0, CRn = 0, `crm`, `op2`.
pub fn idRegister(crm: u4, op2: u3) u64 {
    return switch (crm) {
        4 => if (op2 == 0) id_aa64pfr0 else 0,
        5 => if (op2 == 0) id_aa64dfr0 else 0,
        6 => switch (op2) {
            0 => id_aa64isar0,
            1 => id_aa64isar1,
            else => 0,
        },
        7 => switch (op2) {
            0 => id_aa64mmfr0,
            1 => id_aa64mmfr1,
            2 => id_aa64mmfr2,
            else => 0,
        },
        else => 0, // AArch32 ID registers (no AArch32)
    };
}

pub const Error = error{
    /// UNDEFINED: the instruction takes an Unknown reason exception.
    Undefined,
    /// Trapped to EL1 by an SCTLR_EL1 control (EC 0x18).
    Trap,
};

/// Whether an MRS (`is_write` false) or MSR at `el` may access the register. `sctlr` is
/// SCTLR_EL1 (only its EL0 trap controls matter).
pub fn check(i: Info, is_write: bool, el: u8, sctlr: u64) Error!void {
    if (is_write and !i.write or !is_write and !i.read) return error.Undefined;
    if (el != 0) return;
    switch (i.el0) {
        .none => return error.Undefined,
        .rw => {},
        .ro => if (is_write) return error.Undefined,
        .uct => if (sctlr & sctlr_uct == 0) return error.Trap,
        .uma => if (sctlr & sctlr_uma == 0) return error.Trap,
        .timer => {},
    }
}

/// The value MRS reads. The access must have passed `check`.
pub fn read(s: *const State, e: Enc, i: Info) Error!u64 {
    return switch (i.storage) {
        .reg => |r| s.get(r),
        .constant => |v| v,
        .special => switch (e) {
            enc(3, 0, 4, 1, 0) => if (s.spsel == 0) error.Undefined else s.get(.sp_el0),
            enc(3, 0, 4, 2, 0) => s.spsel,
            enc(3, 0, 4, 2, 2) => @as(u64, s.el) << 2,
            enc(3, 0, 4, 2, 3) => @as(u64, s.pan) << 22,
            enc(3, 0, 12, 1, 0) => blk: {
                const lines = @atomicLoad(u32, &s.irq, .monotonic);
                break :blk @as(u64, lines & 1) << 7 | @as(u64, lines >> 1 & 1) << 6;
            },
            enc(3, 1, 0, 0, 0) => if (s.get(.csselr_el1) >> 1 == 0) ccsidr else 0,
            else => timer.read(s, e),
        },
    };
}

/// What a write changed, for the engine.
pub const Effect = enum {
    none,
    /// The translation regime changed (SCTLR, TCR, the table of TTBR1): drop the fast TLB.
    regime,
    /// TTBR0 or the ASID in TTBR1 changed: drop the lower half of the fast TLB.
    user_regime,
    /// A timer changed: update its interrupt line and the deadline.
    timer,
};

/// Performs MSR. The access must have passed `check`.
pub fn write(s: *State, e: Enc, i: Info, v: u64) Error!Effect {
    switch (i.storage) {
        .reg => |r| {
            const old = s.get(r);
            s.set(r, (v & i.mask) | i.res1);
            const new = s.get(r);
            if (old == new) return .none;
            return switch (r) {
                .sctlr_el1, .tcr_el1 => .regime,
                .ttbr0_el1 => .user_regime,
                .ttbr1_el1 => if ((old ^ new) & ~ttbr_asid == 0) .user_regime else .regime,
                else => .none,
            };
        },
        .constant => return .none,
        .special => switch (e) {
            enc(3, 0, 4, 1, 0) => {
                if (s.spsel == 0) return error.Undefined;
                s.set(.sp_el0, v);
            },
            enc(3, 0, 4, 2, 0) => exception.selectSp(s, @intCast(s.el), @intCast(v & 1)),
            enc(3, 0, 4, 2, 3) => exception.setPan(s, @truncate(v >> 22)),
            else => {
                timer.write(s, e, v);
                return .timer;
            },
        },
    }
    return .none;
}

/// Leaves only the bits that `write` lets into the registers of `s` (a snapshot's, which may hold
/// anything): the rest of the engine relies on that.
pub fn normalize(s: *State) void {
    for (0..std.math.maxInt(Enc) + 1) |e| {
        const i = info(@intCast(e)) orelse continue;
        if (i.write and i.storage == .reg) s.set(i.storage.reg, s.get(i.storage.reg) & i.mask | i.res1);
    }
}

/// The ASID field of TTBR0/TTBR1.
const ttbr_asid: u64 = 0xffff << 48;

/// The current ASID (from TTBR0 or TTBR1 by TCR_EL1.A1; 8 bits unless TCR_EL1.AS).
pub fn asid(s: *const State) u16 {
    const tcr = s.get(.tcr_el1);
    const ttbr = if (tcr & tcr_a1 != 0) s.get(.ttbr1_el1) else s.get(.ttbr0_el1);
    const a: u16 = @truncate((ttbr & ttbr_asid) >> 48);
    return if (tcr & tcr_as != 0) a else a & 0xff;
}

test enc {
    // mrs x0, sctlr_el1 = 0xd5381000; msr ttbr0_el1, x1 = 0xd5182001; mrs x2, tpidr_el0 = 0xd53bd042
    try std.testing.expectEqual(enc(3, 0, 1, 0, 0), encOf(0xd538_1000));
    try std.testing.expectEqual(enc(3, 0, 2, 0, 0), encOf(0xd518_2001));
    try std.testing.expectEqual(enc(3, 3, 13, 0, 2), encOf(0xd53b_d042));
    // mrs x0, id_aa64mmfr0_el1 = 0xd5380700; mrs x0, midr_el1 = 0xd5380000
    try std.testing.expectEqual(0x0f00_0025, info(encOf(0xd538_0700)).?.storage.constant);
    try std.testing.expectEqual(midr, info(encOf(0xd538_0000)).?.storage.constant);
    // mrs x0, id_aa64isar0_el1 = 0xd5380600: AES 2, SHA1 1, SHA2 2, CRC32 1, Atomic 2, RDM 1,
    // SHA3 1, DP 1, FHM 1, TS 1.
    try std.testing.expectEqual(0x0011_1001_1021_2120, info(encOf(0xd538_0600)).?.storage.constant);
    // mrs x0, id_aa64isar1_el1 = 0xd5380620: DPB 1, JSCVT 1, FCMA 1, LRCPC 2.
    try std.testing.expectEqual(0x0021_1001, info(encOf(0xd538_0620)).?.storage.constant);
    // An unassigned ID register reads as zero; an unknown register doesn't exist.
    try std.testing.expectEqual(0, info(enc(3, 0, 0, 3, 7)).?.storage.constant);
    try std.testing.expectEqual(null, info(enc(3, 4, 1, 0, 0))); // SCTLR_EL2
}

test "access checks and write masks" {
    var s: State = .{};
    const sctlr = info(enc(3, 0, 1, 0, 0)).?;
    try check(sctlr, true, 1, 0);
    try std.testing.expectEqual(Effect.regime, try write(&s, enc(3, 0, 1, 0, 0), sctlr, ~@as(u64, 0)));
    try std.testing.expectEqual(sctlr_mask | sctlr_res1, s.get(.sctlr_el1));
    try std.testing.expectEqual(Effect.none, try write(&s, enc(3, 0, 1, 0, 0), sctlr, ~@as(u64, 0)));
    // TTBR0, or only the ASID of TTBR1: the lower half; the table of TTBR1: everything.
    const ttbr0 = info(enc(3, 0, 2, 0, 0)).?;
    const ttbr1 = info(enc(3, 0, 2, 0, 1)).?;
    try std.testing.expectEqual(Effect.user_regime, try write(&s, enc(3, 0, 2, 0, 0), ttbr0, 0x4000_1000));
    try std.testing.expectEqual(Effect.regime, try write(&s, enc(3, 0, 2, 0, 1), ttbr1, 0x4000_2000));
    try std.testing.expectEqual(Effect.user_regime, try write(&s, enc(3, 0, 2, 0, 1), ttbr1, 0x4000_2000 | 7 << 48));
    try std.testing.expectEqual(Effect.none, try write(&s, enc(3, 0, 2, 0, 1), ttbr1, 0x4000_2000 | 7 << 48));

    s.el = 0;
    s.spsel = 0;
    try std.testing.expectError(error.Undefined, check(sctlr, false, 0, 0));
    const tpidrro = info(enc(3, 3, 13, 0, 3)).?;
    try check(tpidrro, false, 0, 0);
    try std.testing.expectError(error.Undefined, check(tpidrro, true, 0, 0));
    // CTR_EL0 and DAIF trap at EL0 unless SCTLR_EL1 allows them.
    const ctr_info = info(enc(3, 3, 0, 0, 1)).?;
    const daif = info(enc(3, 3, 4, 2, 1)).?;
    try std.testing.expectError(error.Trap, check(ctr_info, false, 0, sctlr_res1));
    try std.testing.expectError(error.Trap, check(daif, true, 0, sctlr_res1));
    try check(ctr_info, false, 0, sctlr_uct | sctlr_uma);
    try check(daif, true, 0, sctlr_uct | sctlr_uma);

    // CurrentEL, and ASIDs from TTBR0 or TTBR1.
    try std.testing.expectEqual(0, try read(&s, enc(3, 0, 4, 2, 2), info(enc(3, 0, 4, 2, 2)).?));
    s.set(.ttbr0_el1, 0x1234 << 48);
    s.set(.ttbr1_el1, 0x5678 << 48);
    try std.testing.expectEqual(0x34, asid(&s));
    s.set(.tcr_el1, tcr_as);
    try std.testing.expectEqual(0x1234, asid(&s));
    s.set(.tcr_el1, tcr_as | tcr_a1);
    try std.testing.expectEqual(0x5678, asid(&s));
}
