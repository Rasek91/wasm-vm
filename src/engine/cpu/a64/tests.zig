//! Per-instruction tests: each case is decoded and run on the interpreter, then the registers,
//! flags and memory are compared. Encodings come from llvm-mc (the `text` of each case), so
//! they also cross-check the decoder against an independent assembler.

const std = @import("std");
const machine = @import("../../vm/machine.zig");
const Reg = @import("../state.zig").Reg;
const decode = @import("decode.zig");
const TestMachine = machine.TestMachine;
const ram_base = machine.ram_base;

/// X0 before every case, so that writes to W0 visibly clear the upper half.
const sentinel = 0xdead_beef_dead_beef;
/// A data area in RAM where byte i is 0x80 + i (for 4 KiB).
const data = ram_base + 0x8000;
const ram_size = 0x1_0000;
const b_self = 0x1400_0000; // b .

fn create() !*TestMachine {
    const t = try TestMachine.create(std.testing.allocator, ram_size);
    for (t.ram[data - ram_base ..][0..4096], 0..) |*p, i| p.* = @truncate(0x80 + i);
    t.state.regs[0] = sentinel;
    return t;
}

fn load(t: *TestMachine, code: []const u32) void {
    for (code, 0..) |word, i| std.mem.writeInt(u32, t.ram[4 * i ..][0..4], word, .little);
    std.mem.writeInt(u32, t.ram[4 * code.len ..][0..4], b_self, .little);
}

const AluCase = struct {
    text: []const u8,
    insn: u32,
    x1: u64 = 0,
    x2: u64 = 0,
    x3: u64 = 0,
    /// NZCV before, as N:Z:C:V.
    nzcv: u4 = 0,
    /// X0 after.
    x0: u64,
    /// NZCV after; null means unchanged.
    flags: ?u4 = null,
};

const alu_cases = [_]AluCase{
    // add/sub immediate
    .{ .text = "add x0, x1, #1", .insn = 0x9100_0420, .x1 = 0xffff_ffff_ffff_ffff, .x0 = 0x0 },
    .{ .text = "add w0, w1, #0xfff, lsl #12", .insn = 0x117f_fc20, .x1 = 0xffff_ffff_0000_0001, .x0 = 0xff_f001 },
    .{ .text = "sub x0, x1, #4095", .insn = 0xd13f_fc20, .x0 = 0xffff_ffff_ffff_f001 },
    .{ .text = "adds x0, x1, #1", .insn = 0xb100_0420, .x1 = 0x7fff_ffff_ffff_ffff, .x0 = 0x8000_0000_0000_0000, .flags = 0b1001 },
    .{ .text = "adds w0, w1, #1", .insn = 0x3100_0420, .x1 = 0xffff_ffff, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "subs x0, x1, #1", .insn = 0xf100_0420, .x0 = 0xffff_ffff_ffff_ffff, .flags = 0b1000 },
    .{ .text = "subs w0, w1, #1", .insn = 0x7100_0420, .x1 = 0xffff_ffff_0000_0001, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "cmp x1, #5", .insn = 0xf100_143f, .x1 = 0x5, .nzcv = 0b1000, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    .{ .text = "cmp w1, #5", .insn = 0x7100_143f, .x1 = 0x1_0000_0004, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "cmn w1, #1", .insn = 0x3100_043f, .x1 = 0xffff_ffff, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    // logical immediate
    .{ .text = "and x0, x1, #0x00ff00ff00ff00ff", .insn = 0x9200_9c20, .x1 = 0x1234_5678_9abc_def0, .x0 = 0x34_0078_00bc_00f0 },
    .{ .text = "mov w0, #0xaaaaaaaa", .insn = 0x3201_f3e0, .x0 = 0xaaaa_aaaa },
    .{ .text = "eor x0, x1, #0x8000000000000000", .insn = 0xd241_0020, .x1 = 0x1, .x0 = 0x8000_0000_0000_0001 },
    .{ .text = "orr w0, w1, #0xfffffffe", .insn = 0x321f_7820, .x1 = 0xffff_ffff_0000_0001, .x0 = 0xffff_ffff },
    .{ .text = "ands x0, x1, #0x8000000000000000", .insn = 0xf241_0020, .x1 = 0x8000_0000_0000_0001, .nzcv = 0b0011, .x0 = 0x8000_0000_0000_0000, .flags = 0b1000 },
    .{ .text = "tst w1, #1", .insn = 0x7200_003f, .x1 = 0x2, .nzcv = 0b1000, .x0 = 0xdead_beef_dead_beef, .flags = 0b0100 },
    // move wide
    .{ .text = "movz x0, #0x1234, lsl #48", .insn = 0xd2e2_4680, .x0 = 0x1234_0000_0000_0000 },
    .{ .text = "movn x0, #0", .insn = 0x9280_0000, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "movn w0, #0x1234, lsl #16", .insn = 0x12a2_4680, .x0 = 0xedcb_ffff },
    .{ .text = "movk x0, #0x1234, lsl #16", .insn = 0xf2a2_4680, .x0 = 0xdead_beef_1234_beef },
    .{ .text = "movk w0, #0x1234", .insn = 0x7282_4680, .x0 = 0xdead_1234 },
    // bitfield
    .{ .text = "lsl x0, x1, #4", .insn = 0xd37c_ec20, .x1 = 0x123_4567_89ab_cdef, .x0 = 0x1234_5678_9abc_def0 },
    .{ .text = "lsl w0, w1, #31", .insn = 0x5301_0020, .x1 = 0x3, .x0 = 0x8000_0000 },
    .{ .text = "lsr x0, x1, #63", .insn = 0xd37f_fc20, .x1 = 0x8000_0000_0000_0000, .x0 = 0x1 },
    .{ .text = "lsr w0, w1, #0", .insn = 0x5300_7c20, .x1 = 0xffff_ffff_1234_5678, .x0 = 0x1234_5678 },
    .{ .text = "asr x0, x1, #63", .insn = 0x937f_fc20, .x1 = 0x8000_0000_0000_0000, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "asr w0, w1, #4", .insn = 0x1304_7c20, .x1 = 0x8000_0000, .x0 = 0xf800_0000 },
    .{ .text = "sxtb x0, w1", .insn = 0x9340_1c20, .x1 = 0x80, .x0 = 0xffff_ffff_ffff_ff80 },
    .{ .text = "sxth w0, w1", .insn = 0x1300_3c20, .x1 = 0x8000, .x0 = 0xffff_8000 },
    .{ .text = "sxtw x0, w1", .insn = 0x9340_7c20, .x1 = 0x1_2345_6780, .x0 = 0x2345_6780 },
    .{ .text = "sxtw x0, w1", .insn = 0x9340_7c20, .x1 = 0x8000_0000, .x0 = 0xffff_ffff_8000_0000 },
    .{ .text = "uxtb w0, w1", .insn = 0x5300_1c20, .x1 = 0x1ff, .x0 = 0xff },
    .{ .text = "uxth w0, w1", .insn = 0x5300_3c20, .x1 = 0xffff_ffff_ffff_ffff, .x0 = 0xffff },
    .{ .text = "ubfx x0, x1, #8, #12", .insn = 0xd348_4c20, .x1 = 0x123_4567_89ab_cdef, .x0 = 0xbcd },
    .{ .text = "ubfx x0, x1, #63, #1", .insn = 0xd37f_fc20, .x1 = 0x8000_0000_0000_0000, .x0 = 0x1 },
    .{ .text = "sbfx x0, x1, #4, #8", .insn = 0x9344_2c20, .x1 = 0xf80, .x0 = 0xffff_ffff_ffff_fff8 },
    .{ .text = "sbfx w0, w1, #31, #1", .insn = 0x131f_7c20, .x1 = 0x8000_0000, .x0 = 0xffff_ffff },
    .{ .text = "bfi x0, x1, #8, #16", .insn = 0xb378_3c20, .x1 = 0x1234, .x0 = 0xdead_beef_de12_34ef },
    .{ .text = "bfxil w0, w1, #4, #8", .insn = 0x3304_2c20, .x1 = 0xab0, .x0 = 0xdead_beab },
    .{ .text = "bfi w0, w1, #28, #4", .insn = 0x3304_0c20, .x1 = 0x5, .x0 = 0x5ead_beef },
    .{ .text = "sbfiz x0, x1, #60, #4", .insn = 0x9344_0c20, .x1 = 0x8, .x0 = 0x8000_0000_0000_0000 },
    .{ .text = "ubfiz w0, w1, #4, #4", .insn = 0x531c_0c20, .x1 = 0xff, .x0 = 0xf0 },
    // extract
    .{ .text = "extr x0, x1, x2, #16", .insn = 0x93c2_4020, .x1 = 0x1111_2222_3333_4444, .x2 = 0x5555_6666_7777_8888, .x0 = 0x4444_5555_6666_7777 },
    .{ .text = "extr w0, w1, w2, #8", .insn = 0x1382_2020, .x1 = 0x1122_3344, .x2 = 0x5566_7788, .x0 = 0x4455_6677 },
    .{ .text = "extr x0, x1, x2, #0", .insn = 0x93c2_0020, .x1 = 0x1, .x2 = 0x2, .x0 = 0x2 },
    .{ .text = "extr w0, w1, w2, #0", .insn = 0x1382_0020, .x1 = 0x1, .x2 = 0xffff_ffff_0000_0002, .x0 = 0x2 },
    .{ .text = "ror x0, x1, #4", .insn = 0x93c1_1020, .x1 = 0x123_4567_89ab_cdef, .x0 = 0xf012_3456_789a_bcde },
    // logical shifted register
    .{ .text = "and x0, x1, x2, lsl #4", .insn = 0x8a02_1020, .x1 = 0xffff_ffff_ffff_ffff, .x2 = 0xff0, .x0 = 0xff00 },
    .{ .text = "orr w0, w1, w2, ror #8", .insn = 0x2ac2_2020, .x2 = 0xff, .x0 = 0xff00_0000 },
    .{ .text = "mov x0, x1", .insn = 0xaa01_03e0, .x1 = 0x1234_5678_9abc_def0, .x0 = 0x1234_5678_9abc_def0 },
    .{ .text = "mov w0, w1", .insn = 0x2a01_03e0, .x1 = 0xffff_ffff_1234_5678, .x0 = 0x1234_5678 },
    .{ .text = "bic x0, x1, x2", .insn = 0x8a22_0020, .x1 = 0xff, .x2 = 0xf, .x0 = 0xf0 },
    .{ .text = "mvn w0, w1", .insn = 0x2a21_03e0, .x1 = 0xffff, .x0 = 0xffff_0000 },
    .{ .text = "eon x0, x1, x2, lsr #60", .insn = 0xca62_f020, .x2 = 0x8000_0000_0000_0000, .x0 = 0xffff_ffff_ffff_fff7 },
    .{ .text = "ands w0, w1, w2", .insn = 0x6a02_0020, .x1 = 0x8000_0000, .x2 = 0xffff_ffff, .x0 = 0x8000_0000, .flags = 0b1000 },
    .{ .text = "bics x0, x1, x1", .insn = 0xea21_0020, .x1 = 0x5, .nzcv = 0b1011, .x0 = 0x0, .flags = 0b0100 },
    .{ .text = "tst x1, x2, asr #63", .insn = 0xea82_fc3f, .x1 = 0x1, .x2 = 0x8000_0000_0000_0000, .x0 = 0xdead_beef_dead_beef, .flags = 0b0000 },
    // add/sub shifted register
    .{ .text = "add x0, x1, x2, lsl #3", .insn = 0x8b02_0c20, .x1 = 0x1, .x2 = 0x2, .x0 = 0x11 },
    .{ .text = "sub w0, w1, w2, asr #31", .insn = 0x4b82_7c20, .x1 = 0x5, .x2 = 0x8000_0000, .x0 = 0x6 },
    .{ .text = "add w0, w1, w2, lsr #1", .insn = 0xb42_0420, .x1 = 0xffff_ffff_0000_0000, .x2 = 0xffff_ffff_0000_0002, .x0 = 0x1 },
    .{ .text = "adds x0, x1, x2", .insn = 0xab02_0020, .x1 = 0xffff_ffff_ffff_ffff, .x2 = 0x1, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "subs w0, w1, w2", .insn = 0x6b02_0020, .x1 = 0x8000_0000, .x2 = 0x1, .x0 = 0x7fff_ffff, .flags = 0b0011 },
    .{ .text = "cmp x1, x2", .insn = 0xeb02_003f, .x1 = 0x3, .x2 = 0x5, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "cmp x1, x2", .insn = 0xeb02_003f, .x1 = 0x5, .x2 = 0x3, .x0 = 0xdead_beef_dead_beef, .flags = 0b0010 },
    .{ .text = "neg x0, x1", .insn = 0xcb01_03e0, .x1 = 0x1, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "negs w0, w1", .insn = 0x6b01_03e0, .x1 = 0x8000_0000, .x0 = 0x8000_0000, .flags = 0b1001 },
    .{ .text = "negs x0, x1", .insn = 0xeb01_03e0, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "cmn x1, x2, lsl #63", .insn = 0xab02_fc3f, .x1 = 0x8000_0000_0000_0000, .x2 = 0x1, .x0 = 0xdead_beef_dead_beef, .flags = 0b0111 },
    // add/sub extended register
    .{ .text = "add x0, x1, w2, uxtb #2", .insn = 0x8b22_0820, .x1 = 0x1000, .x2 = 0x1ff, .x0 = 0x13fc },
    .{ .text = "add x0, x1, w2, sxtw", .insn = 0x8b22_c020, .x1 = 0x100, .x2 = 0xffff_ffff, .x0 = 0xff },
    .{ .text = "sub x0, x1, w2, sxth #1", .insn = 0xcb22_a420, .x2 = 0x8000, .x0 = 0x1_0000 },
    .{ .text = "add x0, x1, x2, sxtx #4", .insn = 0x8b22_f020, .x1 = 0x1, .x2 = 0x2, .x0 = 0x21 },
    .{ .text = "add w0, w1, w2, sxtb", .insn = 0xb22_8020, .x1 = 0x100, .x2 = 0x80, .x0 = 0x80 },
    .{ .text = "adds w0, w1, w2, uxth", .insn = 0x2b22_2020, .x1 = 0xffff_0001, .x2 = 0xffff, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "cmp x1, w2, uxtw", .insn = 0xeb22_403f, .x1 = 0xffff_ffff, .x2 = 0xffff_ffff_ffff_ffff, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    // add/sub with carry
    .{ .text = "adc x0, x1, x2", .insn = 0x9a02_0020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b0010, .x0 = 0x4 },
    .{ .text = "adc w0, w1, w2", .insn = 0x1a02_0020, .x1 = 0xffff_ffff, .x2 = 0x1, .x0 = 0x0 },
    .{ .text = "adcs x0, x1, x2", .insn = 0xba02_0020, .x1 = 0xffff_ffff_ffff_ffff, .nzcv = 0b0010, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "adcs w0, w1, w2", .insn = 0x3a02_0020, .x1 = 0x7fff_ffff, .nzcv = 0b0010, .x0 = 0x8000_0000, .flags = 0b1001 },
    .{ .text = "sbc x0, x1, x2", .insn = 0xda02_0020, .x1 = 0x5, .x2 = 0x3, .x0 = 0x1 },
    .{ .text = "sbcs w0, w1, w2", .insn = 0x7a02_0020, .x1 = 0x3, .x2 = 0x3, .nzcv = 0b0010, .x0 = 0x0, .flags = 0b0110 },
    .{ .text = "sbcs x0, x1, x2", .insn = 0xfa02_0020, .x0 = 0xffff_ffff_ffff_ffff, .flags = 0b1000 },
    .{ .text = "ngc x0, x1", .insn = 0xda01_03e0, .x1 = 0x5, .nzcv = 0b0010, .x0 = 0xffff_ffff_ffff_fffb },
    // conditional compare
    .{ .text = "ccmp x1, x2, #0b0101, eq", .insn = 0xfa42_0025, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b0100, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "ccmp x1, x2, #0b0101, eq", .insn = 0xfa42_0025, .x1 = 0x1, .x2 = 0x2, .x0 = 0xdead_beef_dead_beef, .flags = 0b0101 },
    .{ .text = "ccmp w1, #31, #0, ne", .insn = 0x7a5f_1820, .x1 = 0x1_0000_001f, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    .{ .text = "ccmn x1, #1, #0b1111, ge", .insn = 0xba41_a82f, .x1 = 0xffff_ffff_ffff_ffff, .nzcv = 0b1000, .x0 = 0xdead_beef_dead_beef, .flags = 0b1111 },
    .{ .text = "ccmn x1, x2, #0, al", .insn = 0xba42_e020, .x1 = 0xffff_ffff_ffff_ffff, .x2 = 0x1, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    .{ .text = "ccmp w1, w2, #0, hs", .insn = 0x7a42_2020, .x1 = 0x8000_0000, .x2 = 0x1, .nzcv = 0b0010, .x0 = 0xdead_beef_dead_beef, .flags = 0b0011 },
    // conditional select
    .{ .text = "csel x0, x1, x2, eq", .insn = 0x9a82_0020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b0100, .x0 = 0x1 },
    .{ .text = "csel w0, w1, w2, ne", .insn = 0x1a82_1020, .x1 = 0x1, .x2 = 0xffff_ffff_0000_0007, .nzcv = 0b0100, .x0 = 0x7 },
    .{ .text = "csinc x0, x1, x2, eq", .insn = 0x9a82_0420, .x1 = 0x1, .x2 = 0x2, .x0 = 0x3 },
    .{ .text = "csinc w0, w1, w2, eq", .insn = 0x1a82_0420, .x1 = 0x1, .x2 = 0xffff_ffff, .x0 = 0x0 },
    .{ .text = "cset w0, hi", .insn = 0x1a9f_97e0, .nzcv = 0b0010, .x0 = 0x1 },
    .{ .text = "cset w0, hi", .insn = 0x1a9f_97e0, .nzcv = 0b0110, .x0 = 0x0 },
    .{ .text = "csinv x0, x1, x2, lt", .insn = 0xda82_b020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b1000, .x0 = 0x1 },
    .{ .text = "csinv x0, x1, x2, ge", .insn = 0xda82_a020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b1000, .x0 = 0xffff_ffff_ffff_fffd },
    .{ .text = "csneg w0, w1, w2, mi", .insn = 0x5a82_4420, .x1 = 0x1, .x2 = 0x5, .x0 = 0xffff_fffb },
    .{ .text = "cneg x0, x1, mi", .insn = 0xda81_5420, .x1 = 0x7, .nzcv = 0b1000, .x0 = 0xffff_ffff_ffff_fff9 },
    .{ .text = "csetm x0, cs", .insn = 0xda9f_33e0, .nzcv = 0b0010, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "csel x0, x1, x2, gt", .insn = 0x9a82_c020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b1001, .x0 = 0x1 },
    .{ .text = "csel x0, x1, x2, le", .insn = 0x9a82_d020, .x1 = 0x1, .x2 = 0x2, .x0 = 0x2 },
    .{ .text = "csel x0, x1, x2, vs", .insn = 0x9a82_6020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b0001, .x0 = 0x1 },
    .{ .text = "csel x0, x1, x2, ls", .insn = 0x9a82_9020, .x1 = 0x1, .x2 = 0x2, .nzcv = 0b0010, .x0 = 0x2 },
    // multiply
    .{ .text = "madd x0, x1, x2, x3", .insn = 0x9b02_0c20, .x1 = 0x3, .x2 = 0x4, .x3 = 0x5, .x0 = 0x11 },
    .{ .text = "msub w0, w1, w2, w3", .insn = 0x1b02_8c20, .x1 = 0x3, .x2 = 0x4, .x3 = 0x5, .x0 = 0xffff_fff9 },
    .{ .text = "mul x0, x1, x2", .insn = 0x9b02_7c20, .x1 = 0x1_0000_0001, .x2 = 0x1_0000_0001, .x0 = 0x2_0000_0001 },
    .{ .text = "mul w0, w1, w2", .insn = 0x1b02_7c20, .x1 = 0x1_0000, .x2 = 0x1_0000, .x0 = 0x0 },
    .{ .text = "smaddl x0, w1, w2, x3", .insn = 0x9b22_0c20, .x1 = 0xffff_ffff, .x2 = 0x2, .x3 = 0xa, .x0 = 0x8 },
    .{ .text = "umaddl x0, w1, w2, x3", .insn = 0x9ba2_0c20, .x1 = 0xffff_ffff, .x2 = 0x2, .x0 = 0x1_ffff_fffe },
    .{ .text = "smull x0, w1, w2", .insn = 0x9b22_7c20, .x1 = 0x8000_0000, .x2 = 0x8000_0000, .x0 = 0x4000_0000_0000_0000 },
    .{ .text = "umull x0, w1, w2", .insn = 0x9ba2_7c20, .x1 = 0xffff_ffff, .x2 = 0xffff_ffff, .x0 = 0xffff_fffe_0000_0001 },
    .{ .text = "smsubl x0, w1, w2, x3", .insn = 0x9b22_8c20, .x1 = 0x2, .x2 = 0xffff_fffd, .x0 = 0x6 },
    .{ .text = "umsubl x0, w1, w2, x3", .insn = 0x9ba2_8c20, .x1 = 0x1, .x2 = 0x1, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "smulh x0, x1, x2", .insn = 0x9b42_7c20, .x1 = 0xffff_ffff_ffff_ffff, .x2 = 0x1, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "smulh x0, x1, x2", .insn = 0x9b42_7c20, .x1 = 0x8000_0000_0000_0000, .x2 = 0x8000_0000_0000_0000, .x0 = 0x4000_0000_0000_0000 },
    .{ .text = "umulh x0, x1, x2", .insn = 0x9bc2_7c20, .x1 = 0xffff_ffff_ffff_ffff, .x2 = 0xffff_ffff_ffff_ffff, .x0 = 0xffff_ffff_ffff_fffe },
    // divide and variable shifts
    .{ .text = "udiv x0, x1, x2", .insn = 0x9ac2_0820, .x1 = 0x64, .x2 = 0x7, .x0 = 0xe },
    .{ .text = "udiv x0, x1, x2", .insn = 0x9ac2_0820, .x1 = 0x5, .x0 = 0x0 },
    .{ .text = "udiv w0, w1, w2", .insn = 0x1ac2_0820, .x1 = 0xffff_ffff, .x0 = 0x0 },
    .{ .text = "udiv w0, w1, w2", .insn = 0x1ac2_0820, .x1 = 0x1_ffff_ffff, .x2 = 0x1_0000_0002, .x0 = 0x7fff_ffff },
    .{ .text = "sdiv x0, x1, x2", .insn = 0x9ac2_0c20, .x1 = 0xffff_ffff_ffff_fff9, .x2 = 0x2, .x0 = 0xffff_ffff_ffff_fffd },
    .{ .text = "sdiv x0, x1, x2", .insn = 0x9ac2_0c20, .x1 = 0x8000_0000_0000_0000, .x2 = 0xffff_ffff_ffff_ffff, .x0 = 0x8000_0000_0000_0000 },
    .{ .text = "sdiv x0, x1, x2", .insn = 0x9ac2_0c20, .x1 = 0x5, .x0 = 0x0 },
    .{ .text = "sdiv w0, w1, w2", .insn = 0x1ac2_0c20, .x1 = 0x8000_0000, .x2 = 0xffff_ffff, .x0 = 0x8000_0000 },
    .{ .text = "sdiv w0, w1, w2", .insn = 0x1ac2_0c20, .x1 = 0x1_0000_0007, .x2 = 0xffff_fffe, .x0 = 0xffff_fffd },
    .{ .text = "lsl x0, x1, x2", .insn = 0x9ac2_2020, .x1 = 0x1, .x2 = 0x41, .x0 = 0x2 },
    .{ .text = "lsl w0, w1, w2", .insn = 0x1ac2_2020, .x1 = 0x1, .x2 = 0x1f, .x0 = 0x8000_0000 },
    .{ .text = "lsr w0, w1, w2", .insn = 0x1ac2_2420, .x1 = 0x8000_0000, .x2 = 0x21, .x0 = 0x4000_0000 },
    .{ .text = "asr x0, x1, x2", .insn = 0x9ac2_2820, .x1 = 0x8000_0000_0000_0000, .x2 = 0x3f, .x0 = 0xffff_ffff_ffff_ffff },
    .{ .text = "asr w0, w1, w2", .insn = 0x1ac2_2820, .x1 = 0x8000_0000, .x2 = 0x1f, .x0 = 0xffff_ffff },
    .{ .text = "ror x0, x1, x2", .insn = 0x9ac2_2c20, .x1 = 0x123_4567_89ab_cdef, .x2 = 0x4, .x0 = 0xf012_3456_789a_bcde },
    .{ .text = "ror w0, w1, w2", .insn = 0x1ac2_2c20, .x1 = 0x1234_5678, .x2 = 0x24, .x0 = 0x8123_4567 },
    .{ .text = "ror x0, x1, x2", .insn = 0x9ac2_2c20, .x1 = 0x123_4567_89ab_cdef, .x0 = 0x123_4567_89ab_cdef },
    // CRC32 and CRC32C (the bits of X1 above 32 and of W2 above the size don't count)
    .{ .text = "crc32b w0, w1, w2", .insn = 0x1ac2_4020, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0x6e79_32b1 },
    .{ .text = "crc32h w0, w1, w2", .insn = 0x1ac2_4420, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0x59dd_4425 },
    .{ .text = "crc32w w0, w1, w2", .insn = 0x1ac2_4820, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0x40d5_5215 },
    .{ .text = "crc32x w0, w1, x2", .insn = 0x9ac2_4c20, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0x9b62_eadf },
    .{ .text = "crc32cb w0, w1, w2", .insn = 0x1ac2_5020, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0x4670_acaa },
    .{ .text = "crc32ch w0, w1, w2", .insn = 0x1ac2_5420, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0xb54a_8725 },
    .{ .text = "crc32cw w0, w1, w2", .insn = 0x1ac2_5820, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0xa360_621e },
    .{ .text = "crc32cx w0, w1, x2", .insn = 0x9ac2_5c20, .x1 = 0xffff_ffff_1234_5678, .x2 = 0x0123_4567_89ab_cdef, .x0 = 0xa3d2_07be },
    // bit operations
    .{ .text = "rbit x0, x1", .insn = 0xdac0_0020, .x1 = 0x1, .x0 = 0x8000_0000_0000_0000 },
    .{ .text = "rbit w0, w1", .insn = 0x5ac0_0020, .x1 = 0x1, .x0 = 0x8000_0000 },
    .{ .text = "rev x0, x1", .insn = 0xdac0_0c20, .x1 = 0x123_4567_89ab_cdef, .x0 = 0xefcd_ab89_6745_2301 },
    .{ .text = "rev w0, w1", .insn = 0x5ac0_0820, .x1 = 0x1234_5678, .x0 = 0x7856_3412 },
    .{ .text = "rev16 x0, x1", .insn = 0xdac0_0420, .x1 = 0x123_4567_89ab_cdef, .x0 = 0x2301_6745_ab89_efcd },
    .{ .text = "rev16 w0, w1", .insn = 0x5ac0_0420, .x1 = 0xffff_ffff_1234_5678, .x0 = 0x3412_7856 },
    .{ .text = "rev32 x0, x1", .insn = 0xdac0_0820, .x1 = 0x123_4567_89ab_cdef, .x0 = 0x6745_2301_efcd_ab89 },
    .{ .text = "clz x0, x1", .insn = 0xdac0_1020, .x0 = 0x40 },
    .{ .text = "clz x0, x1", .insn = 0xdac0_1020, .x1 = 0x1, .x0 = 0x3f },
    .{ .text = "clz w0, w1", .insn = 0x5ac0_1020, .x1 = 0xffff_ffff_0000_0000, .x0 = 0x20 },
    .{ .text = "cls x0, x1", .insn = 0xdac0_1420, .x0 = 0x3f },
    .{ .text = "cls x0, x1", .insn = 0xdac0_1420, .x1 = 0xff00_0000_0000_0000, .x0 = 0x7 },
    .{ .text = "cls w0, w1", .insn = 0x5ac0_1420, .x1 = 0x7fff_ffff, .x0 = 0x0 },
    .{ .text = "cls w0, w1", .insn = 0x5ac0_1420, .x1 = 0xffff_ffff, .x0 = 0x1f },
    // FEAT_FlagM
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x0 = 0xdead_beef_dead_beef, .flags = 0b0100 },
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x1 = 0x80, .nzcv = 0b0010, .x0 = 0xdead_beef_dead_beef, .flags = 0b1011 },
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x1 = 0x180, .nzcv = 0b0101, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x1 = 0x100, .nzcv = 0b1010, .x0 = 0xdead_beef_dead_beef, .flags = 0b0111 },
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x1 = 0x7f, .nzcv = 0b1111, .x0 = 0xdead_beef_dead_beef, .flags = 0b0010 },
    .{ .text = "setf8 w1", .insn = 0x3a00_082d, .x1 = 0xffff_ffff_0000_0085, .x0 = 0xdead_beef_dead_beef, .flags = 0b1001 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x0 = 0xdead_beef_dead_beef, .flags = 0b0100 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x1 = 0x8000, .nzcv = 0b0010, .x0 = 0xdead_beef_dead_beef, .flags = 0b1011 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x1 = 0x1_8000, .nzcv = 0b0101, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x1 = 0x1_0000, .nzcv = 0b1010, .x0 = 0xdead_beef_dead_beef, .flags = 0b0111 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x1 = 0x7fff, .nzcv = 0b1111, .x0 = 0xdead_beef_dead_beef, .flags = 0b0010 },
    .{ .text = "setf16 w1", .insn = 0x3a00_482d, .x1 = 0xffff_ffff_0000_8005, .x0 = 0xdead_beef_dead_beef, .flags = 0b1001 },
    .{ .text = "rmif x1, #0, #15", .insn = 0xba00_042f, .x1 = 0xa, .x0 = 0xdead_beef_dead_beef, .flags = 0b1010 },
    .{ .text = "rmif x1, #0, #10", .insn = 0xba00_042a, .x1 = 5, .nzcv = 0b1111, .x0 = 0xdead_beef_dead_beef, .flags = 0b0101 },
    .{ .text = "rmif x1, #61, #15", .insn = 0xba1e_842f, .x1 = 0xa000_0000_0000_0001, .x0 = 0xdead_beef_dead_beef, .flags = 0b1101 },
    .{ .text = "rmif x1, #63, #7", .insn = 0xba1f_8427, .x1 = 0x8000_0000_0000_0003, .nzcv = 0b1000, .x0 = 0xdead_beef_dead_beef, .flags = 0b1111 },
    .{ .text = "rmif x1, #28, #15", .insn = 0xba0e_042f, .x1 = 0x123_4567_89ab_cdef, .nzcv = 0b0101, .x0 = 0xdead_beef_dead_beef, .flags = 0b1000 },
    .{ .text = "rmif x1, #27, #9", .insn = 0xba0d_8429, .x1 = 0x4800_0000, .x0 = 0xdead_beef_dead_beef, .flags = 0b1001 },
    .{ .text = "rmif x1, #33, #0", .insn = 0xba10_8420, .x1 = 0xffff_ffff_ffff_ffff, .nzcv = 0b0110, .x0 = 0xdead_beef_dead_beef, .flags = 0b0110 },
    .{ .text = "cfinv", .insn = 0xd500_401f, .x0 = 0xdead_beef_dead_beef, .flags = 0b0010 },
    .{ .text = "cfinv", .insn = 0xd500_401f, .nzcv = 0b0010, .x0 = 0xdead_beef_dead_beef, .flags = 0b0000 },
    .{ .text = "cfinv", .insn = 0xd500_401f, .nzcv = 0b1101, .x0 = 0xdead_beef_dead_beef, .flags = 0b1111 },
    .{ .text = "cfinv", .insn = 0xd500_401f, .nzcv = 0b1111, .x0 = 0xdead_beef_dead_beef, .flags = 0b1101 },
};

test "data processing" {
    for (alu_cases) |c| {
        errdefer std.debug.print("failed: {s}\n", .{c.text});
        const t = try create();
        defer t.destroy(std.testing.allocator);
        t.state.regs[1..4].* = .{ c.x1, c.x2, c.x3 };
        t.state.set(.nzcv, @as(u64, c.nzcv) << 28);
        load(t, &.{c.insn});

        try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
        try std.testing.expectEqual(c.x0, t.state.regs[0]);
        try std.testing.expectEqual(@as(u64, c.flags orelse c.nzcv) << 28, t.state.get(.nzcv));
        try std.testing.expectEqual(.{ c.x1, c.x2, c.x3 }, .{ t.state.regs[1], t.state.regs[2], t.state.regs[3] });
    }
}

const RegValue = struct { Reg, u64 };

const ProgramCase = struct {
    text: []const u8,
    code: []const u32,
    /// Registers before (X0 starts as `sentinel`, everything else as 0).
    in: []const RegValue = &.{},
    /// Registers after; the others must be unchanged.
    out: []const RegValue,
    /// 64-bit words at offsets from `data` after the run.
    mem: []const struct { u32, u64 } = &.{},
};

const program_cases = [_]ProgramCase{
    // branches
    .{ .text = "b 1f; mov x0, #1; 1: nop", .code = &.{ 0x1400_0002, 0xd280_0020, 0xd503_201f }, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "bl 1f; mov x0, #1; 1: nop", .code = &.{ 0x9400_0002, 0xd280_0020, 0xd503_201f }, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .x(30), 0x4000_0004 } } },
    .{ .text = "b.eq 1f; mov x0, #1; 1: nop", .code = &.{ 0x5400_0040, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .nzcv, 0b0100 << 28 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "b.eq 1f; mov x0, #1; 1: nop", .code = &.{ 0x5400_0040, 0xd280_0020, 0xd503_201f }, .out = &.{.{ .x(0), 0x1 }} },
    .{ .text = "b.al 1f; mov x0, #1; 1: nop", .code = &.{ 0x5400_004e, 0xd280_0020, 0xd503_201f }, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "cbz w1, 1f; mov x0, #1; 1: nop", .code = &.{ 0x3400_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1_0000_0000 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "cbz x1, 1f; mov x0, #1; 1: nop", .code = &.{ 0xb400_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1_0000_0000 }}, .out = &.{.{ .x(0), 0x1 }} },
    .{ .text = "cbnz w1, 1f; mov x0, #1; 1: nop", .code = &.{ 0x3500_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1_0000_0000 }}, .out = &.{.{ .x(0), 0x1 }} },
    .{ .text = "cbnz x1, 1f; mov x0, #1; 1: nop", .code = &.{ 0xb500_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1_0000_0000 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "tbz x1, #63, 1f; mov x0, #1; 1: nop", .code = &.{ 0xb6f8_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x8000_0000_0000_0000 }}, .out = &.{.{ .x(0), 0x1 }} },
    .{ .text = "tbnz w1, #0, 1f; mov x0, #1; 1: nop", .code = &.{ 0x3700_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "tbz x1, #33, 1f; mov x0, #1; 1: nop", .code = &.{ 0xb608_0041, 0xd280_0020, 0xd503_201f }, .in = &.{.{ .x(1), 0x1_0000_0000 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "adr x1, 1f; br x1; mov x0, #1; 1: nop", .code = &.{ 0x1000_0061, 0xd61f_0020, 0xd280_0020, 0xd503_201f }, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .x(1), 0x4000_000c } } },
    .{ .text = "adr x1, 1f; blr x1; mov x0, #1; 1: nop", .code = &.{ 0x1000_0061, 0xd63f_0020, 0xd280_0020, 0xd503_201f }, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .x(1), 0x4000_000c }, .{ .x(30), 0x4000_0008 } } },
    .{ .text = "adr x30, 1f; blr x30; mov x0, #1; 1: nop", .code = &.{ 0x1000_007e, 0xd63f_03c0, 0xd280_0020, 0xd503_201f }, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .x(30), 0x4000_0008 } } },
    .{ .text = "adr x30, 1f; ret; mov x0, #1; 1: nop", .code = &.{ 0x1000_007e, 0xd65f_03c0, 0xd280_0020, 0xd503_201f }, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .x(30), 0x4000_000c } } },
    .{ .text = "mov x0, #0; mov x1, #10; 1: add x0, x0, x1; subs x1, x1, #1; b.ne 1b", .code = &.{ 0xd280_0000, 0xd280_0141, 0x8b01_0000, 0xf100_0421, 0x54ff_ffc1 }, .out = &.{ .{ .x(0), 0x37 }, .{ .x(1), 0x0 }, .{ .nzcv, 0b0110 << 28 } } },
    .{ .text = "adr x0, .; adr x1, .+12; adrp x2, #0x1000; adrp x3, #-0x1000", .code = &.{ 0x1000_0000, 0x1000_0061, 0xb000_0002, 0xf0ff_ffe3 }, .out = &.{ .{ .x(0), 0x4000_0000 }, .{ .x(1), 0x4000_0010 }, .{ .x(2), 0x4000_1000 }, .{ .x(3), 0x3fff_f000 } } },
    .{ .text = "nop; yield; wfe; sev; mov x0, #3", .code = &.{ 0xd503_201f, 0xd503_203f, 0xd503_205f, 0xd503_209f, 0xd280_0060 }, .out = &.{.{ .x(0), 0x3 }} },
    .{ .text = "dsb ish; dmb ish; isb; mov x0, #3", .code = &.{ 0xd503_3b9f, 0xd503_3bbf, 0xd503_3fdf, 0xd280_0060 }, .out = &.{.{ .x(0), 0x3 }} },
    // loads
    .{ .text = "ldr x0, [x2]", .code = &.{0xf940_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }} },
    .{ .text = "ldr w0, [x2, #4]", .code = &.{0xb940_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8786_8584 }} },
    .{ .text = "ldr x0, [x2, #4088]", .code = &.{0xf947_fc40}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x7f7e_7d7c_7b7a_7978 }} },
    .{ .text = "ldrb w0, [x2, #255]", .code = &.{0x3943_fc40}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x7f }} },
    .{ .text = "ldrh w0, [x2, #2]", .code = &.{0x7940_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8382 }} },
    .{ .text = "ldrsb x0, [x2]", .code = &.{0x3980_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ffff_ffff_ff80 }} },
    .{ .text = "ldrsb w0, [x2, #1]", .code = &.{0x39c0_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ff81 }} },
    .{ .text = "ldrsh x0, [x2]", .code = &.{0x7980_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ffff_ffff_8180 }} },
    .{ .text = "ldrsh w0, [x2]", .code = &.{0x79c0_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_8180 }} },
    .{ .text = "ldrsw x0, [x2, #4]", .code = &.{0xb980_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ffff_8786_8584 }} },
    .{ .text = "ldur x0, [x2, #-1]", .code = &.{0xf85f_f040}, .in = &.{.{ .x(2), 0x4000_8008 }}, .out = &.{.{ .x(0), 0x8e8d_8c8b_8a89_8887 }} },
    .{ .text = "ldursh w0, [x2, #-3]", .code = &.{0x78df_d040}, .in = &.{.{ .x(2), 0x4000_8008 }}, .out = &.{.{ .x(0), 0xffff_8685 }} },
    .{ .text = "ldr x0, [x2, #8]!", .code = &.{0xf840_8c40}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x8f8e_8d8c_8b8a_8988 }, .{ .x(2), 0x4000_8008 } } },
    .{ .text = "ldr x0, [x2], #-8", .code = &.{0xf85f_8440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x8786_8584_8382_8180 }, .{ .x(2), 0x4000_7ff8 } } },
    .{ .text = "ldrb w0, [x2, #1]!", .code = &.{0x3840_1c40}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x81 }, .{ .x(2), 0x4000_8001 } } },
    .{ .text = "ldr x0, [x2, x3, lsl #3]", .code = &.{0xf863_7840}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x2 } }, .out = &.{.{ .x(0), 0x9796_9594_9392_9190 }} },
    .{ .text = "ldr w0, [x2, w3, sxtw #2]", .code = &.{0xb863_d840}, .in = &.{ .{ .x(2), 0x4000_8008 }, .{ .x(3), 0xffff_ffff } }, .out = &.{.{ .x(0), 0x8786_8584 }} },
    .{ .text = "ldrb w0, [x2, x3]", .code = &.{0x3863_6840}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x5 } }, .out = &.{.{ .x(0), 0x85 }} },
    .{ .text = "ldrsh x0, [x2, w3, uxtw #1]", .code = &.{0x78a3_5840}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x1_0000_0003 } }, .out = &.{.{ .x(0), 0xffff_ffff_ffff_8786 }} },
    .{ .text = "ldr x0, [x2, x3, sxtx]", .code = &.{0xf863_e840}, .in = &.{ .{ .x(2), 0x4000_8008 }, .{ .x(3), 0xffff_ffff_ffff_fff8 } }, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }} },
    .{ .text = "ldr x0, [sp, #8]", .code = &.{0xf940_07e0}, .in = &.{.{ .sp, 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8f8e_8d8c_8b8a_8988 }} },
    .{ .text = "ldp x0, x1, [x2]", .code = &.{0xa940_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x8786_8584_8382_8180 }, .{ .x(1), 0x8f8e_8d8c_8b8a_8988 } } },
    .{ .text = "ldp w0, w1, [x2, #-8]", .code = &.{0x297f_0440}, .in = &.{.{ .x(2), 0x4000_8008 }}, .out = &.{ .{ .x(0), 0x8382_8180 }, .{ .x(1), 0x8786_8584 } } },
    .{ .text = "ldp x0, x1, [x2, #16]!", .code = &.{0xa9c1_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x9796_9594_9392_9190 }, .{ .x(1), 0x9f9e_9d9c_9b9a_9998 }, .{ .x(2), 0x4000_8010 } } },
    .{ .text = "ldp x0, x1, [x2], #-16", .code = &.{0xa8ff_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x8786_8584_8382_8180 }, .{ .x(1), 0x8f8e_8d8c_8b8a_8988 }, .{ .x(2), 0x4000_7ff0 } } },
    .{ .text = "ldpsw x0, x1, [x2]", .code = &.{0x6940_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0xffff_ffff_8382_8180 }, .{ .x(1), 0xffff_ffff_8786_8584 } } },
    .{ .text = "ldnp x0, x1, [x2]", .code = &.{0xa840_0440}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{ .{ .x(0), 0x8786_8584_8382_8180 }, .{ .x(1), 0x8f8e_8d8c_8b8a_8988 } } },
    .{ .text = "prfm pldl1keep, [x2]", .code = &.{0xf980_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "prfum pldl1keep, [x2, #-1]; prfm pstl2strm, [x2, x3, lsl #3]; prfm pldl1keep, .", .code = &.{ 0xf89f_f040, 0xf8a3_7853, 0xd800_0000 }, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x1 } }, .out = &.{.{ .x(0), 0xdead_beef_dead_beef }} },
    .{ .text = "ldr x0, 1f; ldr w1, 1f; ldrsw x3, 2f; b 3f; .p2align 3; 1: .word 0x12345678; 2: .word 0x80000001; 3: nop", .code = &.{ 0x5800_0080, 0x1800_0061, 0x9800_0063, 0x1400_0003, 0x1234_5678, 0x8000_0001, 0xd503_201f }, .out = &.{ .{ .x(0), 0x8000_0001_1234_5678 }, .{ .x(1), 0x1234_5678 }, .{ .x(3), 0xffff_ffff_8000_0001 } } },
    .{ .text = "b 2f; 1: .quad 5; 2: ldr x0, 1b", .code = &.{ 0x1400_0003, 0x5, 0x0, 0x58ff_ffc0 }, .out = &.{.{ .x(0), 0x5 }} },
    // stores
    .{ .text = "str x1, [x2]", .code = &.{0xf900_0041}, .in = &.{ .{ .x(1), 0x1122_3344_5566_7788 }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 0, 0x1122_3344_5566_7788 }} },
    .{ .text = "strb w1, [x2, #3]", .code = &.{0x3900_0c41}, .in = &.{ .{ .x(1), 0xaa }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 0, 0x8786_8584_aa82_8180 }} },
    .{ .text = "strh w1, [x2, x3, lsl #1]", .code = &.{0x7823_7841}, .in = &.{ .{ .x(1), 0xbbaa }, .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x1 } }, .out = &.{}, .mem = &.{.{ 0, 0x8786_8584_bbaa_8180 }} },
    .{ .text = "str w1, [x2, #-4]!", .code = &.{0xb81f_cc41}, .in = &.{ .{ .x(1), 0x1122_3344 }, .{ .x(2), 0x4000_8008 } }, .out = &.{.{ .x(2), 0x4000_8004 }}, .mem = &.{.{ 0, 0x1122_3344_8382_8180 }} },
    .{ .text = "stur x1, [x2, #1]", .code = &.{0xf800_1041}, .in = &.{ .{ .x(1), 0xffff_ffff_ffff_ffff }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{ .{ 0, 0xffff_ffff_ffff_ff80 }, .{ 8, 0x8f8e_8d8c_8b8a_89ff } } },
    .{ .text = "str x1, [x2], #16", .code = &.{0xf801_0441}, .in = &.{ .{ .x(1), 0x7 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(2), 0x4000_8010 }}, .mem = &.{.{ 0, 0x7 }} },
    .{ .text = "str xzr, [x2]", .code = &.{0xf900_005f}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{}, .mem = &.{.{ 0, 0x0 }} },
    .{ .text = "str x1, [sp, #-16]!", .code = &.{0xf81f_0fe1}, .in = &.{ .{ .x(1), 0x9 }, .{ .sp, 0x4000_8010 } }, .out = &.{.{ .sp, 0x4000_8000 }}, .mem = &.{.{ 0, 0x9 }} },
    .{ .text = "stp x1, x3, [x2, #-16]!", .code = &.{0xa9bf_0c41}, .in = &.{ .{ .x(1), 0x1 }, .{ .x(3), 0x2 }, .{ .x(2), 0x4000_8010 } }, .out = &.{.{ .x(2), 0x4000_8000 }}, .mem = &.{ .{ 0, 0x1 }, .{ 8, 0x2 } } },
    .{ .text = "stp w1, w3, [x2, #4]", .code = &.{0x2900_8c41}, .in = &.{ .{ .x(1), 0x1111_1111 }, .{ .x(3), 0x2222_2222 }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{ .{ 0, 0x1111_1111_8382_8180 }, .{ 8, 0x8f8e_8d8c_2222_2222 } } },
    // LSE atomics: the old value to Rt (Rs for CAS), the new one in memory
    .{ .text = "ldadd x1, x0, [x2]", .code = &.{0xf821_0040}, .in = &.{ .{ .x(1), 1 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8181 }} },
    .{ .text = "ldaddalb w1, w0, [x2]", .code = &.{0x38e1_0040}, .in = &.{ .{ .x(1), 0x17f }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x80 }}, .mem = &.{.{ 0, 0x8786_8584_8382_81ff }} },
    .{ .text = "ldclrh w1, w0, [x2]", .code = &.{0x7821_1040}, .in = &.{ .{ .x(1), 0x0180 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8000 }} },
    .{ .text = "ldeor w1, w0, [x2]", .code = &.{0xb821_2040}, .in = &.{ .{ .x(1), 0xffff_ffff }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8382_8180 }}, .mem = &.{.{ 0, 0x8786_8584_7c7d_7e7f }} },
    .{ .text = "ldseta x1, x0, [x2]", .code = &.{0xf8a1_3040}, .in = &.{ .{ .x(1), 0x7000_0000_0000_0001 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 0xf786_8584_8382_8181 }} },
    .{ .text = "ldsmaxb w1, w0, [x2]", .code = &.{0x3821_4040}, .in = &.{ .{ .x(1), 1 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x80 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8101 }} },
    .{ .text = "ldsminlh w1, w0, [x2]", .code = &.{0x7861_5040}, .in = &.{ .{ .x(1), 0x7fff }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8180 }} },
    .{ .text = "ldumax w1, w0, [x2]", .code = &.{0xb821_6040}, .in = &.{ .{ .x(1), 0x9000_0000 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8382_8180 }}, .mem = &.{.{ 0, 0x8786_8584_9000_0000 }} },
    .{ .text = "ldumin x1, x0, [x2]", .code = &.{0xf821_7040}, .in = &.{ .{ .x(1), 5 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 5 }} },
    .{ .text = "swpal x1, x0, [x2]", .code = &.{0xf8e1_8040}, .in = &.{ .{ .x(1), 0x1234 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 0x1234 }} },
    .{ .text = "swpb w1, w0, [x2]", .code = &.{0x3821_8040}, .in = &.{ .{ .x(1), 0x1234 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(0), 0x80 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8134 }} },
    .{ .text = "stadd w1, [x2]", .code = &.{0xb821_005f}, .in = &.{ .{ .x(1), 0x1_0000_0001 }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 0, 0x8786_8584_8382_8181 }} },
    .{ .text = "ldaddl x1, x1, [x2]", .code = &.{0xf861_0041}, .in = &.{ .{ .x(1), 1 }, .{ .x(2), 0x4000_8000 } }, .out = &.{.{ .x(1), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8181 }} },
    .{ .text = "ldadd x1, x0, [sp]", .code = &.{0xf821_03e0}, .in = &.{ .{ .x(1), 1 }, .{ .sp, 0x4000_8000 + 8 } }, .out = &.{.{ .x(0), 0x8f8e_8d8c_8b8a_8988 }}, .mem = &.{.{ 8, 0x8f8e_8d8c_8b8a_8989 }} },
    .{ .text = "cas x1, x3, [x2]", .code = &.{0xc8a1_7c43}, .in = &.{ .{ .x(1), 0x8786_8584_8382_8180 }, .{ .x(2), 0x4000_8000 }, .{ .x(3), 7 } }, .out = &.{}, .mem = &.{.{ 0, 7 }} },
    .{ .text = "casal x1, x3, [x2]", .code = &.{0xc8e1_fc43}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(3), 7 } }, .out = &.{.{ .x(1), 0x8786_8584_8382_8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8180 }} },
    .{ .text = "casb w1, w3, [x2]", .code = &.{0x08a1_7c43}, .in = &.{ .{ .x(1), 0x180 }, .{ .x(2), 0x4000_8000 }, .{ .x(3), 0x1234 } }, .out = &.{.{ .x(1), 0x80 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8134 }} },
    .{ .text = "cash w1, w3, [x2]", .code = &.{0x48a1_7c43}, .in = &.{ .{ .x(1), 0x1234 }, .{ .x(2), 0x4000_8000 }, .{ .x(3), 7 } }, .out = &.{.{ .x(1), 0x8180 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8180 }} },
    .{ .text = "casp x4, x5, x6, x7, [x2]", .code = &.{0x4824_7c46}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(4), 0x8786_8584_8382_8180 }, .{ .x(5), 0x8f8e_8d8c_8b8a_8988 }, .{ .x(6), 1 }, .{ .x(7), 2 } }, .out = &.{}, .mem = &.{ .{ 0, 1 }, .{ 8, 2 } } },
    .{ .text = "caspal x4, x5, x6, x7, [x2]", .code = &.{0x4864_fc46}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(4), 0x8786_8584_8382_8180 }, .{ .x(6), 1 }, .{ .x(7), 2 } }, .out = &.{.{ .x(5), 0x8f8e_8d8c_8b8a_8988 }}, .mem = &.{ .{ 0, 0x8786_8584_8382_8180 }, .{ 8, 0x8f8e_8d8c_8b8a_8988 } } },
    .{ .text = "casp w4, w5, w6, w7, [x2]", .code = &.{0x0824_7c46}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(4), 0x8382_8180 }, .{ .x(5), 0x1_8786_8584 }, .{ .x(6), 0x1_0000_0001 }, .{ .x(7), 2 } }, .out = &.{.{ .x(5), 0x8786_8584 }}, .mem = &.{.{ 0, 0x2_0000_0001 }} },
    .{ .text = "caspa w4, w5, w6, w7, [x2]", .code = &.{0x0864_7c46}, .in = &.{ .{ .x(2), 0x4000_8000 }, .{ .x(4), 0x8382_8180 }, .{ .x(6), 1 }, .{ .x(7), 2 } }, .out = &.{.{ .x(5), 0x8786_8584 }}, .mem = &.{.{ 0, 0x8786_8584_8382_8180 }} },
    // FEAT_LRCPC and FEAT_LRCPC2
    .{ .text = "ldapr x0, [x2]", .code = &.{0xf8bf_c040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8786_8584_8382_8180 }} },
    .{ .text = "ldapr w0, [x2]", .code = &.{0xb8bf_c040}, .in = &.{.{ .x(2), 0x4000_8004 }}, .out = &.{.{ .x(0), 0x8786_8584 }} },
    .{ .text = "ldaprh w0, [x2]", .code = &.{0x78bf_c040}, .in = &.{.{ .x(2), 0x4000_8002 }}, .out = &.{.{ .x(0), 0x8382 }} },
    .{ .text = "ldaprb w0, [sp]", .code = &.{0x38bf_c3e0}, .in = &.{.{ .sp, 0x4000_8007 }}, .out = &.{.{ .x(0), 0x87 }} },
    .{ .text = "ldapur x0, [x2, #-256]", .code = &.{0xd950_0040}, .in = &.{.{ .x(2), 0x4000_8108 }}, .out = &.{.{ .x(0), 0x8f8e_8d8c_8b8a_8988 }} },
    .{ .text = "ldapur w0, [x2, #4]", .code = &.{0x9940_4040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8786_8584 }} },
    .{ .text = "ldapurh w0, [x2, #6]", .code = &.{0x5940_6040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x8786 }} },
    .{ .text = "ldapurb w0, [x2, #255]", .code = &.{0x194f_f040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x7f }} },
    .{ .text = "ldapursb x0, [x2]", .code = &.{0x1980_0040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ffff_ffff_ff80 }} },
    .{ .text = "ldapursb w0, [x2, #1]", .code = &.{0x19c0_1040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ff81 }} },
    .{ .text = "ldapursh x0, [x2, #-2]", .code = &.{0x599f_e040}, .in = &.{.{ .x(2), 0x4000_8002 }}, .out = &.{.{ .x(0), 0xffff_ffff_ffff_8180 }} },
    .{ .text = "ldapursh w0, [x2, #2]", .code = &.{0x59c0_2040}, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_8382 }} },
    .{ .text = "ldapursw x0, [sp, #4]", .code = &.{0x9980_43e0}, .in = &.{.{ .sp, 0x4000_8000 }}, .out = &.{.{ .x(0), 0xffff_ffff_8786_8584 }} },
    .{ .text = "stlur x1, [x2, #8]", .code = &.{0xd900_8041}, .in = &.{ .{ .x(1), 0x1122_3344_5566_7788 }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 8, 0x1122_3344_5566_7788 }} },
    .{ .text = "stlur w1, [x2, #4]", .code = &.{0x9900_4041}, .in = &.{ .{ .x(1), 0x1122_3344_5566_7788 }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 0, 0x5566_7788_8382_8180 }} },
    .{ .text = "stlurh w1, [x2, #2]", .code = &.{0x5900_2041}, .in = &.{ .{ .x(1), 0xbbaa }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 0, 0x8786_8584_bbaa_8180 }} },
    .{ .text = "stlurb w1, [x2, #255]", .code = &.{0x190f_f041}, .in = &.{ .{ .x(1), 0x1_23aa }, .{ .x(2), 0x4000_8000 } }, .out = &.{}, .mem = &.{.{ 248, 0xaa7e_7d7c_7b7a_7978 }} },
    // FEAT_DPB: a no-op
    .{ .text = "dc cvap, x2; mov x0, #3", .code = &.{ 0xd50b_7c22, 0xd280_0060 }, .in = &.{.{ .x(2), 0x4000_8000 }}, .out = &.{.{ .x(0), 0x3 }} },
    // sp and xzr
    .{ .text = "mov sp, x1", .code = &.{0x9100_003f}, .in = &.{.{ .x(1), 0x100 }}, .out = &.{.{ .sp, 0x100 }} },
    .{ .text = "add sp, x1, #16", .code = &.{0x9100_403f}, .in = &.{.{ .x(1), 0x100 }}, .out = &.{.{ .sp, 0x110 }} },
    .{ .text = "mov x0, sp", .code = &.{0x9100_03e0}, .in = &.{.{ .sp, 0x1234 }}, .out = &.{.{ .x(0), 0x1234 }} },
    .{ .text = "add x0, sp, x1", .code = &.{0x8b21_63e0}, .in = &.{ .{ .sp, 0x1000 }, .{ .x(1), 0x10 } }, .out = &.{.{ .x(0), 0x1010 }} },
    .{ .text = "sub sp, sp, x1, lsl #4", .code = &.{0xcb21_73ff}, .in = &.{ .{ .sp, 0x1000 }, .{ .x(1), 0x1 } }, .out = &.{.{ .sp, 0xff0 }} },
    .{ .text = "add x0, x1, xzr", .code = &.{0x8b1f_0020}, .in = &.{.{ .x(1), 0x5 }}, .out = &.{.{ .x(0), 0x5 }} },
    .{ .text = "cmn sp, #0", .code = &.{0xb100_03ff}, .in = &.{.{ .sp, 0x0 }}, .out = &.{ .{ .x(0), 0xdead_beef_dead_beef }, .{ .nzcv, 0b0100 << 28 } } },
    .{ .text = "orr sp, x1, #0xff", .code = &.{0xb240_1c3f}, .in = &.{.{ .x(1), 0x100 }}, .out = &.{.{ .sp, 0x1ff }} },
    .{ .text = "add w0, wsp, #1", .code = &.{0x1100_07e0}, .in = &.{.{ .sp, 0xffff_ffff_0000_0005 }}, .out = &.{.{ .x(0), 0x6 }} },
    .{ .text = "mov wsp, w1", .code = &.{0x1100_003f}, .in = &.{.{ .x(1), 0xffff_ffff_1234_5678 }}, .out = &.{.{ .sp, 0x1234_5678 }} },
    .{ .text = "mov x1, xzr", .code = &.{0xaa1f_03e1}, .in = &.{.{ .x(1), 0x5 }}, .out = &.{.{ .x(1), 0x0 }} },
    .{ .text = "adds xzr, x1, #1", .code = &.{0xb100_043f}, .in = &.{.{ .x(1), 0xffff_ffff_ffff_ffff }}, .out = &.{.{ .nzcv, 0b0110 << 28 }} },
    .{ .text = "madd x0, x1, x2, xzr", .code = &.{0x9b02_7c20}, .in = &.{ .{ .x(1), 0x6 }, .{ .x(2), 0x7 } }, .out = &.{.{ .x(0), 0x2a }} },
};

test "branches, loads and stores, SP and XZR" {
    for (program_cases) |c| {
        errdefer std.debug.print("failed: {s}\n", .{c.text});
        const t = try create();
        defer t.destroy(std.testing.allocator);
        for (c.in) |in| t.state.set(in[0], in[1]);
        var want = t.state.regs;
        for (c.out) |out| want[@intFromEnum(out[0])] = out[1];
        load(t, c.code);

        try std.testing.expectEqual(machine.Stop.self_loop, t.run(1000));
        try std.testing.expectEqualSlices(u64, &want, &t.state.regs);
        for (c.mem) |m| {
            try std.testing.expectEqual(m[1], std.mem.readInt(u64, t.ram[data - ram_base + m[0] ..][0..8], .little));
        }
    }
}

const undefined_cases = [_]struct { u32, []const u8 }{
    // Not implemented (later than ARMv8.0 or optional), or not without EL2/EL3.
    .{ 0xd400_0002, "hvc #0" }, // no PSCI handler in the test machine
    .{ 0xd400_0003, "smc #0" },
    .{ 0xd503_30ff, "sb" },
    .{ 0x1ee2_2820, "fadd h0, h1, h2 (FP16)" },
    .{ 0xcec0_8420, "sm4e v0.4s, v1.4s (SM4)" },
    .{ 0xce42_0c20, "sm3ss1 v0.4s, v1.4s, v2.4s, v3.4s (SM3)" },
    .{ 0x4e82_9c20, "usdot v0.4s, v1.16b, v2.16b (I8MM)" },
    .{ 0x6e82_c420, "fcmla v0.4s, v1.4s, v2.4s, #0 (FCMA)" },
    .{ 0xd500_403f, "xaflag (FlagM2)" },
    .{ 0xd500_405f, "axflag (FlagM2)" },
    .{ 0xd50b_7d20, "dc cvadp, x0 (DPB2)" },
    .{ 0xd960_0020, "ldg x0, [x1] (MTE)" },
    .{ 0xd980_0020, "ldapur with size = 11 and opc = 10" },
    .{ 0x99c0_0020, "ldapur with size = 10 and opc = 11" },
    .{ 0xf8a1_c040, "ldapr with Rs = 1" },
    .{ 0x3a00_082f, "setf8 with mask = 15" },
    .{ 0x3a00_882d, "setf8 with bit 15 set" },
    .{ 0xba00_043f, "rmif with bit 4 set" },
    .{ 0x6ec2_8420, "sqrdmlah v0.2d, v1.2d, v2.2d" },
    .{ 0x4e42_8420, "sqrdmlah with U = 0" },
    .{ 0x5e82_9420, "sdot, scalar" },
    .{ 0x4f42_e020, "sdot (by element) with 16-bit groups" },
    .{ 0x4825_7c46, "casp x5, x6, x6, x7, [x2] (odd Rs)" },
    .{ 0x0824_7c47, "casp w4, w5, w7, w8, [x2] (odd Rt)" },
    .{ 0xc8a1_0043, "cas x1, x3, [x2] with Rt2 = 0" },
    .{ 0xf821_9040, "atomic memory operation, o3 = 1 and opc = 001" },
    .{ 0x9ac2_4020, "crc32b with sf = 1" },
    .{ 0x1ac2_4c20, "crc32x with sf = 0" },
    .{ 0x089f_7c20, "stllrb w0, [x1] (v8.1)" },
    .{ 0x7dc0_0020, "ldr h0 with opc = 11" },
    .{ 0x2ee2_8420, "sub v0.1d, v1.1d, v2.1d (size = 3, Q = 0)" },
    .{ 0xd53c_1000, "mrs x0, sctlr_el2" },
    .{ 0xd508_8720 | 4 << 16, "tlbi vae2, x0" },
    .{ 0xd503_201f | 1 << 21, "sysl (hint space with L = 1)" },
    // Unallocated encodings.
    .{ 0x0000_0000, "udf #0" },
    .{ 0x3280_0000, "move wide, opc = 01" },
    .{ 0x1240_0000, "logical immediate, sf = 0 and N = 1" },
    .{ 0x9240_fc00, "logical immediate, all ones" },
    .{ 0x5300_8000, "ubfm w, imms = 32" },
    .{ 0xd300_0000, "ubfm x, N = 0" },
    .{ 0x93e0_0000, "extr, o0 = 1" },
    .{ 0x8bc0_0000, "add shifted, shift = ror" },
    .{ 0x8b22_1400, "add extended, shift = 5" },
    .{ 0x9a00_0400, "adc, bits 15:10 != 0" },
    .{ 0x9a40_0000, "ccmn, S = 0" },
    .{ 0xfa40_0400, "ccmp, o2 = 1" },
    .{ 0x9a80_0800, "csel, op2 = 2" },
    .{ 0x5ac0_0c00, "rev w, opc = 3" },
    .{ 0x9b40_fc00, "smulh, o0 = 1" },
    .{ 0x9b60_0000, "3-source, op31 = 3" },
    .{ 0x1b20_0000, "smaddl, sf = 0" },
    .{ 0xb9c0_0000, "ldr w, opc = 11" },
    .{ 0xf880_0400, "prfm post-index" },
    .{ 0x6900_0000, "stgp" },
    .{ 0xe940_0000, "ldp, opc = 11" },
    .{ 0xd67f_0000, "br, opc = 11" },
    .{ 0x5400_0010, "bc.cond" },
};

/// Points VBAR_EL1 at RAM offset 0x800 and puts `b .` at every synchronous vector.
fn vectors(t: *TestMachine) void {
    t.state.set(.vbar_el1, vbar);
    for ([_]u64{ 0, 0x200, 0x400 }) |offset| {
        std.mem.writeInt(u32, t.ram[vbar - ram_base + offset ..][0..4], b_self, .little);
    }
}

const vbar = ram_base + 0x800;

test "undefined instructions take an Unknown reason exception" {
    for (undefined_cases) |c| {
        errdefer std.debug.print("failed: {s}\n", .{c[1]});
        const t = try create();
        defer t.destroy(std.testing.allocator);
        vectors(t);
        load(t, &.{ 0x9100_0421, c[0] }); // add x1, x1, #1
        const before = t.state.regs;

        try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
        try std.testing.expectEqual(vbar + 0x200, t.state.pc);
        try std.testing.expectEqual(ram_base + 4, t.state.get(.elr_el1));
        try std.testing.expectEqual(0x0200_0000, t.state.get(.esr_el1));
        try std.testing.expectEqual(before[1] + 1, t.state.regs[1]);
        // X2–X30, SP and NZCV.
        try std.testing.expectEqualSlices(u64, before[2..33], t.state.regs[2..33]);
    }
}

test "system registers, SVC and ERET" {
    const t = try create();
    defer t.destroy(std.testing.allocator);
    vectors(t);
    t.state.set(.x(1), 0x1234);
    t.state.set(.sp, 0x4000_f000);
    load(t, &.{
        0xd51b_d041, // msr tpidr_el0, x1
        0xd53b_d040, // mrs x0, tpidr_el0
        0xd538_4242, // mrs x2, currentel
        0xd503_42ff, // msr daifclr, #2
        0xd53b_4223, // mrs x3, daif
        0xd538_00a9, // mrs x9, mpidr_el1
        0xd400_2461, // svc #0x123
    });
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
    try std.testing.expectEqual(0x1234, t.state.regs[0]);
    try std.testing.expectEqual(4, t.state.regs[2]); // EL1
    try std.testing.expectEqual(0x340, t.state.regs[3]); // D, A and F still masked
    try std.testing.expectEqual(1 << 31, t.state.regs[9]);
    try std.testing.expectEqual(vbar + 0x200, t.state.pc);
    try std.testing.expectEqual(0x5600_0123, t.state.get(.esr_el1));
    try std.testing.expectEqual(ram_base + 7 * 4, t.state.get(.elr_el1));
    try std.testing.expectEqual(0x345, t.state.get(.spsr_el1)); // EL1h, I clear
    try std.testing.expectEqual(8, t.state.insns); // and the `b .` at the vector once
    try std.testing.expectEqual(0x4000_f000, t.state.get(.sp));

    // ERET to EL0 at 0x100: `mrs x0, sctlr_el1` is UNDEFINED there and goes to the lower EL
    // vector; then `svc` from EL0.
    const el0 = ram_base + 0x100;
    std.mem.writeInt(u32, t.ram[0x100..][0..4], 0xd538_1000, .little); // mrs x0, sctlr_el1
    std.mem.writeInt(u32, t.ram[0x104..][0..4], 0xd400_0001, .little); // svc #0
    t.state.pc = ram_base + 0x200;
    std.mem.writeInt(u32, t.ram[0x200..][0..4], 0xd69f_03e0, .little); // eret
    t.state.set(.elr_el1, el0);
    t.state.set(.spsr_el1, 0);
    t.state.set(.sp_el0, 0x4000_e000);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
    try std.testing.expectEqual(vbar + 0x400, t.state.pc);
    try std.testing.expectEqual(el0, t.state.get(.elr_el1));
    try std.testing.expectEqual(0x0200_0000, t.state.get(.esr_el1));
    try std.testing.expectEqual(0, t.state.get(.spsr_el1)); // from EL0t, nothing masked
    try std.testing.expectEqual(0x4000_e000, t.state.get(.sp_el0));
    try std.testing.expectEqual(0x4000_f000, t.state.get(.sp));
    // Skip the MRS and return to EL0.
    t.state.pc = ram_base + 0x200;
    t.state.set(.elr_el1, el0 + 4);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
    try std.testing.expectEqual(0x5600_0000, t.state.get(.esr_el1));
    try std.testing.expectEqual(el0 + 8, t.state.get(.elr_el1));
}

test "faulting accesses leave the registers untouched" {
    const t = try create();
    defer t.destroy(std.testing.allocator);
    t.state.set(.x(2), 0x1000);
    t.state.set(.x(3), ram_base + ram_size - 8);
    // add x1, x1, #1; ldr x0, [x2, #8]!
    load(t, &.{ 0x9100_0421, 0xf840_8c40 });
    const before = t.state.regs;
    try std.testing.expectEqual(machine.Stop{ .bus_error = .{ .pc = ram_base + 4, .addr = 0x1008 } }, t.run(100));
    try std.testing.expectEqual(before[1] + 1, t.state.regs[1]);
    try std.testing.expectEqualSlices(u64, before[2..], t.state.regs[2..]);
    try std.testing.expectEqual(sentinel, t.state.regs[0]);

    // ldp x0, x1, [x3]: the first access is in RAM, the second is not.
    t.state.pc = ram_base;
    t.cache.reset();
    load(t, &.{0xa940_0460});
    try std.testing.expectEqual(machine.Stop{ .bus_error = .{ .pc = ram_base, .addr = ram_base + ram_size } }, t.run(100));
    try std.testing.expectEqual(sentinel, t.state.regs[0]);
    try std.testing.expectEqual(before[1] + 1, t.state.regs[1]);
}

test "blocks end after max_block_insns and at page boundaries" {
    const ir = @import("../../ir/ir.zig");
    const t = try create();
    defer t.destroy(std.testing.allocator);
    const add = 0x9100_0400; // add x0, x0, #1
    t.state.regs[0] = 0;
    // 100 adds from the start of RAM, and 4 more that cross into the second page.
    for (0..100) |i| std.mem.writeInt(u32, t.ram[4 * i ..][0..4], add, .little);
    std.mem.writeInt(u32, t.ram[400..][0..4], 0x1400_0000 + (4096 - 8 - 400) / 4, .little); // b 4088
    for (0..4) |i| std.mem.writeInt(u32, t.ram[4088 + 4 * i ..][0..4], add, .little);
    std.mem.writeInt(u32, t.ram[4104..][0..4], b_self, .little);

    try std.testing.expectEqual(machine.Stop.self_loop, t.run(1000));
    try std.testing.expectEqual(104, t.state.regs[0]);
    const ctx: u16 = @bitCast(decode.Context.of(&t.state));
    try std.testing.expectEqual(ir.max_block_insns, t.cache.lookup(ram_base, ctx).?.block.insns);
    try std.testing.expectEqual(2, t.cache.lookup(ram_base + 4088, ctx).?.block.insns);
    try std.testing.expectEqual(3, t.cache.lookup(ram_base + 4096, ctx).?.block.insns); // add, add, b .
}

test "misaligned LSE atomics take an alignment fault, and leave the registers untouched" {
    for ([_]struct { u32, []const u8, u64 }{
        .{ 0xf821_0040, "ldadd x1, x0, [x2]", 4 },
        .{ 0x7821_8040, "swph w1, w0, [x2]", 1 },
        .{ 0xc8a0_7c41, "cas x0, x1, [x2]", 4 },
        .{ 0x0824_7c46, "casp w4, w5, w6, w7, [x2]", 4 },
        .{ 0x4824_7c46, "casp x4, x5, x6, x7, [x2]", 8 },
    }) |c| {
        errdefer std.debug.print("failed: {s}\n", .{c[1]});
        const t = try create();
        defer t.destroy(std.testing.allocator);
        vectors(t);
        t.state.set(.x(2), data + c[2]);
        load(t, &.{c[0]});
        const before = t.state.regs;
        try std.testing.expectEqual(machine.Stop.self_loop, t.run(100));
        try std.testing.expectEqual(vbar + 0x200, t.state.pc);
        try std.testing.expectEqual(ram_base, t.state.get(.elr_el1));
        const esr = t.state.get(.esr_el1);
        try std.testing.expectEqual(0x25, esr >> 26); // a data abort at the same EL
        try std.testing.expectEqual(0x21, esr & 0x3f); // alignment
        try std.testing.expectEqual(data + c[2], t.state.get(.far_el1));
        try std.testing.expectEqualSlices(u64, before[0..31], t.state.regs[0..31]);
        try std.testing.expectEqual(0x8786_8584_8382_8180, std.mem.readInt(u64, t.ram[data - ram_base ..][0..8], .little));
    }
}
