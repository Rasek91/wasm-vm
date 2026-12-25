//! Bare-metal test of the top of the address space, with the MMU on: the last page is mapped, and
//! single instructions run at its last 4 bytes, where the PC of the next one, a return address or
//! the target of a branch wraps to 0:
//! - with page 0 unmapped, what follows is an instruction abort for address 0 (or the target);
//! - with code on page 0, a loop goes from the last page to the first and back;
//! - data accesses that go on from the last page to the first one abort for address 0.
//! Everything runs often enough for the JIT. It prints `wrap ok` or `wrap FAIL <case>...` on the
//! PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

/// The last page and the last instruction.
const top = 0xffff_ffff_ffff_f000;
const last = 0xffff_ffff_ffff_fffc;

var l1: rt.Table align(4096) = undefined;
var pool: [8]rt.Table align(4096) = undefined;
/// The code of the last page and of page 0 (written through these).
var top_page: [1024]u32 align(4096) = @splat(0);
var first_page: [1024]u32 align(4096) = @splat(0);

/// What the last exception brought.
const Seen = struct { count: u32 = 0, esr: u64 = 0, elr: u64 = 0, far: u64 = 0, x0: u64 = 0, x30: u64 = 0 };
var seen_: Seen = .{};
const seen: *volatile Seen = &seen_;

var case: u32 = 0;
var failures: u32 = 0;

const iterations = 100;
const translation_l2 = 0b000110;

export fn main() void {
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    // `kernelMap` has a block at 0 for the devices: only what this test uses of them.
    l1[0] = 0;
    space.map(0x0800_0000, 0x0800_0000, 2, rt.device | rt.uxn | rt.pxn);
    space.map(0x0900_0000, 0x0900_0000, 2, rt.device | rt.uxn | rt.pxn);
    space.map(top, @intFromPtr(&top_page), 3, rt.normal | rt.uxn);
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));

    // Page 0 is not mapped: the fetch after the last instruction aborts. `run` calls with Z set.
    abortsAt(0x9100_0400, 0); // add x0, x0, #1
    check(seen.x0 == 1);
    abortsAt(0x5400_0041, 0); // b.ne .+8
    abortsAt(0x5400_0040, 4); // b.eq .+8
    abortsAt(0xb500_0040, 0); // cbnz x0, .+8
    abortsAt(0xb400_0040, 4); // cbz x0, .+8
    abortsAt(0x3700_0040, 0); // tbnz x0, #0, .+8
    abortsAt(0x3600_0040, 4); // tbz x0, #0, .+8
    abortsAt(0x1400_0001, 0); // b .+4
    abortsAt(0x9400_0002, 4); // bl .+8
    check(seen.x30 == 0);
    abortsAt(0xd63f_0020, @intFromPtr(&target)); // blr x1 (to `target`, a BRK)
    check(seen.x30 == 0);
    abortsAt(0x1000_0020, 0); // adr x0, .+4
    check(seen.x0 == 0);
    abortsAt(0xd503_3fdf, 0); // isb
    abortsAt(0xd503_42df, 0); // msr daifset, #2
    abortsAt(0xd503_48ff, 0); // msr daifclr, #8
    abortsAt(0xd500_41bf, 0); // msr spsel, #1
    abortsAt(0xd518_d080, 0); // msr tpidr_el1, x0
    abortsAt(0xd538_d080, 0); // mrs x0, tpidr_el1
    abortsAt(0xd53b_e040, 0); // mrs x0, cntvct_el0
    abortsAt(0xd50b_7e21, 0); // dc civac, x1
    abortsAt(0xf940_0020, 0); // ldr x0, [x1]
    abortsAt(0xc800_7c22, 0); // stxr w0, x2, [x1] (fails: nothing marked)
    abortsAt(0xc820_0c22, 0); // stxp w0, x2, x3, [x1] (the same)
    check(seen.x0 == 1);
    abortsAt(0x4822_7c24, 0); // casp x2, x3, x4, x5, [x1]
    // SVC returns to the next instruction, HVC too if there is PSCI. A literal at 0 is not mapped.
    put(&top_page, 1023, 0xd400_00e1); // svc #7
    raises(rt.ec_svc, 7, 0, null);
    if (rt.cpuCount() > 1) {
        abortsAt(0xd400_0002, 0); // hvc #0 (PSCI has no function 0)
        check(@as(i64, @bitCast(seen.x0)) == -1);
    }
    put(&top_page, 1023, 0x5800_0020); // ldr x0, .+4
    raises(rt.ec_dabort, translation_l2, last, 0);

    // Data accesses across the end (of SIMD&FP registers too: CPACR_EL1.FPEN).
    rt.write("cpacr_el1", 3 << 20);
    rt.isb();
    data("ldp x2, x3, [x1]", top + 0xff8, false);
    data("ldr x2, [x1]", top + 0xffc, false);
    data("ldr q0, [x1]", top + 0xff8, false);
    data("ld1 {v0.16b, v1.16b}, [x1]", top + 0xff0, false);
    data("stp x2, x3, [x1]", top + 0xff8, true);
    data("str x2, [x1]", top + 0xffc, true);
    data("str q0, [x1]", top + 0xff8, true);
    data("st1 {v0.16b, v1.16b}, [x1]", top + 0xff0, true);

    // Code on page 0: the loop at 0 goes back to the last instruction, which is an addition, a
    // branch that isn't taken, or a call to 0x100.
    put(&first_page, 0, 0xf100_0421); // subs x1, x1, #1
    put(&first_page, 1, 0x54ff_ffc1); // b.ne .-8
    put(&first_page, 2, 0xd61f_0120); // br x9
    put(&first_page, 64, 0x9100_1400); // 0x100: add x0, x0, #5
    put(&first_page, 65, 0xd65f_03c0); // ret
    space.map(0, @intFromPtr(&first_page), 3, rt.normal | rt.read_only | rt.uxn);
    rt.dsb();
    loops(0x9100_0c00, 3); // add x0, x0, #3
    loops(0xb400_0041, 0); // cbz x1, .+8
    loops(0x9400_0041, 5); // bl .+0x104

    rt.print(if (failures == 0) "wrap ok\n" else "\n");
    rt.halt();
}

/// `insn` at the end, then an abort of the fetch at `next` (for BLR: `target`'s BRK).
fn abortsAt(insn: u32, next: u64) void {
    put(&top_page, 1023, insn);
    if (next == @intFromPtr(&target)) raises(rt.ec_brk, 1, next, null) else raises(rt.ec_iabort, translation_l2, next, next);
}

/// Every run of the last instruction ends with this exception.
fn raises(ec: u6, iss: u25, elr: u64, far: ?u64) void {
    var ok = true;
    for (0..iterations) |_| {
        const before = seen.count;
        _ = run(0);
        ok = ok and seen.count == before + 1 and same(ec, iss, elr, far);
    }
    check(ok);
}

fn same(ec: u6, iss: u25, elr: u64, far: ?u64) bool {
    return seen.esr == @as(u64, ec) << 26 | 1 << 25 | iss and seen.elr == elr and (far == null or seen.far == far.?);
}

/// The access at `addr`, which reaches page 0, aborts there.
fn data(comptime insn: []const u8, addr: u64, write: bool) void {
    var ok = true;
    for (0..iterations) |_| {
        const before = seen.count;
        var pc: u64 = undefined;
        asm volatile (".arch_extension simd\nadr x9, 1f\nadr %[pc], 2f\n2: " ++ insn ++ "\n1:"
            : [pc] "=&r" (pc),
            : [addr] "{x1}" (addr),
            : .{ .x2 = true, .x3 = true, .x9 = true, .v0 = true, .v1 = true, .memory = true });
        ok = ok and seen.count == before + 1 and same(rt.ec_dabort, translation_l2 | @as(u25, @intFromBool(write)) << 6, pc, 0);
    }
    check(ok);
}

/// The loop over both pages adds `k` to X0 per iteration.
fn loops(insn: u32, k: u64) void {
    put(&top_page, 1023, insn);
    const before = seen.count;
    var sum: u64 = 0;
    for (0..iterations) |_| sum += run(500);
    check(sum == iterations * 500 * k and seen.count == before);
}

/// Runs the last instruction with X0 = 0, X1 = `n` (0: the address of something to access, or of
/// `target`), X2 to X5 = 0 and Z set, until an exception or the code there returns to X9.
fn run(n: u64) u64 {
    const x1 = if (n != 0) n else if (top_page[1023] == 0xd63f_0020) @intFromPtr(&target) else @intFromPtr(&scratch);
    return asm volatile ("mov x10, x30\nadr x9, 1f\ncmp xzr, xzr\nbr %[at]\n1: mov x30, x10"
        : [x0] "={x0}" (-> u64),
        : [at] "{x8}" (@as(u64, last)),
          [in0] "{x0}" (@as(u64, 0)),
          [in1] "{x1}" (x1),
          [in2] "{x2}" (@as(u64, 0)),
          [in3] "{x3}" (@as(u64, 0)),
          [in4] "{x4}" (@as(u64, 0)),
          [in5] "{x5}" (@as(u64, 0)),
        : .{ .x1 = true, .x2 = true, .x3 = true, .x9 = true, .x10 = true, .nzcv = true, .memory = true });
}

var scratch: [2]u64 align(16) = .{ 0, 0 };

fn target() callconv(.naked) void {
    asm volatile ("brk #1");
}

fn put(page: *[1024]u32, at: usize, insn: u32) void {
    @as(*volatile u32, &page[at]).* = insn;
    asm volatile ("dsb ish\nic iallu\ndsb ish\nisb" ::: .{ .memory = true });
}

fn check(ok: bool) void {
    case += 1;
    if (ok) return;
    if (failures == 0) rt.print("wrap FAIL");
    failures += 1;
    const buf: [3]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 10)), '0' + @as(u8, @intCast(case % 10)) };
    rt.print(&buf);
}

/// Notes the exception and goes on at X9.
pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector != rt.sync_el1 or f.x[9] >> 24 != rt.ram_base >> 24) {
        rt.print("wrap FAIL exception ");
        rt.printHex(vector);
        rt.printHex(f.esr);
        rt.printHex(f.elr);
        rt.printHex(f.far);
        rt.print("\n");
        rt.halt();
    }
    seen.* = .{ .count = seen.count + 1, .esr = f.esr, .elr = f.elr, .far = f.far, .x0 = f.x[0], .x30 = f.x[30] };
    f.elr = f.x[9];
}
