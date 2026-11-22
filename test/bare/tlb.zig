//! Bare-metal TLB test: two address spaces (ASIDs 1 and 2) map the same VAs to different code
//! and data pages, next to the global kernel mappings they share. The kernel switches between
//! them without TLB maintenance, remaps pages followed by TLBI VAE1, VALE1, ASIDE1, VAAE1 and
//! VMALLE1, and rewrites code through another mapping of its page, each in loops long enough
//! for the JIT to compile them. It prints `tlb ok` or `tlb FAIL <case>...` on the PL011 and
//! spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: [2]rt.Table align(4096) = undefined;
var pool: [2][4]rt.Table align(4096) = undefined;
/// Functions returning 1, 2, 3 and 4.
var code: [4][4096]u8 align(4096) = undefined;
/// Pages starting with 11, 22 and 33.
var data: [3][4096]u8 align(4096) = undefined;
var failures: u32 = 0;
var case: u32 = 0;

const code_va = 0x8000_0000;
const data_va = 0x8000_1000;
const a = 0;
const b = 1;
const rounds = 300;

export fn main() void {
    for (&code, 1..) |*page, n| {
        std.mem.writeInt(u32, page[0..4], 0x5280_0000 | @as(u32, @intCast(n)) << 5, .little); // mov w0, #n
        std.mem.writeInt(u32, page[4..8], 0xd65f_03c0, .little); // ret
    }
    for (&data, 1..) |*page, n| std.mem.writeInt(u64, page[0..8], 11 * n, .little);

    var spaces: [2]rt.Space = .{ .init(&l1[a], &pool[a]), .init(&l1[b], &pool[b]) };
    rt.kernelMap(&spaces[a]);
    // B shares the kernel's tables (the PL011 block and the image).
    l1[b][0] = l1[a][0];
    l1[b][1] = l1[a][1];
    mapCode(&spaces[a], 0);
    mapData(&spaces[a], 0);
    mapCode(&spaces[b], 2);
    mapData(&spaces[b], 1);
    rt.enableMmu(ttbr(a), 0);

    // Switching ASIDs needs no TLBI: the same VAs give A's or B's pages.
    check(alternate() == rounds * (1 + 11 + 3 + 22));
    check(run(a) == rounds * (1 + 11));

    // TLBI VAE1 for A's ASID: A sees its new pages, B keeps its own.
    mapCode(&spaces[a], 1);
    mapData(&spaces[a], 2);
    rt.tlbi("vae1", rt.tlbiArg(code_va, asid(a)));
    rt.tlbi("vale1", rt.tlbiArg(data_va, asid(a)));
    check(run(a) == rounds * (2 + 33));
    check(run(b) == rounds * (3 + 22));
    check(alternate() == rounds * (2 + 33 + 3 + 22));

    // TLBI ASIDE1.
    mapCode(&spaces[b], 3);
    rt.tlbi("aside1", rt.tlbiArg(0, asid(b)));
    check(run(b) == rounds * (4 + 22));

    // TLBI VAAE1: any ASID.
    mapCode(&spaces[a], 0);
    mapCode(&spaces[b], 2);
    rt.tlbi("vaae1", rt.tlbiArg(code_va, 0));
    check(alternate() == rounds * (1 + 33 + 3 + 22));

    // TLBI VMALLE1.
    mapData(&spaces[a], 0);
    mapData(&spaces[b], 2);
    rt.tlbiAll();
    check(alternate() == rounds * (1 + 11 + 3 + 33));

    // New code through the kernel's mapping of A's code page: `mov w0, #7`.
    std.mem.writeInt(u32, code[0][0..4], 0x5280_0000 | 7 << 5, .little);
    asm volatile (
        \\ dc cvau, %[p]
        \\ dsb ish
        \\ ic ivau, %[v]
        \\ dsb ish
        \\ isb
        :
        : [p] "r" (&code[0]),
          [v] "r" (code_va),
        : .{ .memory = true });
    check(run(a) == rounds * (7 + 11));
    check(run(b) == rounds * (3 + 33));

    rt.print(if (failures == 0) "tlb ok\n" else "\n");
}

fn asid(space: u1) u16 {
    return @as(u16, space) + 1;
}

fn ttbr(space: u1) u64 {
    return @intFromPtr(&l1[space]) | @as(u64, asid(space)) << 48;
}

fn mapCode(s: *rt.Space, page: usize) void {
    s.map(code_va, @intFromPtr(&code[page]), 3, rt.normal | rt.el0 | rt.read_only | rt.not_global);
}

fn mapData(s: *rt.Space, page: usize) void {
    s.map(data_va, @intFromPtr(&data[page]), 3, rt.normal | rt.not_global | rt.uxn | rt.pxn);
}

fn use(space: u1) void {
    rt.write("ttbr0_el1", ttbr(space));
    rt.isb();
}

/// Calls the function at `code_va` and reads `data_va` in `space`, `rounds` times.
fn run(space: u1) u64 {
    use(space);
    var sum: u64 = 0;
    for (0..rounds) |_| sum += visit();
    return sum;
}

/// Like `run`, switching between the spaces every time.
fn alternate() u64 {
    var sum: u64 = 0;
    for (0..rounds) |_| {
        use(a);
        sum += visit();
        use(b);
        sum += visit();
    }
    use(a);
    return sum;
}

fn visit() u64 {
    const f: *const fn () callconv(.c) u32 = @ptrFromInt(code_va);
    const v: *volatile u64 = @ptrFromInt(data_va);
    return f() + v.*;
}

fn check(ok: bool) void {
    case += 1;
    if (ok) return;
    if (failures == 0) rt.print("tlb FAIL");
    failures += 1;
    var buf: [3]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 10)), '0' + @as(u8, @intCast(case % 10)) };
    rt.print(&buf);
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    rt.print("tlb FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
