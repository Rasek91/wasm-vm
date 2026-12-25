//! Per-instruction tests of the FP and AdvSIMD instructions (cpu/a64/simd.zig, lower_fp.zig),
//! run on the interpreter like tests.zig. Encodings come from llvm-mc (the `text` of each case);
//! FP results were checked against the host's IEEE arithmetic.

const std = @import("std");
const machine = @import("../../vm/machine.zig");
const TestMachine = machine.TestMachine;
const ram_base = machine.ram_base;
const fp = @import("../fp.zig");

/// A data area in RAM where byte i is 0x80 + i (for 4 KiB).
const data = ram_base + 0x8000;
const ram_size = 0x1_0000;
const b_self = 0x1400_0000; // b .
const vbar = ram_base + 0x800;

/// V1 and V2 before every case (unless the case sets them): bytes 0–15 and 16–31.
const p1: u128 = 0x0f0e_0d0c_0b0a_0908_0706_0504_0302_0100;
const p2: u128 = 0x1f1e_1d1c_1b1a_1918_1716_1514_1312_1110;
/// V0 before every case, so writes that clear the upper half show.
const fill: u128 = 0xa5a5_a5a5_a5a5_a5a5_a5a5_a5a5_a5a5_a5a5;
const nan_d = 0x7ff8_0000_0000_0000;

fn d(x: f64) u128 {
    return @as(u64, @bitCast(x));
}

fn s4(a: f32, b: f32, c: f32, e: f32) u128 {
    return @as(u128, @as(u32, @bitCast(e))) << 96 | @as(u128, @as(u32, @bitCast(c))) << 64 |
        @as(u128, @as(u32, @bitCast(b))) << 32 | @as(u32, @bitCast(a));
}

const Case = struct {
    text: []const u8,
    insn: u32,
    v0: u128 = fill,
    v1: u128 = p1,
    v2: u128 = p2,
    v3: u128 = 0x3333_3333_3333_3333_3333_3333_3333_3333,
    v4: u128 = 0x4444_4444_4444_4444_4444_4444_4444_4444,
    x1: u64 = 0,
    x2: u64 = 0,
    nzcv: u4 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    /// V0 after.
    out: u128,
    /// V1 after, if it changes.
    out1: ?u128 = null,
    x0: ?u64 = null,
    x1_after: ?u64 = null,
    flags: ?u4 = null,
    fpsr_after: u64 = 0,
    fpcr_after: ?u64 = null,
    /// The first 16 bytes at `data` after (a store).
    mem: ?u128 = null,
};

const ioc = fp.ioc;
const ixc = fp.ixc;
const qc = fp.qc;

const cases = [_]Case{
    // Integer vector arithmetic, logic and permutes.
    .{ .text = "add v0.16b, v1.16b, v2.16b", .insn = 0x4e22_8420, .out = 0x2e2c_2a28_2624_2220_1e1c_1a18_1614_1210 },
    .{ .text = "add v0.8b, v1.8b, v2.8b", .insn = 0x0e22_8420, .out = 0x1e1c_1a18_1614_1210 },
    .{ .text = "eor v0.16b, v1.16b, v2.16b", .insn = 0x6e22_1c20, .out = 0x1010_1010_1010_1010_1010_1010_1010_1010 },
    .{ .text = "zip1 v0.16b, v1.16b, v2.16b", .insn = 0x4e02_3820, .out = 0x1707_1606_1505_1404_1303_1202_1101_1000 },
    .{ .text = "uzp1 v0.16b, v1.16b, v2.16b", .insn = 0x4e02_1820, .out = 0x1e1c_1a18_1614_1210_0e0c_0a08_0604_0200 },
    .{ .text = "trn1 v0.16b, v1.16b, v2.16b", .insn = 0x4e02_2820, .out = 0x1e0e_1c0c_1a0a_1808_1606_1404_1202_1000 },
    .{ .text = "ext v0.16b, v1.16b, v2.16b, #3", .insn = 0x6e02_1820, .out = 0x1211_100f_0e0d_0c0b_0a09_0807_0605_0403 },
    .{ .text = "tbl v0.16b, {v2.16b}, v1.16b", .insn = 0x4e01_0040, .out = p2 },
    .{ .text = "tbl v0.16b, {v1.16b}, v2.16b", .insn = 0x4e02_0020, .out = 0 },
    .{ .text = "rev64 v0.16b, v1.16b", .insn = 0x4e20_0820, .out = 0x0809_0a0b_0c0d_0e0f_0001_0203_0405_0607 },
    .{ .text = "cnt v0.16b, v1.16b", .insn = 0x4e20_5820, .out = 0x0403_0302_0302_0201_0302_0201_0201_0100 },
    .{ .text = "movi v0.2d, #0xff00ff00ff00ff00", .insn = 0x6f05_e540, .out = 0xff00_ff00_ff00_ff00_ff00_ff00_ff00_ff00 },
    .{ .text = "dup v0.4s, w1", .insn = 0x4e04_0c20, .x1 = 0x1234_5678, .out = 0x1234_5678_1234_5678_1234_5678_1234_5678 },
    .{ .text = "umov w0, v1.b[5]", .insn = 0x0e0b_3c20, .out = fill, .x0 = 5 },
    .{ .text = "mov x0, v1.d[1]", .insn = 0x4e18_3c20, .out = fill, .x0 = 0x0f0e_0d0c_0b0a_0908 },
    .{ .text = "mov v0.s[1], w1", .insn = 0x4e0c_1c20, .x1 = 0x1234_5678, .out = 0xa5a5_a5a5_a5a5_a5a5_1234_5678_a5a5_a5a5 },
    .{ .text = "ushr v0.4s, v1.4s, #4", .insn = 0x6f3c_0420, .out = 0x00f0_e0d0_00b0_a090_0070_6050_0030_2010 },
    .{ .text = "shl v0.2d, v1.2d, #8", .insn = 0x4f48_5420, .out = 0x0e0d_0c0b_0a09_0800_0605_0403_0201_0000 },
    .{ .text = "sri v0.2d, v1.2d, #8", .insn = 0x6f78_4420, .out = 0xa50f_0e0d_0c0b_0a09_a507_0605_0403_0201 },
    .{ .text = "cmeq v0.16b, v1.16b, v1.16b", .insn = 0x6e21_8c20, .out = std.math.maxInt(u128) },
    .{ .text = "uaddlv h0, v1.16b", .insn = 0x6e30_3820, .out = 0x78 },
    .{ .text = "umull v0.8h, v1.8b, v2.8b", .insn = 0x2e22_c020, .out = 0x00a1_0084_0069_0050_0039_0024_0011_0000 },
    .{ .text = "umlal2 v0.4s, v1.8h, v2.8h", .insn = 0x6e62_8020, .out = 0xa77a_1b49_a721_6ef5_a6d0_d2a9_a688_4665 },
    .{ .text = "xtn v0.8b, v1.8h", .insn = 0x0e21_2820, .out = 0x0e0c_0a08_0604_0200 },
    .{ .text = "uqsub v0.16b, v1.16b, v2.16b", .insn = 0x6e22_2c20, .out = 0, .fpsr_after = qc },
    .{ .text = "sqxtn b0, h1", .insn = 0x5e21_4820, .out = 0x7f, .fpsr_after = qc },
    .{ .text = "mul v0.4s, v1.4s, v2.s[1]", .insn = 0x4fa2_8020, .out = 0x8733_00f0_2e36_5ca0_d539_b850_7c3d_1400 },
    .{ .text = "sshll v0.8h, v1.8b, #0", .insn = 0x0f08_a420, .v1 = 0x9010_fe00_017f_ff80, .out = 0xff90_0010_fffe_0000_0001_007f_ffff_ff80 },
    .{ .text = "addp v0.4s, v1.4s, v2.4s", .insn = 0x4ea2_bc20, .out = 0x3a38_3634_2a28_2624_1a18_1614_0a08_0604 },
    .{ .text = "bsl v0.16b, v1.16b, v2.16b", .insn = 0x6e62_1c20, .out = p2 },
    .{ .text = "smaxv s0, v1.4s", .insn = 0x4eb0_a820, .v1 = 0x8000_0000_0000_0007_ffff_fffd_0000_0005, .out = 7 },

    // Scalar FP.
    .{ .text = "fadd d0, d1, d2", .insn = 0x1e62_2820, .v1 = d(1.0), .v2 = d(2.0), .out = d(3.0) },
    .{ .text = "fmul s0, s1, s2", .insn = 0x1e22_0820, .v1 = 0x3fc0_0000, .v2 = 0x4000_0000, .out = 0x4040_0000 },
    .{ .text = "fdiv d0, d1, d2", .insn = 0x1e62_1820, .v1 = d(1.0), .v2 = d(3.0), .out = 0x3fd5_5555_5555_5555, .fpsr_after = ixc },
    .{ .text = "fsqrt d0, d1", .insn = 0x1e61_c020, .v1 = d(2.0), .out = 0x3ff6_a09e_667f_3bcd, .fpsr_after = ixc },
    .{ .text = "fmadd d0, d1, d2, d1", .insn = 0x1f42_0420, .v1 = d(1.0), .v2 = d(2.0), .out = d(3.0) },
    .{ .text = "fcmp d1, d2", .insn = 0x1e62_2020, .v1 = d(1.0), .v2 = d(2.0), .out = fill, .flags = 0b1000 },
    .{ .text = "fcmp d1, #0.0", .insn = 0x1e60_2028, .v1 = d(1.0), .out = fill, .flags = 0b0010 },
    .{ .text = "fcmp d1, d2 (unordered)", .insn = 0x1e62_2020, .v1 = nan_d, .v2 = d(2.0), .out = fill, .flags = 0b0011 },
    .{ .text = "fcvtzs w0, d1", .insn = 0x1e78_0020, .v1 = d(-1.5), .out = fill, .x0 = 0xffff_ffff, .fpsr_after = ixc },
    .{ .text = "scvtf d0, x1", .insn = 0x9e62_0020, .x1 = @bitCast(@as(i64, -3)), .out = d(-3.0) },
    .{ .text = "fcvt s0, d1", .insn = 0x1e62_4020, .v1 = d(1.0), .out = 0x3f80_0000 },
    .{ .text = "frintn d0, d1", .insn = 0x1e64_4020, .v1 = d(2.5), .out = d(2.0) },
    .{ .text = "frinta d0, d1", .insn = 0x1e66_4020, .v1 = d(2.5), .out = d(3.0) },
    .{ .text = "fmov d0, #-1.25", .insn = 0x1e7e_9000, .out = d(-1.25) },
    .{ .text = "fmov x0, d1", .insn = 0x9e66_0020, .out = fill, .x0 = 0x0706_0504_0302_0100 },
    .{ .text = "fmaxnm d0, d1, d2", .insn = 0x1e62_6820, .v1 = nan_d, .v2 = d(2.0), .out = d(2.0) },
    .{ .text = "fadd d0, d1, d2 (signalling NaN)", .insn = 0x1e62_2820, .v1 = 0x7ff0_0000_0000_0001, .v2 = d(2.0), .out = 0x7ff8_0000_0000_0001, .fpsr_after = ioc },
    .{ .text = "fadd d0, d1, d2 (FPCR.DN)", .insn = 0x1e62_2820, .v1 = 0x7ff8_0000_0000_0123, .v2 = d(2.0), .fpcr = fp.fpcr_dn, .out = nan_d },
    .{ .text = "fadd s0, s1, s2 (FPCR.RMode = RP)", .insn = 0x1e22_2820, .v1 = 0x3f80_0000, .v2 = 0x3080_0000, .fpcr = 1 << 22, .out = 0x3f80_0001, .fpsr_after = ixc },
    .{ .text = "fadd s0, s1, s2 (RN)", .insn = 0x1e22_2820, .v1 = 0x3f80_0000, .v2 = 0x3080_0000, .out = 0x3f80_0000, .fpsr_after = ixc },
    .{ .text = "fcsel d0, d1, d2, eq", .insn = 0x1e62_0c20, .v1 = d(1.0), .v2 = d(2.0), .nzcv = 0b0100, .out = d(1.0) },
    .{ .text = "fccmp d1, d2, #5, ne (Z set)", .insn = 0x1e62_1425, .v1 = d(1.0), .v2 = d(2.0), .nzcv = 0b0100, .out = fill, .flags = 0b0101 },
    .{ .text = "fccmp d1, d2, #5, ne (Z clear)", .insn = 0x1e62_1425, .v1 = d(1.0), .v2 = d(2.0), .out = fill, .flags = 0b1000 },
    .{ .text = "frecpe s0, s1", .insn = 0x5ea1_d820, .v1 = 0x4000_0000, .out = 0x3eff_8000 },

    // Vector FP.
    .{ .text = "fadd v0.4s, v1.4s, v2.4s", .insn = 0x4e22_d420, .v1 = s4(1, 2, 3, 4), .v2 = s4(0.5, 0.5, 0.5, 0.5), .out = s4(1.5, 2.5, 3.5, 4.5) },
    .{ .text = "fcvtzu v0.4s, v1.4s, #8", .insn = 0x6f38_fc20, .v1 = s4(1, 2.5, -1, 1e10), .out = 0xffff_ffff_0000_0000_0000_0280_0000_0100, .fpsr_after = ioc },
    .{ .text = "fcvtn v0.4h, v1.4s", .insn = 0x0e21_6820, .v1 = s4(1, 2, -0.5, 65504), .out = 0x7bff_b800_4000_3c00 },
    .{ .text = "fcvtl v0.2d, v1.2s", .insn = 0x0e61_7820, .v1 = s4(1, -2, 0, 0), .out = d(-2.0) << 64 | d(1.0) },

    // Status registers.
    .{ .text = "mrs x0, fpsr", .insn = 0xd53b_4420, .fpsr = 0x0800_0010, .out = fill, .x0 = 0x0800_0010, .fpsr_after = 0x0800_0010 },
    .{ .text = "msr fpcr, x1", .insn = 0xd51b_4401, .x1 = 0xffff_ffff, .out = fill, .fpcr_after = 0x07c0_0000 },

    // Loads and stores (X1 = `data`).
    .{ .text = "ldr q0, [x1]", .insn = 0x3dc0_0020, .x1 = data, .out = 0x8f8e_8d8c_8b8a_8988_8786_8584_8382_8180 },
    .{ .text = "ldr d0, [x1, x2, lsl #3]", .insn = 0xfc62_7820, .x1 = data, .x2 = 1, .out = 0x8f8e_8d8c_8b8a_8988 },
    .{ .text = "ld2 {v0.16b, v1.16b}, [x1]", .insn = 0x4c40_8020, .x1 = data, .out = 0x9e9c_9a98_9694_9290_8e8c_8a88_8684_8280, .out1 = 0x9f9d_9b99_9795_9391_8f8d_8b89_8785_8381 },
    .{ .text = "ld3 {v0.8b, v1.8b, v2.8b}, [x1]", .insn = 0x0c40_4020, .x1 = data, .out = 0x9592_8f8c_8986_8380, .out1 = 0x9693_908d_8a87_8481 },
    .{ .text = "ld4 {v0.4s-v3.4s}, [x1], #64", .insn = 0x4cdf_0820, .x1 = data, .out = 0xb3b2_b1b0_a3a2_a1a0_9392_9190_8382_8180, .out1 = 0xb7b6_b5b4_a7a6_a5a4_9796_9594_8786_8584, .x1_after = data + 64 },
    .{ .text = "ld1 {v0.b}[3], [x1]", .insn = 0x0d40_0c20, .x1 = data, .out = 0xa5a5_a5a5_a5a5_a5a5_a5a5_a5a5_80a5_a5a5 },
    .{ .text = "ld1r {v0.8h}, [x1]", .insn = 0x4d40_c420, .x1 = data, .out = 0x8180_8180_8180_8180_8180_8180_8180_8180 },
    .{ .text = "st1 {v1.d}[1], [x1]", .insn = 0x4d00_8421, .x1 = data, .out = fill, .mem = 0x8f8e_8d8c_8b8a_8988_0f0e_0d0c_0b0a_0908 },
    .{ .text = "st2 {v1.4s, v2.4s}, [x1]", .insn = 0x4c00_8821, .x1 = data, .out = fill, .mem = 0x1716_1514_0706_0504_1312_1110_0302_0100 },
    .{ .text = "st4 {v1.b-v4.b}[15], [x1]", .insn = 0x4d20_3c21, .x1 = data, .out = fill, .mem = 0x8f8e_8d8c_8b8a_8988_8786_8584_4433_1f0f },
    .{ .text = "stp q1, q2, [x1, #-32]!", .insn = 0xadbf_0821, .x1 = data + 32, .out = fill, .mem = p1, .x1_after = data },
    .{ .text = "str s1, [x1], #4", .insn = 0xbc00_4421, .x1 = data, .out = fill, .mem = 0x8f8e_8d8c_8b8a_8988_8786_8584_0302_0100, .x1_after = data + 4 },
    // The Cryptographic Extension. AES: FIPS-197 C.1's first round (the state in byte order:
    // input ^ key, SubBytes and ShiftRows, MixColumns; the inverse cipher's InvShiftRows and
    // InvSubBytes); the others with values from cpu/a64/crypto.zig, which its tests check
    // against FIPS 180 and std.crypto.
    .{ .text = "aese v0.16b, v1.16b", .insn = 0x4e28_4820, .v0 = 0xffee_ddcc_bbaa_9988_7766_5544_3322_1100, .out = 0xe7d0_caba_51b7_70cd_04e1_6009_8ce0_5363 },
    .{ .text = "aesmc v0.16b, v1.16b", .insn = 0x4e28_6820, .v1 = 0xe7d0_caba_51b7_70cd_04e1_6009_8ce0_5363, .out = 0x1af9_b91d_293b_bef7_92bc_f557_1564_725f },
    .{ .text = "aesd v0.16b, v1.16b", .insn = 0x4e28_5820, .v0 = 0x9ff5_9f3d_0b10_ca2b_274e_ef89_a7fd_d57a, .v1 = 0, .out = 0x89b6_108b_6e21_610b_9e77_b5f2_3d7c_6ebd },
    .{ .text = "aesimc v0.16b, v1.16b", .insn = 0x4e28_7820, .v1 = 0x1af9_b91d_293b_bef7_92bc_f557_1564_725f, .out = 0xe7d0_caba_51b7_70cd_04e1_6009_8ce0_5363 },
    .{ .text = "pmull v0.1q, v1.1d, v2.1d", .insn = 0x0ee2_e020, .out = 0x0065_1054_0021_1010_0075_1044_0031_1000 },
    .{ .text = "pmull2 v0.1q, v1.2d, v2.2d", .insn = 0x4ee2_e020, .out = 0x00a5_1094_00e1_10d0_00b5_1084_00f1_10c0 },
    .{ .text = "sha1c q0, s1, v2.4s", .insn = 0x5e02_0020, .out = 0x5c1b_9b1a_3aea_9a42_9f76_4943_bf9b_b861 },
    .{ .text = "sha1p q0, s1, v2.4s", .insn = 0x5e02_1020, .out = 0x5c1b_9b1a_0cfc_ac54_af84_552c_7f92_6f3d },
    .{ .text = "sha1m q0, s1, v2.4s", .insn = 0x5e02_2020, .out = 0x5c1b_9b1a_1c0b_bb63_3006_d9b4_018e_a613 },
    .{ .text = "sha1su0 v0.4s, v1.4s, v2.4s", .insn = 0x5e02_3020, .out = 0xbdbd_bdbd_bdbd_bdbd_1716_1514_1312_1110 },
    .{ .text = "sha1h s0, s1", .insn = 0x5e28_0820, .out = 0x00c0_8040 },
    .{ .text = "sha1su1 v0.4s, v1.4s", .insn = 0x5e28_1820, .out = 0xc1c5_c9cd_5557_5153_5d5f_595b_4547_4143 },
    .{ .text = "sha256h q0, q1, v2.4s", .insn = 0x5e02_4020, .out = 0x46af_87e0_d5d9_a8da_c707_3bb8_0160_50d3 },
    .{ .text = "sha256h2 q0, q1, v2.4s", .insn = 0x5e02_5020, .out = 0x5e5c_5a56_ab0a_fb33_0417_f5bd_6a5a_c2de },
    .{ .text = "sha256su0 v0.4s, v1.4s", .insn = 0x5e28_2820, .out = 0x25cb_ea87_dc3c_3c3b_dc3c_3c3b_dc3c_3c3b },
    .{ .text = "sha256su1 v0.4s, v1.4s, v2.4s", .insn = 0x5e02_6020, .out = 0x7ab7_fdde_cc89_87ad_7dd9_fa98_fc55_7311 },
    .{ .text = "sha512h q0, q1, v2.2d", .insn = 0xce62_8020, .out = 0x18d7_a15d_27e0_8c45_9f50_47bc_df87_1262 },
    .{ .text = "sha512h2 q0, q1, v2.2d", .insn = 0xce62_8420, .out = 0xda7f_6c21_0d42_aee3_9a24_8392_5795_a675 },
    .{ .text = "sha512su0 v0.2d, v1.2d", .insn = 0xcec0_8020, .out = 0xa92f_ae32_b329_ac28_1be1_e1e1_e1e1_e1e1 },
    .{ .text = "sha512su1 v0.2d, v1.2d, v2.2d", .insn = 0xce62_8820, .out = 0xfe31_1477_6a9d_9fc2_34c7_eb8e_8174_3719 },
    .{ .text = "eor3 v0.16b, v1.16b, v2.16b, v3.16b", .insn = 0xce02_0c20, .out = 0x2323_2323_2323_2323_2323_2323_2323_2323 },
    .{ .text = "bcax v0.16b, v1.16b, v2.16b, v4.16b", .insn = 0xce22_1020, .out = 0x1414_1414_1010_1010_1414_1414_1010_1010 },
    .{ .text = "rax1 v0.2d, v1.2d, v2.2d", .insn = 0xce62_8c20, .out = 0x3132_3734_3d3e_3b38_292a_2f2c_2526_2320 },
    .{ .text = "xar v0.2d, v1.2d, v2.2d, #10", .insn = 0xce82_2820, .out = 0x0404_0404_0404_0404_0404_0404_0404_0404 },
    // The rounding doubling multiply-accumulates (FEAT_RDM) and the dot products (FEAT_DotProd),
    // on corner cases and random values; the results are from a model of the Arm ARM's
    // pseudocode in arbitrary-precision integers, written apart from cpu/a64/simd.zig.
    .{ .text = "sqrdmlah v0.8h, v1.8h, v2.8h", .insn = 0x6e42_8420, .v0 = 0xc000_ffff_4000_ffff_c000_c000_7fff_7fff, .v1 = 0x8000_8000_06c9_7fff_7fff_0000_ffff_7fff, .v2 = 0x1_d7ee_0001_c000_9bfa_8000_4000_c000, .out = 0xbfff_2811_4000_c000_8000_c000_7fff_4000, .fpsr_after = qc },
    .{ .text = "sqrdmlah v0.4h, v1.4h, v2.4h", .insn = 0x2e42_8420, .v0 = 0x1_4000_8000_8000_4000_c000_d28d_0000, .v1 = 0x7fff_0001_0000_8000_c8bf_ffff_8000_6245, .v2 = 0xa2ec_0000_ffff_7fff_8000_7fff_ffff_8000, .out = 0x7741_bfff_d28e_9dbb },
    .{ .text = "sqrdmlah v0.4s, v1.4s, v2.4s", .insn = 0x6e82_8420, .v0 = 0x4000_0000_c000_0000_0000_0001_8000_0000, .v1 = 0x8000_0000_ffff_ffff_7fff_ffff_4000_0000, .v2 = 0x57f4_9922_0000_0000_ffff_ffff_c000_0000, .out = 0xe80b_66de_c000_0000_0000_0000_8000_0000, .fpsr_after = qc },
    .{ .text = "sqrdmlah v0.2s, v1.2s, v2.2s", .insn = 0x2e82_8420, .v0 = 0xffff_ffff_0000_0001_38d9_8a7f_8000_0000, .v1 = 0x1_c000_0000_ffff_ffff_7fff_ffff, .v2 = 0x7fff_ffff_0000_0000_ffff_ffff_c000_0000, .out = 0x38d9_8a7f_8000_0000, .fpsr_after = qc },
    .{ .text = "sqrdmlah h0, h1, h2", .insn = 0x7e42_8420, .v0 = 0x8000_ae0f_ffff_8000_4000_0000_0000_c000, .v1 = 0x6459_4000_7fff_7fff_c000_c000_ffff, .v2 = 0xffff_0001_0000_7fff_4000_c000_8000_c000, .out = 0xc001 },
    .{ .text = "sqrdmlah s0, s1, s2", .insn = 0x7e82_8420, .v0 = 0x1_c000_0000_7fff_ffff_ffff_ffff, .v1 = 0x1_7fff_ffff_0000_0000_0000_0000, .v2 = 0xc000_0000_8000_0000_7fff_ffff_c000_0000, .out = 0xffff_ffff },
    .{ .text = "sqrdmlah v0.8h, v1.8h, v2.h[7]", .insn = 0x6f72_d820, .v0 = 0xef67_8530_deeb_cb16_64c5_776b_6271_ee4a, .v1 = 0x9a9c_3bc2_bf6b_15a1_66b2_6c85_b8fb_eea8, .v2 = 0x5695_620e_7152_8607_fbdf_bdf8_1f1c_d714, .out = 0xaad2_ad9c_b33c_d9b7_7fff_7fff_3267_e28f, .fpsr_after = qc },
    .{ .text = "sqrdmlah v0.2s, v1.2s, v2.s[3]", .insn = 0x2fa2_d820, .v0 = 0xef67_8530_deeb_cb16_64c5_776b_6271_ee4a, .v1 = 0x9a9c_3bc2_bf6b_15a1_66b2_6c85_b8fb_eea8, .v2 = 0x5695_620e_7152_8607_fbdf_bdf8_1f1c_d714, .out = 0x7fff_ffff_3268_5180, .fpsr_after = qc },
    .{ .text = "sqrdmlah h0, h1, v2.h[2]", .insn = 0x7f62_d020, .v0 = 0xef67_8530_deeb_cb16_64c5_776b_6271_ee4a, .v1 = 0x9a9c_3bc2_bf6b_15a1_66b2_6c85_b8fb_eea8, .v2 = 0x5695_620e_7152_8607_fbdf_bdf8_1f1c_d714, .out = 0xf73c },
    .{ .text = "sqrdmlah s0, s1, v2.s[1]", .insn = 0x7fa2_d020, .v0 = 0xef67_8530_deeb_cb16_64c5_776b_6271_ee4a, .v1 = 0x9a9c_3bc2_bf6b_15a1_66b2_6c85_b8fb_eea8, .v2 = 0x5695_620e_7152_8607_fbdf_bdf8_1f1c_d714, .out = 0x64bb_f47c },
    .{ .text = "sqrdmlsh v0.8h, v1.8h, v2.8h", .insn = 0x6e42_8c20, .v0 = 0x34cb_0000_0001_c000_4000_e67d_4000_6180, .v1 = 0x1_c000_4000_c000_4000_c000_4000_ffff, .v2 = 0x8000_8000_8000_0000_7fff_ffff_c000_39b0, .out = 0x34cc_c000_4001_c000_0001_e67d_6000_6180 },
    .{ .text = "sqrdmlsh v0.4h, v1.4h, v2.4h", .insn = 0x2e42_8c20, .v0 = 0x8000_8000_42d7_0001_8000_8000_c29c_0001, .v1 = 0xc000_8000_c000_7fff_4000_7fff_4134_4000, .v2 = 0x8000_65f0_94ae_8000_8000_5946_8000_7fff, .out = 0xc000_8000_03d0_c002, .fpsr_after = qc },
    .{ .text = "sqrdmlsh v0.4s, v1.4s, v2.4s", .insn = 0x6e82_8c20, .v0 = 0x96c3_b604_7fff_ffff_7fff_ffff_8000_0000, .v1 = 0x8175_82f4_d1ff_aed8_7fff_ffff_ffff_ffff, .v2 = 0x4fb3_0c94_c000_0000_7fff_ffff_7fff_ffff, .out = 0xe58e_314c_68ff_d76b_0000_0001_8000_0001 },
    .{ .text = "sqrdmlsh v0.2s, v1.2s, v2.2s", .insn = 0x2e82_8c20, .v0 = 0x7fff_ffff_4000_0000_0000_0001_8000_0000, .v1 = 0x1341_2a4e_0000_0000_4000_0000_0000_0000, .v2 = 0x8000_0000_8000_0000_7fff_ffff_8000_0000, .out = 0xc000_0002_8000_0000 },
    .{ .text = "sqrdmlsh h0, h1, h2", .insn = 0x7e42_8c20, .v0 = 0x3e8b_0001_0001_c000_7fff_0001_c000_0000, .v1 = 0x8000_8000_0001_c000_0000_8000_0000, .v2 = 0x8000_c000_ffff_ffff_8000_c000_ffff_c000, .out = 0 },
    .{ .text = "sqrdmlsh s0, s1, s2", .insn = 0x7e82_8c20, .v0 = 0x7fff_ffff_8000_0000_4000_0000_ffff_ffff, .v1 = 0xffff_ffff_0000_0000_ffff_ffff_ffff_ffff, .v2 = 0x4000_0000_c000_0000_c000_0000_bb87_05c6, .out = 0xffff_fffe },
    .{ .text = "sqrdmlsh v0.8h, v1.8h, v2.h[7]", .insn = 0x6f72_f820, .v0 = 0xc1df_db3b_c372_3665_a6d6_2aac_f9fa_393a, .v1 = 0xbfef_d410_c9d8_7c81_a379_da46_34f2_77ce, .v2 = 0xbeab_8a09_970d_d583_90e3_b5f4_e367_c386, .out = 0xa12c_c4ce_a7ce_75f1_8000_176a_1500_7660, .fpsr_after = qc },
    .{ .text = "sqrdmlsh v0.2s, v1.2s, v2.s[3]", .insn = 0x2fa2_f820, .v0 = 0xc1df_db3b_c372_3665_a6d6_2aac_f9fa_393a, .v1 = 0xbfef_d410_c9d8_7c81_a379_da46_34f2_77ce, .v2 = 0xbeab_8a09_970d_d583_90e3_b5f4_e367_c386, .out = 0x8000_0000_1500_49fb, .fpsr_after = qc },
    .{ .text = "sqrdmlsh h0, h1, v2.h[2]", .insn = 0x7f62_f020, .v0 = 0xc1df_db3b_c372_3665_a6d6_2aac_f9fa_393a, .v1 = 0xbfef_d410_c9d8_7c81_a379_da46_34f2_77ce, .v2 = 0xbeab_8a09_970d_d583_90e3_b5f4_e367_c386, .out = 0x7e88 },
    .{ .text = "sqrdmlsh s0, s1, v2.s[1]", .insn = 0x7fa2_f020, .v0 = 0xc1df_db3b_c372_3665_a6d6_2aac_f9fa_393a, .v1 = 0xbfef_d410_c9d8_7c81_a379_da46_34f2_77ce, .v2 = 0xbeab_8a09_970d_d583_90e3_b5f4_e367_c386, .out = 0x27f0_30ca },
    .{ .text = "sdot v0.4s, v1.16b, v2.16b", .insn = 0x4e82_9420, .out = 0xa5a5_abe3_a5a5_a973_a5a5_a783_a5a5_a613 },
    .{ .text = "sdot v0.4s, v1.16b, v2.16b", .insn = 0x4e82_9420, .v0 = 0x4e8a_9519_a70d_b973_b51e_72ed_9497_5189, .v1 = 0x9feb_80a5_da08_bbc9_8610_41c4_3ee6_27a0, .v2 = 0xf577_b1f7_fa20_9b3b_9ce3_1064_6d0d_8292, .out = 0x4e8a_ba34_a70d_c9e3_b51e_8d65_9497_80ab },
    .{ .text = "sdot v0.4s, v1.16b, v2.16b", .insn = 0x4e82_9420, .v0 = 0, .v1 = 0x8080_8080_8080_8080_8080_8080_8080_8080, .v2 = 0x8080_8080_8080_8080_8080_8080_8080_8080, .out = 0x1_0000_0001_0000_0001_0000_0001_0000 },
    .{ .text = "sdot v0.2s, v1.8b, v2.8b", .insn = 0x0e82_9420, .v0 = 0x4e8a_9519_a70d_b973_b51e_72ed_9497_5189, .v1 = 0x9feb_80a5_da08_bbc9_8610_41c4_3ee6_27a0, .v2 = 0xf577_b1f7_fa20_9b3b_9ce3_1064_6d0d_8292, .out = 0xb51e_8d65_9497_80ab },
    .{ .text = "sdot v0.4s, v1.16b, v2.4b[3]", .insn = 0x4fa2_e820, .v0 = 0x4e8a_9519_a70d_b973_b51e_72ed_9497_5189, .v1 = 0x9feb_80a5_da08_bbc9_8610_41c4_3ee6_27a0, .v2 = 0xf577_b1f7_fa20_9b3b_9ce3_1064_6d0d_8292, .out = 0x4e8a_ba34_a70d_d607_b51e_6da8_9497_3a20 },
    .{ .text = "sdot v0.2s, v1.8b, v2.4b[2]", .insn = 0x0f82_e820, .v0 = 0x4e8a_9519_a70d_b973_b51e_72ed_9497_5189, .v1 = 0x9feb_80a5_da08_bbc9_8610_41c4_3ee6_27a0, .v2 = 0xf577_b1f7_fa20_9b3b_9ce3_1064_6d0d_8292, .out = 0xb51e_5050_9497_2752 },
    .{ .text = "udot v0.4s, v1.16b, v2.16b", .insn = 0x6e82_9420, .out = 0xa5a5_abe3_a5a5_a973_a5a5_a783_a5a5_a613 },
    .{ .text = "udot v0.4s, v1.16b, v2.16b", .insn = 0x6e82_9420, .v0 = 0xabcb_0544_7eb2_d477_91e1_69bd_8e9c_80e9, .v1 = 0x7bad_f9c3_fa88_74b3_a1aa_0cd8_ad9a_db85, .v2 = 0xee6d_d355_5fd0_02e6_a3b1_2054_a26b_0d43, .out = 0xabcc_cf41_7eb4_4177_91e2_8e2a_8e9d_5caf },
    .{ .text = "udot v0.4s, v1.16b, v2.16b", .insn = 0x6e82_9420, .v0 = 0, .v1 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff, .v2 = 0xffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff, .out = 0x3_f804_0003_f804_0003_f804_0003_f804 },
    .{ .text = "udot v0.2s, v1.8b, v2.8b", .insn = 0x2e82_9420, .v0 = 0xabcb_0544_7eb2_d477_91e1_69bd_8e9c_80e9, .v1 = 0x7bad_f9c3_fa88_74b3_a1aa_0cd8_ad9a_db85, .v2 = 0xee6d_d355_5fd0_02e6_a3b1_2054_a26b_0d43, .out = 0x91e2_8e2a_8e9d_5caf },
    .{ .text = "udot v0.4s, v1.16b, v2.4b[3]", .insn = 0x6fa2_e820, .v0 = 0xabcb_0544_7eb2_d477_91e1_69bd_8e9c_80e9, .v1 = 0x7bad_f9c3_fa88_74b3_a1aa_0cd8_ad9a_db85, .v2 = 0xee6d_d355_5fd0_02e6_a3b1_2054_a26b_0d43, .out = 0xabcc_cf41_7eb4_91d6_91e2_9969_8e9e_43fb },
    .{ .text = "udot v0.2s, v1.8b, v2.4b[2]", .insn = 0x2f82_e820, .v0 = 0xabcb_0544_7eb2_d477_91e1_69bd_8e9c_80e9, .v1 = 0x7bad_f9c3_fa88_74b3_a1aa_0cd8_ad9a_db85, .v2 = 0xee6d_d355_5fd0_02e6_a3b1_2054_a26b_0d43, .out = 0x91e2_f1c4_8e9d_b770 },
};

fn create() !*TestMachine {
    const t = try TestMachine.create(std.testing.allocator, ram_size);
    for (t.ram[data - ram_base ..][0..4096], 0..) |*p, i| p.* = @truncate(0x80 + i);
    return t;
}

fn load(t: *TestMachine, code: []const u32) void {
    for (code, 0..) |word, i| std.mem.writeInt(u32, t.ram[4 * i ..][0..4], word, .little);
    std.mem.writeInt(u32, t.ram[4 * code.len ..][0..4], b_self, .little);
}

test "FP and AdvSIMD instructions" {
    for (cases) |c| {
        errdefer std.debug.print("failed: {s}\n", .{c.text});
        const t = try create();
        defer t.destroy(std.testing.allocator);
        const s = &t.state;
        s.set(.cpacr_el1, 3 << 20);
        s.v[0] = c.v0;
        s.v[1] = c.v1;
        s.v[2] = c.v2;
        s.v[3] = c.v3;
        s.v[4] = c.v4;
        s.regs[0] = 0xdead_beef_dead_beef;
        s.regs[1] = c.x1;
        s.regs[2] = c.x2;
        s.set(.nzcv, @as(u64, c.nzcv) << 28);
        s.set(.fpcr, c.fpcr);
        s.set(.fpsr, c.fpsr);
        load(t, &.{c.insn});

        try std.testing.expectEqual(machine.Stop.self_loop, t.run(10));
        try std.testing.expectEqual(ram_base + 4, s.pc);
        try std.testing.expectEqual(c.out, s.v[0]);
        if (c.out1) |v| try std.testing.expectEqual(v, s.v[1]);
        try std.testing.expectEqual(c.x0 orelse 0xdead_beef_dead_beef, s.regs[0]);
        if (c.x1_after) |v| try std.testing.expectEqual(v, s.regs[1]);
        try std.testing.expectEqual(@as(u64, c.flags orelse c.nzcv) << 28, s.get(.nzcv));
        try std.testing.expectEqual(c.fpsr_after, s.get(.fpsr));
        if (c.fpcr_after) |v| try std.testing.expectEqual(v, s.get(.fpcr));
        if (c.mem) |v| try std.testing.expectEqual(v, std.mem.readInt(u128, t.ram[data - ram_base ..][0..16], .little));
    }
}

test "CPACR_EL1.FPEN traps FP and AdvSIMD instructions" {
    const t = try create();
    defer t.destroy(std.testing.allocator);
    const s = &t.state;
    // The vectors: `b .` everywhere.
    for (0..16) |k| std.mem.writeInt(u32, t.ram[0x800 + 0x80 * k ..][0..4], b_self, .little);
    s.set(.vbar_el1, vbar);
    s.v[1] = d(1.0);
    s.v[2] = d(2.0);
    s.regs[1] = 3 << 20;
    load(t, &.{
        0x1e62_2820, // fadd d0, d1, d2: traps
        0xd518_1041, // msr cpacr_el1, x1
        0x1e62_2820, // fadd d0, d1, d2
    });
    for ([_]u32{ 0x1e62_2820, 0x3dc0_0020, 0xd53b_4420 }) |insn| { // fadd, ldr q0, [x1], mrs x0, fpsr
        std.mem.writeInt(u32, t.ram[0..4], insn, .little);
        t.cache.reset();
        s.pc = ram_base;
        s.set(.cpacr_el1, 1 << 20); // EL1 only: still traps at EL0, not here
        s.el = 0;
        s.spsel = 0;
        try std.testing.expectEqual(machine.Stop.self_loop, t.run(10));
        try std.testing.expectEqual(vbar + 0x400, s.pc);
        try std.testing.expectEqual(ram_base, s.get(.elr_el1));
        try std.testing.expectEqual(0x1fe0_0000, s.get(.esr_el1));
    }
    std.mem.writeInt(u32, t.ram[0..4], 0x1e62_2820, .little);
    t.cache.reset();
    s.pc = ram_base;
    s.set(.cpacr_el1, 0);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(10));
    try std.testing.expectEqual(vbar + 0x200, s.pc);
    try std.testing.expectEqual(0x1fe0_0000, s.get(.esr_el1));
    // Enabled from EL1: the next FP instruction runs.
    s.pc = ram_base + 4;
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(10));
    try std.testing.expectEqual(ram_base + 12, s.pc);
    try std.testing.expectEqual(d(3.0), s.v[0]);
}
