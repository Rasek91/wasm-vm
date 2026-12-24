//! The ARM generic timer of one vCPU: its view of the system counter (CNTPCT_EL0, CNTVCT_EL0;
//! CNTVOFF is 0, so they are equal) and the EL1 physical and virtual timers (CNTP_*, CNTV_*),
//! whose outputs are level-sensitive PPIs at the GIC (vm/machine.zig `updateTimers`).
//!
//! Time: the counter runs at `frequency` and follows the host's clock, which JS passes in at
//! every run slice (`sync`). Between syncs it is extrapolated from the instructions the vCPU
//! completed, at a rate (ticks per instruction) measured over the previous slices. So while the
//! vCPU runs, the counter is a pure function of its state, which keeps check mode's reference
//! interpreter in step; it never goes backwards; and the instruction count at which a timer
//! fires is known in advance (`deadline`), so the run loop and JIT regions stop right there.
//! The extrapolation guesses: when the host held the worker up, the measured rate is too high
//! for the next slices and the counter gets ahead of the host's clock. It can't go back, so it
//! runs slower until the host's clock has caught up (`steer`); otherwise every such guess would
//! add up (and with SMP, vm/machine.zig `readCounter` takes every vCPU to the one furthest
//! ahead, so the guesses of all of them would add up).
//! Check mode doesn't follow the host's clock at all (`syncVirtual`), so its runs replay: there
//! the counter is a function of the instruction count alone (and of the WFIs that skipped ahead),
//! not of where the run slices ended.
//!
//! The registers live in `State.timer`: every vCPU has its own timers. MRS and MSR of them go
//! through the engine (`Exit.system`, cpu/sysreg.zig), which calls `read`, `write` and then
//! updates the interrupt lines.

const std = @import("std");
const State = @import("../cpu/state.zig").State;
const sysreg = @import("../cpu/sysreg.zig");
const snapshot = @import("../vm/snapshot.zig");

/// Counter ticks per second (62.5 MHz, a 16 ns tick, as on QEMU's virt board).
pub const frequency = 62_500_000;

/// The timers' interrupt IDs at the GIC (PPIs): EL1 physical (non-secure) and virtual.
pub const ppi_phys = 30;
pub const ppi_virt = 27;

pub const Which = enum(u1) { phys, virt };

// CNTx_CTL_EL0 bits.
pub const ctl_enable = 1 << 0;
pub const ctl_imask = 1 << 1;
pub const ctl_istatus = 1 << 2;

// CNTKCTL_EL1: which counter and timer registers EL0 may access.
const kctl_el0pcten = 1 << 0;
const kctl_el0vcten = 1 << 1;
const kctl_el0vten = 1 << 8;
const kctl_el0pten = 1 << 9;

/// The extrapolation rate is ticks per instruction as a 32.32 fixed-point number. It starts at
/// 100 MIPS and stays between 10 GIPS and 1 MIPS.
const one = 1 << 32;
const initial_rate = frequency * one / 100_000_000;
const min_rate = frequency * one / 10_000_000_000;
const max_rate = frequency * one / 1_000_000;
/// A timer or an alarm at this counter value (1169 years) or later never fires. Check mode's counter
/// skips ahead to the next one (`syncVirtual`), so it stays far from its end.
pub const never = 1 << 61;
/// A slice must run this many instructions to measure the rate.
const min_measure_insns = 10_000;

pub const Timer = extern struct {
    /// The counter was `base` when the vCPU had completed `base_insns` instructions.
    base: u64 = 0,
    base_insns: u64 = 0,
    /// Ticks per instruction from `base` on: `speed`, or slower while the counter is ahead of
    /// the host's clock (`steer`).
    rate: u64 = initial_rate,
    /// The vCPU's speed as measured against the host's clock (ticks per instruction).
    speed: u64 = initial_rate,
    /// The host time (in ticks) and the instruction count of the last `sync`.
    host: u64 = 0,
    host_insns: u64 = 0,
    synced: u8 = 0,
    /// The vCPU waited for an interrupt since the last sync, so that interval doesn't measure
    /// the rate.
    idled: u8 = 0,
    _pad: [6]u8 = @splat(0),
    /// CNTP_* and CNTV_*, by `Which`.
    ctl: [2]u64 = @splat(0),
    cval: [2]u64 = @splat(0),
    /// The instruction count at which the next enabled, unmasked timer fires (maxInt: none).
    /// Kept current by the engine after every change.
    deadline: u64 = std.math.maxInt(u64),
};

/// The counter value now.
pub fn count(s: *const State) u64 {
    const t = &s.timer;
    return t.base +% ticks(s.insns -% t.base_insns, t.rate);
}

fn ticks(insns: u64, rate: u64) u64 {
    return @truncate(@as(u128, insns) * rate >> 32);
}

/// Whether the timer of `s` is one a vCPU can have (a snapshot's, vm/snapshot.zig): rates in their
/// range, a counter far from its end, no bits in the controls that a guest can't set.
pub fn valid(s: *const State) bool {
    const t = &s.timer;
    for ([_]u64{ t.rate, t.speed }) |r| if (r < min_rate or r > max_rate) return false;
    if (t.base_insns > s.insns or t.base +| (@as(u128, s.insns - t.base_insns) * t.rate >> 32) >= snapshot.max_count) return false;
    for (t.ctl) |c| if (c & ~@as(u64, ctl_enable | ctl_imask) != 0) return false;
    return true;
}

/// Brings the counter up to the host time `now` (in ticks; the host clock may start anywhere),
/// measures the vCPU's speed and sets the rate until the next sync. The engine then updates the
/// timers (the deadline moves).
pub fn sync(s: *State, now: u64) void {
    const t = &s.timer;
    const current = count(s);
    const insns = s.insns -% t.host_insns;
    if (t.synced != 0 and t.idled == 0) {
        const elapsed = now -% t.host;
        if (insns >= min_measure_insns and now > t.host) {
            // At most twice the speed so far: the host holding the worker up for a while
            // isn't the vCPU getting slower (`steer` takes care of the counter's lead if the
            // speed was wrong after all).
            const measured: u64 = @intCast(@min(@as(u128, elapsed) * one / insns, 2 * @as(u128, t.speed), max_rate));
            t.speed = std.math.clamp((3 * t.speed + measured) / 4, min_rate, max_rate);
        }
    }
    t.rate = steer(t.speed, current -| now, @max(insns, min_measure_insns));
    t.base = @max(now, current);
    t.base_insns = s.insns;
    t.host = now;
    t.host_insns = s.insns;
    t.synced = 1;
    t.idled = 0;
}

/// The rate for the next interval, when the counter is `lead` ticks ahead of the host's clock:
/// over `horizon` instructions (as many as in the last interval) it gains `lead` ticks fewer
/// than at `speed`, so it meets the host's clock again by then, but it runs at least at a
/// quarter of `speed` (a larger lead takes several intervals).
fn steer(speed: u64, lead: u64, horizon: u64) u64 {
    if (lead == 0) return speed;
    const slower = @as(u128, lead) * one / horizon;
    const rate = if (slower < speed) speed - @as(u64, @intCast(slower)) else 0;
    return @max(rate, speed / 4, min_rate);
}

/// Moves the counter forward to `to` (vm/machine.zig `readCounter`: another vCPU has read
/// `to` already). The rate measurement goes on from the last sync.
pub fn advance(s: *State, to: u64) void {
    const t = &s.timer;
    std.debug.assert(to >= count(s));
    t.base = to;
    t.base_insns = s.insns;
}

/// Check mode's clock (vm/check.zig), instead of `sync`: the counter follows the instruction
/// count alone, at the rate it has (the initial one after a reset), and after a WFI it skips
/// ahead to the next timer, as if the vCPU had slept until then. The base stays where it was
/// (only a WFI moves it, by whole ticks), so the counter is the same function of the
/// instruction count however the run was cut into slices: no rounding at the slices' ends,
/// which depend on the JIT. So the counter, and with it every timer interrupt, is a function of
/// the instructions run, whatever the host's clock does, and a check run replays exactly.
/// `other`: the ticks to something else the vCPU waits for (the RTC's alarm), if any: it skips
/// to whichever comes first.
pub fn syncVirtual(s: *State, other: ?u64) void {
    const t = &s.timer;
    if (t.idled != 0) {
        const next = ticksToNext(s);
        t.base +%= if (next) |n| (if (other) |o| @min(n, o) else n) else other orelse 0;
    }
    t.host = count(s);
    t.host_insns = s.insns;
    t.synced = 1;
    t.idled = 0;
}

/// The vCPU starts waiting for an interrupt (WFI): its time until the next sync isn't spent
/// running instructions.
pub fn markIdle(s: *State) void {
    s.timer.idled = 1;
}

/// Whether the timer's condition holds (CNTx_CTL.ISTATUS).
fn fired(s: *const State, w: Which, now: u64) bool {
    const t = &s.timer;
    return t.ctl[@intFromEnum(w)] & ctl_enable != 0 and now >= t.cval[@intFromEnum(w)];
}

/// The timer's interrupt output: its condition holds and it is not masked.
pub fn level(s: *const State, w: Which) bool {
    return fired(s, w, count(s)) and s.timer.ctl[@intFromEnum(w)] & ctl_imask == 0;
}

/// Ticks until the next enabled, unmasked timer fires; null if none will (or one already has).
pub fn ticksToNext(s: *const State) ?u64 {
    const now = count(s);
    var next: ?u64 = null;
    for ([_]Which{ .phys, .virt }) |w| {
        const i = @intFromEnum(w);
        if (s.timer.ctl[i] & (ctl_enable | ctl_imask) != ctl_enable or fired(s, w, now) or s.timer.cval[i] >= never) continue;
        const d = s.timer.cval[i] - now;
        next = if (next) |n| @min(n, d) else d;
    }
    return next;
}

/// The instruction count at which the next timer fires (see `Timer.deadline`): the first one at
/// which the counter has reached its CVAL. A function of the timers and the counter's base, not
/// of the instruction count it is computed at.
pub fn deadline(s: *const State) u64 {
    const d = ticksToNext(s) orelse return std.math.maxInt(u64);
    const t = &s.timer;
    // `count` is base + floor((insns - base_insns) * rate / 2^32): rounded up, so the counter
    // has reached base + (count - base) + d there.
    const target = @as(u128, count(s) - t.base) + d;
    const insns = std.math.divCeil(u128, target << 32, t.rate) catch unreachable;
    return std.math.add(u64, t.base_insns, std.math.cast(u64, insns) orelse return std.math.maxInt(u64)) catch
        std.math.maxInt(u64);
}

// The registers (cpu/sysreg.zig lists them).
pub const cntfrq = sysreg.enc(3, 3, 14, 0, 0);
pub const cntpct = sysreg.enc(3, 3, 14, 0, 1);
pub const cntvct = sysreg.enc(3, 3, 14, 0, 2);
pub const cntkctl = sysreg.enc(3, 0, 14, 1, 0);
pub const cntp_tval = sysreg.enc(3, 3, 14, 2, 0);
pub const cntp_ctl = sysreg.enc(3, 3, 14, 2, 1);
pub const cntp_cval = sysreg.enc(3, 3, 14, 2, 2);
pub const cntv_tval = sysreg.enc(3, 3, 14, 3, 0);
pub const cntv_ctl = sysreg.enc(3, 3, 14, 3, 1);
pub const cntv_cval = sysreg.enc(3, 3, 14, 3, 2);

/// Whether EL0 may access the register, by CNTKCTL_EL1 (otherwise the access traps to EL1).
pub fn el0Allowed(s: *const State, e: sysreg.Enc) bool {
    const kctl = s.get(.cntkctl_el1);
    const bits: u64 = switch (e) {
        cntfrq => kctl_el0pcten | kctl_el0vcten,
        cntpct => kctl_el0pcten,
        cntvct => kctl_el0vcten,
        cntp_tval, cntp_ctl, cntp_cval => kctl_el0pten,
        cntv_tval, cntv_ctl, cntv_cval => kctl_el0vten,
        else => return true,
    };
    return kctl & bits != 0;
}

fn which(e: sysreg.Enc) Which {
    return if (e >> 3 & 0xf == 2) .phys else .virt;
}

/// MRS of a counter or timer register other than CNTFRQ and CNTKCTL.
pub fn read(s: *const State, e: sysreg.Enc) u64 {
    const now = count(s);
    const t = &s.timer;
    const i = @intFromEnum(which(e));
    return switch (e) {
        cntpct, cntvct => now,
        cntp_ctl, cntv_ctl => t.ctl[i] | if (fired(s, which(e), now)) @as(u64, ctl_istatus) else 0,
        cntp_cval, cntv_cval => t.cval[i],
        // TimerValue is CVAL - counter, as a 32-bit signed value (bits 63:32 are RES0).
        cntp_tval, cntv_tval => @as(u32, @truncate(t.cval[i] -% now)),
        else => unreachable,
    };
}

/// MSR of a timer register. The caller updates the interrupt lines and the deadline.
pub fn write(s: *State, e: sysreg.Enc, v: u64) void {
    const i = @intFromEnum(which(e));
    const t = &s.timer;
    switch (e) {
        cntp_ctl, cntv_ctl => t.ctl[i] = v & (ctl_enable | ctl_imask),
        cntp_cval, cntv_cval => t.cval[i] = v,
        cntp_tval, cntv_tval => t.cval[i] = count(s) +% @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))))),
        else => unreachable,
    }
}

test "the counter extrapolates between syncs and never goes backwards" {
    var s: State = .{};
    sync(&s, 1000);
    try std.testing.expectEqual(1000, count(&s));
    // 100 MIPS at 62.5 MHz: 0.625 ticks per instruction.
    s.insns = 1_000_000;
    try std.testing.expectEqual(1000 + 625_000, count(&s));
    // The host says less time passed: the counter keeps its value, and the speed drops toward
    // the measured 0.1 ticks per instruction. The counter is ahead of the host's clock, by more
    // than it would gain in an interval like the last: it runs at a quarter of the speed.
    sync(&s, 1000 + 100_000);
    try std.testing.expectEqual(1000 + 625_000, count(&s));
    const speed = s.timer.speed;
    try std.testing.expect(speed < initial_rate);
    try std.testing.expectEqual(speed / 4, s.timer.rate);
    // More time passed: the counter jumps to the host's time, at the speed again.
    sync(&s, 10_000_000);
    try std.testing.expectEqual(10_000_000, count(&s));
    try std.testing.expectEqual(speed, s.timer.speed); // no instructions ran: no measurement
    try std.testing.expectEqual(speed, s.timer.rate);
    // An idle interval doesn't count either.
    s.insns += 20_000;
    markIdle(&s);
    sync(&s, 20_000_000);
    try std.testing.expectEqual(speed, s.timer.speed);
    try std.testing.expectEqual(20_000_000, count(&s));
}

test "a counter ahead of the host's clock slows down until the clock catches up" {
    var s: State = .{};
    sync(&s, 0);
    // 100_000 instructions at the initial 0.625 ticks per instruction, while the host's clock
    // moved 50_000 ticks: 12_500 ahead.
    s.insns = 100_000;
    sync(&s, 50_000);
    try std.testing.expectEqual(62_500, count(&s));
    // The measured 0.5 moves the speed to 0.59375; the next 100_000 instructions gain 12_500
    // ticks fewer than that: 0.46875 per instruction.
    try std.testing.expectEqual(one * 59_375 / 100_000, s.timer.speed);
    try std.testing.expectEqual(one * 46_875 / 100_000, s.timer.rate);
    // The vCPU goes on at 0.5 ticks per instruction: the lead shrinks every interval, and the
    // counter never goes backwards.
    var last = count(&s);
    var lead: u64 = 12_500;
    for (2..20) |i| {
        s.insns = i * 100_000;
        const now = i * 50_000;
        try std.testing.expect(count(&s) >= last);
        const ahead = count(&s) -| now;
        try std.testing.expect(ahead < lead or ahead == 0);
        lead = ahead;
        sync(&s, now);
        last = count(&s);
    }
    try std.testing.expect(lead < 100);
}

test "after the host held the worker up, the counter doesn't stay ahead of its clock" {
    // 100 MIPS (0.625 ticks per instruction) in slices of 100_000 instructions, reading the
    // counter halfway; in one slice the host holds the worker up for 16 ms. That slice measures
    // the vCPU as slow, the next ones run ahead of the host's clock, and the counter can't go
    // back: it slows down until the clock catches up.
    var s: State = .{};
    var now: u64 = 0;
    var last: u64 = 0;
    for (0..1000) |i| {
        sync(&s, now);
        s.insns += 50_000;
        try std.testing.expect(count(&s) >= last);
        last = count(&s);
        s.insns += 50_000;
        now += 62_500 + if (i == 100) @as(u64, 1_000_000) else 0;
    }
    sync(&s, now);
    // Within 1000 ticks (16 us); it would stay 1_000_000 ahead otherwise.
    try std.testing.expect(count(&s) <= now + 1000);
}

test "a timer near the counter's end never fires, and the virtual counter doesn't skip there" {
    for ([_]u64{ std.math.maxInt(u64), std.math.maxInt(u64) - 15, std.math.maxInt(u64) - 4095, never }) |cval| {
        var s: State = .{};
        s.insns = 1_000_000;
        write(&s, cntv_cval, cval);
        write(&s, cntv_ctl, ctl_enable);
        try std.testing.expectEqual(null, ticksToNext(&s));
        try std.testing.expectEqual(std.math.maxInt(u64), deadline(&s));
        markIdle(&s);
        syncVirtual(&s, null);
        try std.testing.expectEqual(625_000, count(&s));
        try std.testing.expect(!level(&s, .virt));
        try std.testing.expectEqual(cval, read(&s, cntv_cval));
        // One before that is reached, and the counter goes on from there.
        write(&s, cntp_cval, never - 1);
        write(&s, cntp_ctl, ctl_enable);
        markIdle(&s);
        syncVirtual(&s, null);
        try std.testing.expectEqual(never - 1, count(&s));
        try std.testing.expect(level(&s, .phys));
        s.insns += 1_000_000_000;
        markIdle(&s);
        syncVirtual(&s, null);
        try std.testing.expect(count(&s) > never and valid(&s));
        try std.testing.expectEqual(std.math.maxInt(u64), deadline(&s));
    }
}

test "the virtual counter follows the instructions and skips WFI to the next timer" {
    var s: State = .{};
    syncVirtual(&s, null);
    try std.testing.expectEqual(0, count(&s));
    s.insns = 1_000_000;
    syncVirtual(&s, null);
    try std.testing.expectEqual(625_000, count(&s));
    try std.testing.expectEqual(initial_rate, s.timer.rate);
    // A WFI with CNTV due in 1000 ticks: the next sync jumps there, once.
    write(&s, cntv_tval, 1000);
    write(&s, cntv_ctl, ctl_enable);
    markIdle(&s);
    syncVirtual(&s, null);
    try std.testing.expectEqual(626_000, count(&s));
    try std.testing.expect(level(&s, .virt));
    syncVirtual(&s, null);
    try std.testing.expectEqual(626_000, count(&s));
    // Without an armed timer, a WFI doesn't move the counter.
    write(&s, cntv_ctl, 0);
    markIdle(&s);
    syncVirtual(&s, null);
    try std.testing.expectEqual(626_000, count(&s));
}

test "timer registers, conditions and deadlines" {
    var s: State = .{};
    sync(&s, 5000);
    // Nothing enabled.
    try std.testing.expectEqual(std.math.maxInt(u64), deadline(&s));
    try std.testing.expectEqual(null, ticksToNext(&s));

    // CNTV fires 625 ticks from now: 1000 instructions at the initial rate.
    write(&s, cntv_tval, 625);
    write(&s, cntv_ctl, ctl_enable | ctl_istatus);
    try std.testing.expectEqual(5625, read(&s, cntv_cval));
    try std.testing.expectEqual(ctl_enable, read(&s, cntv_ctl));
    try std.testing.expectEqual(625, read(&s, cntv_tval));
    try std.testing.expectEqual(1000, deadline(&s));
    try std.testing.expectEqual(625, ticksToNext(&s));
    s.insns = 999;
    try std.testing.expect(!level(&s, .virt));
    s.insns = 1000;
    try std.testing.expect(level(&s, .virt));
    try std.testing.expectEqual(ctl_enable | ctl_istatus, read(&s, cntv_ctl));
    // TVAL counts below zero as a 32-bit value; masking keeps ISTATUS but drops the output.
    s.insns = 1016;
    try std.testing.expectEqual(0xffff_fff6, read(&s, cntv_tval));
    write(&s, cntv_ctl, ctl_enable | ctl_imask);
    try std.testing.expect(!level(&s, .virt));
    try std.testing.expectEqual(ctl_enable | ctl_imask | ctl_istatus, read(&s, cntv_ctl));
    try std.testing.expectEqual(std.math.maxInt(u64), deadline(&s));

    // CNTP with an absolute compare value, and a negative TVAL (already fired).
    write(&s, cntp_cval, count(&s) + 6250);
    write(&s, cntp_ctl, ctl_enable);
    try std.testing.expectEqual(1016 + 10_000, deadline(&s));
    write(&s, cntp_tval, 0xffff_ffff);
    try std.testing.expect(level(&s, .phys));
    try std.testing.expectEqual(count(&s) - 1, read(&s, cntp_cval));
}

test el0Allowed {
    var s: State = .{};
    try std.testing.expect(!el0Allowed(&s, cntvct));
    try std.testing.expect(!el0Allowed(&s, cntfrq));
    s.set(.cntkctl_el1, kctl_el0vcten);
    try std.testing.expect(el0Allowed(&s, cntvct) and el0Allowed(&s, cntfrq));
    try std.testing.expect(!el0Allowed(&s, cntpct) and !el0Allowed(&s, cntv_ctl) and !el0Allowed(&s, cntp_cval));
    s.set(.cntkctl_el1, kctl_el0pten);
    try std.testing.expect(el0Allowed(&s, cntp_tval) and !el0Allowed(&s, cntv_tval));
}
