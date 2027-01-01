//! Per-instruction tests of the FP and AdvSIMD instructions (cpu/a64/simd.zig, lower_fp.zig),
//! run on the interpreter like tests.zig. Encodings come from llvm-mc (the `text` of each case);
//! FP results were checked against the host's IEEE arithmetic, and those of the later extensions
//! (half precision, complex numbers, JavaScript's conversion) come from an exact model apart.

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

    // Half precision (FEAT_FP16): three same.
    .{ .text = "fadd v0.8h, v1.8h, v2.8h", .insn = 0x4e42_1420, .v1 = 0xcf9f_c514_b268_fc00_4581_0400_5640_3c00, .v2 = 0x5640_4804_c500_ba2c_5640_cc0a_4868_3c00, .fpcr = fp.fpcr_fz16, .out = 0x5458_41e8_c533_fc00_5698_cc0a_56cd_4000, .fpsr_after = ixc },
    .{ .text = "fadd h0, h1, h2", .insn = 0x1ee2_2820, .v1 = 0x4e52_3f1e_7bff_37e8_be67_4c77_c3a2_b702, .v2 = 0x4340_fc00_c5e6_bad2_c253_c500_4931_b957, .fpcr = fp.fpcr_fz, .out = 0xbc6c },
    .{ .text = "fsub v0.4h, v1.4h, v2.4h", .insn = 0x0ec2_1420, .v1 = 0x316c_0001_0400_5640_3639_7c00_7e01_7c00, .v2 = 0x400_3eba_37e2_fe02_3fd2_4c93_c234_cdeb, .fpcr = 2 << 22, .out = 0xbe44_7c00_7e01_7c00, .fpsr_after = ixc },
    .{ .text = "fsub v0.8h, v1.8h, v2.8h", .insn = 0x4ec2_1420, .v1 = 0x37a4_cd82_7bff_0000_83ff_bc00_4685_2e66, .v2 = 0x3e00_4100_4100_7c00_3e0a_cf79_32ef_5640, .fpcr = 2 << 22, .out = 0xbc17_ce22_7bfe_fc00_be0b_4f39_464d_d63f, .fpsr_after = ixc },
    .{ .text = "fsub h0, h1, h2", .insn = 0x1ee2_3820, .v1 = 0xc4c1_4676_c77a_cd42_c0dd_ca1b_fc00_fe02, .v2 = 0x4a7b_c1b0_3f00_b308_0001_fd04_b893_bbf0, .fpcr = fp.fpcr_fz16, .out = 0xfe02 },
    .{ .text = "fmul v0.4h, v1.4h, v2.4h", .insn = 0x2e42_1c20, .v1 = 0x48e2_ba47_fbff_8000_5640_fe02_b82e_0400, .v2 = 0xb1e1_83ff_4595_83ff_bc00_30cf_83ff_432c, .fpcr = 3 << 22, .out = 0xd640_fe02_0216_0b2c, .fpsr_after = fp.ufc | ixc },
    .{ .text = "fmul v0.8h, v1.8h, v2.8h", .insn = 0x6e42_1c20, .v1 = 0x7bff_38ec_4f79_4100_45db_4100_bc00_7c00, .v2 = 0x3ba5_2e66_b166_c4af_bf26_7c00_7e01_40b6, .fpcr = fp.fpcr_fz, .out = 0x7ba4_2be0_c50b_c9db_c93b_7c00_7e01_7c00, .fpsr_after = ixc },
    .{ .text = "fmul h0, h1, h2", .insn = 0x1ee2_0820, .v1 = 0xba89_bd8d_7e01_cad5_5640_ca8c_fc00_3555, .v2 = 0xbc00_4f3a_2e66_4791_4100_4017_bf46_c794, .fpcr = fp.fpcr_fz16, .out = 0xc10d, .fpsr_after = ixc },
    .{ .text = "fmulx v0.4h, v1.4h, v2.4h", .insn = 0x0e42_1c20, .v1 = 0x3344_c371_3216_c35c_fe02_83ff_b4f1_c1f9, .v2 = 0x37e2_45aa_3c00_4aa7_fc00_cd8f_c2c1_4734, .out = 0xfe02_158e_3c2c_cd61, .fpsr_after = ixc },
    .{ .text = "fmulx v0.8h, v1.8h, v2.8h", .insn = 0x4e42_1c20, .v1 = 0x3555_0400_4cd8_bbbe_3555_b471_4100_7c00, .v2 = 0x3e00_0400_b8aa_bc00_0000_8000_b44a_b457, .out = 0x3800_0000_c9a6_3bbe_0000_0000_b95c_fc00, .fpsr_after = fp.ufc | ixc },
    .{ .text = "fmulx h0, h1, h2", .insn = 0x5e42_1c20, .v1 = 0x4248_c500_38ca_3c00_3555_2e66_c532_bc00, .v2 = 0x1_3c00_3e00_5640_cac1_7c00_cbe8_0001, .fpcr = fp.fpcr_fz, .out = 0x8001 },
    .{ .text = "fdiv v0.8h, v1.8h, v2.8h", .insn = 0x6e42_3c20, .v1 = 0xfbff_0000_3555_b22f_7e01_c6da_83ff_31f5, .v2 = 0xc8b2_5640_bc00_c2a0_4100_b06a_356a_4920, .fpcr = 3 << 22, .out = 0x6ecf_0000_b555_2b77_7e01_5235_89e7_24a6, .fpsr_after = ixc },
    .{ .text = "fdiv h0, h1, h2", .insn = 0x1ee2_1820, .v1 = 0xccfa_bca6_7bff_b830_c7fe_7c00_4934_c23e, .v2 = 0xcc8b_cdfb_4f09_2e66_bfc2_b86e_4c18_c665, .out = 0x37cf, .fpsr_after = ixc },
    .{ .text = "fmax v0.8h, v1.8h, v2.8h", .insn = 0x4e42_3420, .v1 = 0xfc00_4a62_30a0_b32d_bc00_b236_4110_fbff, .v2 = 0x7c00_b63e_ca8e_83ff_3555_302f_cd57_c836, .out = 0x7c00_4a62_30a0_83ff_3555_302f_4110_c836 },
    .{ .text = "fmax h0, h1, h2", .insn = 0x1ee2_4820, .v1 = 0x3f04_c6d3_324f_bfd3_c500_2e66_fd04_cb05, .v2 = 0xbef8_3555_7c03_cb68_3d12_3c00_46d2_4447, .out = 0x4447 },
    .{ .text = "fmin v0.4h, v1.4h, v2.4h", .insn = 0x0ec2_3420, .v1 = 0xb7ec_b9c3_7bff_4100_fbff_4275_b323_2e66, .v2 = 0x3c00_b60f_c595_376c_b5bb_bc00_3862_c5a8, .fpcr = fp.fpcr_fz16, .out = 0xfbff_bc00_b323_c5a8 },
    .{ .text = "fmin v0.8h, v1.8h, v2.8h", .insn = 0x4ec2_3420, .v1 = 0x4100_39a4_fbff_35d1_c019_0000_43c6_b085, .v2 = 0xc500_c907_c646_fbff_0000_fe02_fc00_46c5, .out = 0xc500_c907_fbff_fbff_c019_fe02_fc00_b085 },
    .{ .text = "fmin h0, h1, h2", .insn = 0x1ee2_5820, .v1 = 0x353d_3ac4_37ce_7bff_8000_0001_42af, .v2 = 0xc88c_7c00_3379_c4cf_c820_4500_3e00_4dea, .fpcr = fp.fpcr_fz16, .out = 0x42af },
    .{ .text = "fmaxnm v0.4h, v1.4h, v2.4h", .insn = 0x0e42_0420, .v1 = 0x3555_3edb_b47f_bdf4_0000_4100_c20e_45c3, .v2 = 0x400_b3d2_7e01_310a_0000_3574_39eb_4eb6, .out = 0x4100_39eb_4eb6 },
    .{ .text = "fmaxnm v0.8h, v1.8h, v2.8h", .insn = 0x4e42_0420, .v1 = 0x46bd_fbff_bc00_7c00_3b38_4166_8000_7c03, .v2 = 0xcfad_b188_3255_2e66_bc00_4e1f_4066_bbf2, .fpcr = 2 << 22, .out = 0x46bd_b188_3255_7c00_3b38_4e1f_4066_7e03, .fpsr_after = ioc },
    .{ .text = "fmaxnm h0, h1, h2", .insn = 0x1ee2_6820, .v1 = 0xcc3e_fbff_cc41_fbff_fbff_0000_b393_4060, .v2 = 0x369b_fd04_ce19_5640_7c03_3f0b_83ff_4274, .fpcr = 2 << 22, .out = 0x4274 },
    .{ .text = "fminnm v0.4h, v1.4h, v2.4h", .insn = 0x0ec2_0420, .v1 = 0xbe10_0400_bc00_7c03_5640_2e66_3c00_bc00, .v2 = 0xfc00_bc00_ba79_c856_362e_3e00_4100_2e66, .fpcr = fp.fpcr_fz16, .out = 0x362e_2e66_3c00_bc00 },
    .{ .text = "fminnm v0.8h, v1.8h, v2.8h", .insn = 0x4ec2_0420, .v1 = 0x2e66_bc00_8000_7bff_0000_b9e7_382b_35de, .v2 = 0x32df_2e66_b1fb_4c55_fe02_7e01_49b8_365e, .fpcr = 1 << 22, .out = 0x2e66_bc00_b1fb_4c55_0000_b9e7_382b_35de },
    .{ .text = "fminnm h0, h1, h2", .insn = 0x1ee2_7820, .v1 = 0x5640_4ba6_4e83_4879_5640_4466_39eb_3555, .v2 = 0xc74d_cb34_fd04_7c00_fd04_46e9_3ede_fbff, .fpcr = fp.fpcr_dn, .out = 0xfbff },
    .{ .text = "fabd v0.8h, v1.8h, v2.8h", .insn = 0x6ec2_1420, .v1 = 0x49ce_4523_7bff_0001_3e76_ced8_3e00_3ae7, .v2 = 0x3555_bbe9_4100_4c71_b520_0000_bfcb_35f5, .fpcr = 3 << 22, .out = 0x49a3_4620_7bfe_4c70_3fbe_4ed8_42e5_37d9, .fpsr_after = ixc },
    .{ .text = "fabd h0, h1, h2", .insn = 0x7ec2_1420, .v1 = 0xbc6d_4399_3555_4699_c26c_42ce_bbf0_3493, .v2 = 0xcd6b_3ed1_c6df_c099_ba70_3800_c500_0000, .fpcr = fp.fpcr_fz, .out = 0x3493 },
    .{ .text = "fcmeq v0.8h, v1.8h, v2.8h", .insn = 0x4e42_2420, .v1 = 0x83ff_fe02_c97a_ba76_0001_c500_ccfc_38cf, .v2 = 0xb5a1_b5bd_3555_c50d_b86a_4248_3e00_3c00, .out = 0 },
    .{ .text = "fcmeq h0, h1, h2", .insn = 0x5e42_2420, .v1 = 0x35d1_7bff_3dba_fbff_b2eb_83ff_44a7_3555, .v2 = 0xb3bd_3c00_4681_4843_4a62_0000_8000_4100, .fpcr = fp.fpcr_fz16, .out = 0 },
    .{ .text = "fcmge v0.4h, v1.4h, v2.4h", .insn = 0x2e42_2420, .v1 = 0x301f_fbff_49c0_3c00_5640_5640_31e4_7c00, .v2 = 0x4964_fbff_7c03_b30f_ba1f_4100_b1fc_4b18, .out = 0xffff_ffff_ffff_ffff },
    .{ .text = "fcmge v0.8h, v1.8h, v2.8h", .insn = 0x6e42_2420, .v1 = 0x3c00_7bff_b447_41b9_3555_5640_3c00_bd19, .v2 = 0x1_38fa_c6e6_4485_32ad_fe02_457d_c092, .out = 0xffff_ffff_ffff_0000_ffff_0000_0000_ffff, .fpsr_after = ioc },
    .{ .text = "fcmge h0, h1, h2", .insn = 0x7e42_2420, .v1 = 0x3c00_b7e3_4100_0400_3555_fc00_3828, .v2 = 0x7bff_4820_c5ee_437d_be88_40be_2e66_caf5, .fpcr = fp.fpcr_fz16, .out = 0xffff },
    .{ .text = "fcmgt v0.4h, v1.4h, v2.4h", .insn = 0x2ec2_2420, .v1 = 0x3779_b36b_c7bf_bac3_b874_c67e_3c00_fc00, .v2 = 0x8000_4567_0000_fe02_7c03_bc00_4248, .out = 0xffff_0000, .fpsr_after = ioc },
    .{ .text = "fcmgt v0.8h, v1.8h, v2.8h", .insn = 0x6ec2_2420, .v1 = 0x7e01_4569_fbff_4165_baa9_c500_5640_4e96, .v2 = 0x7c00_be4e_4810_5640_4248_c3db_42a0_0000, .fpcr = fp.fpcr_fz16, .out = 0xffff_0000_0000_0000_0000_ffff_ffff, .fpsr_after = ioc },
    .{ .text = "fcmgt h0, h1, h2", .insn = 0x7ec2_2420, .v1 = 0xfbff_4565_7e01_3c00_b812_43cc_0000_c4bc, .v2 = 0x83ff_3e00_c4bf_5640_b29d_fbff_3c1e_3450, .fpcr = 2 << 22, .out = 0 },
    .{ .text = "facge v0.8h, v1.8h, v2.8h", .insn = 0x6e42_2c20, .v1 = 0x3555_fc00_0001_4178_3a08_3555_b66f_bd71, .v2 = 0x34a8_4b93_0001_3c92_fbff_4100_39cb_3f4e, .fpcr = fp.fpcr_dn, .out = 0xffff_ffff_ffff_ffff_0000_0000_0000_0000 },
    .{ .text = "facge h0, h1, h2", .insn = 0x7e42_2c20, .v1 = 0xbe2e_b844_b5c0_46f8_7bff_7bff_44ac_3468, .v2 = 0x338c_4248_4183_b9b5_4100_cb92_3e00_3f5c, .fpcr = 1 << 22, .out = 0 },
    .{ .text = "facgt v0.4h, v1.4h, v2.4h", .insn = 0x2ec2_2c20, .v1 = 0x83ff_3c00_7e01_b489_0001_0001_3a57_7c03, .v2 = 0x3c00_c8c1_4100_4383_372a_497e_c53a_fc00, .fpcr = fp.fpcr_dn, .out = 0, .fpsr_after = ioc },
    .{ .text = "facgt v0.8h, v1.8h, v2.8h", .insn = 0x6ec2_2c20, .v1 = 0x7bff_b706_4100_c819_0400_3899_7e01_cf9a, .v2 = 0x4e25_7bff_5640_42fe_3e05_b8cc_3e09_4248, .fpcr = fp.fpcr_fz16, .out = 0xffff_0000_0000_ffff_0000_0000_0000_ffff, .fpsr_after = ioc },
    .{ .text = "facgt h0, h1, h2", .insn = 0x7ec2_2c20, .v1 = 0xbdca_c500_3f49_fd04_fbff_0000_8000_c5cd, .v2 = 0xfbff_b87f_c711_fe02_b16f_8000_4b1a_0400, .fpcr = fp.fpcr_fz16, .out = 0xffff },
    .{ .text = "frecps v0.4h, v1.4h, v2.4h", .insn = 0x0e42_3c20, .v1 = 0x4b59_3a1c_7c00_3c00_471b_3ff8_0000_cb82, .v2 = 0x39af_83ff_3c00_47bc_4a18_fbff_3a53_3e00, .fpcr = fp.fpcr_fz, .out = 0xd54a_7c00_4000_4e22, .fpsr_after = fp.ofc | ixc },
    .{ .text = "frecps v0.8h, v1.8h, v2.8h", .insn = 0x4e42_3c20, .v1 = 0x400_3c00_3acc_c62b_3555_c500_348f_5640, .v2 = 0x2e66_7bff_cb6d_bc00_b353_cf9d_0400_c7cb, .out = 0x4000_fbff_4b4f_c42b_4027_d8b2_4000_621b, .fpsr_after = ixc },
    .{ .text = "frecps h0, h1, h2", .insn = 0x5e42_3c20, .v1 = 0xfd04_4777_c24a_b205_4ea8_0400_bc00_fe02, .v2 = 0x3e00_4248_b51e_ca9c_bcf7_fc00_cb8a_7c00, .fpcr = 3 << 22, .out = 0x7e02 },
    .{ .text = "frsqrts v0.4h, v1.4h, v2.4h", .insn = 0x0ec2_3c20, .v1 = 0x3517_3555_3e00_473a_2e66_47c0_bf94_c3bd, .v2 = 0xfbff_b5d5_4a8f_c9a6_c705_c564_3e3f_bd47, .fpcr = fp.fpcr_fz16, .out = 0x3f67_4d99_41f5_bc36, .fpsr_after = ixc },
    .{ .text = "frsqrts v0.8h, v1.8h, v2.8h", .insn = 0x4ec2_3c20, .v1 = 0x4248_cdc3_cf4a_7c00_4c76_cde0_3555_3555, .v2 = 0x3555_5640_3d2d_cd6e_b09e_bc00_347a_83ff, .fpcr = 3 << 22, .out = 0x3bd0_6481_4d17_7c00_4193_c920_3dd0_3e00, .fpsr_after = ixc },
    .{ .text = "frsqrts h0, h1, h2", .insn = 0x5ec2_3c20, .v1 = 0x3368_fc00_bbcc_c3d1_cbc6_3d9c_bd62_fd04, .v2 = 0x400_4e13_0400_4419_2e66_4c05_fc00_3555, .fpcr = fp.fpcr_fz, .out = 0x7f04, .fpsr_after = ioc },
    .{ .text = "fmla v0.4h, v1.4h, v2.4h", .insn = 0x0e42_0c20, .v0 = 0x4248_bc00_c336_fbff_4248_3295_b74f_46b2, .v1 = 0x3134_fbff_8000_fbff_fd04_bdc6_360c_c6c4, .v2 = 0x311b_434e_2e66_ce84_cc74_3555_7c00_4281, .out = 0xff04_b468_7c00_cba7, .fpsr_after = ioc | ixc },
    .{ .text = "fmla v0.8h, v1.8h, v2.8h", .insn = 0x4e42_0c20, .v0 = 0xb415_3c00_4553_fbff_46d1_3ff9_bc00_7c03, .v1 = 0xbd9e_c500_bc00_cc1d_3e00_c423_8000_bd8b, .v2 = 0x4d0c_0001_5640_b631_4248_caf9_83ff_3f2d, .fpcr = 2 << 22, .out = 0xcf27_3bff_d5eb_fbff_49c3_5375_bc00_7e03, .fpsr_after = ioc | ixc },
    .{ .text = "fmls v0.4h, v1.4h, v2.4h", .insn = 0x0ec2_0c20, .v0 = 0xb725_bc00_b41d_41e2_7e01_37cf_3c00_0001, .v1 = 0xc158_43d2_fd04_3c00_4f18_b536_0001_3bd5, .v2 = 0x4248_4724_c0d1_3d4f_4100_c124_c433_0001, .fpcr = fp.fpcr_fz16, .out = 0x7e01_b596_3c00_0000, .fpsr_after = ixc },
    .{ .text = "fmls v0.8h, v1.8h, v2.8h", .insn = 0x4ec2_0c20, .v0 = 0x7c03_39f8_cf1f_3562_4ff2_7e01_b886_c9bd, .v1 = 0xc536_c113_cdd2_3e00_c09e_2e66_cd00_83ff, .v2 = 0x7c03_351a_3ad5_0400_3468_83ff_bc00_4248, .fpcr = fp.fpcr_fz16, .out = 0x7e03_3e38_c84d_3562_500d_7e01_cd24_c9bd, .fpsr_after = ioc | ixc },
    .{ .text = "faddp v0.4h, v1.4h, v2.4h", .insn = 0x2e42_1420, .v1 = 0x4902_417e_83ff_0400_3c00_b792_0001_b5b4, .v2 = 0xc500_0000_3607_4a6b_49b1_5640_b200_fbff, .out = 0x56f6_fbff_3837_b5b4, .fpsr_after = ixc },
    .{ .text = "faddp h0, v1.2h", .insn = 0x5e30_d820, .v1 = 0x4630_fc00_b2f3_30dd_cd7b_fc00_7c00_caa8, .fpcr = fp.fpcr_fz16, .out = 0x7c00 },
    .{ .text = "fmaxp v0.4h, v1.4h, v2.4h", .insn = 0x2e42_3420, .v1 = 0x1_5640_b90b_fc00_0400_0000_b233_bc2f, .v2 = 0x4cf0_b09e_479a_4592_4a75_3dec_fc00_3c00, .out = 0x4a75_3c00_0400_b233 },
    .{ .text = "fmaxp h0, v1.2h", .insn = 0x5e30_f820, .v1 = 0xb488_83ff_3555_8000_beb4_3fb1_0001_c0c4, .out = 1 },
    .{ .text = "fmaxv h0, v1.4h", .insn = 0x0e30_f820, .v1 = 0xfc00_cb51_b888_41b8_3cd7_4248_4439_4648, .fpcr = fp.fpcr_fz16, .out = 0x4648 },
    .{ .text = "fmaxv h0, v1.8h", .insn = 0x4e30_f820, .v1 = 0xc500_3555_cf0e_7bff_5640_c500_4100_396b, .fpcr = 3 << 22, .out = 0x7bff },
    .{ .text = "fminp v0.4h, v1.4h, v2.4h", .insn = 0x2ec2_3420, .v1 = 0x3a54_4100_fbff_fbff_c9e8_5640_3555_c770, .v2 = 0x5640_ba91_4c2d_0000_83ff_fbff_bada, .out = 0x83ff_fbff_c9e8_c770 },
    .{ .text = "fminp h0, v1.2h", .insn = 0x5eb0_f820, .v1 = 0x7bff_0400_3401_fbff_3555_37ec_30ee_3e27, .fpcr = fp.fpcr_dn, .out = 0x30ee },
    .{ .text = "fminv h0, v1.4h", .insn = 0x0eb0_f820, .v1 = 0x4cc5_3e00_bc0c_c500_bd58_4dd3_cae3_4535, .fpcr = fp.fpcr_fz, .out = 0xcae3 },
    .{ .text = "fminv h0, v1.8h", .insn = 0x4eb0_f820, .v1 = 0xbaa8_44ad_8000_3d2e_5640_3896_316a_2e66, .fpcr = 3 << 22, .out = 0xbaa8 },
    .{ .text = "fmaxnmp v0.4h, v1.4h, v2.4h", .insn = 0x2e42_0420, .v1 = 0x4c24_43cf_8000_4100_4248_3a78_2e66_fc00, .v2 = 0x3efb_fd04_c2d4_5640_3135_7bff_32af_3e00, .fpcr = fp.fpcr_dn, .out = 0x7bff_3e00_4248_2e66 },
    .{ .text = "fmaxnmp h0, v1.2h", .insn = 0x5e30_c820, .v1 = 0x36d0_34b7_34ca_3555_4247_4100_cdec_c7a2, .out = 0xc7a2 },
    .{ .text = "fmaxnmv h0, v1.4h", .insn = 0x0e30_c820, .v1 = 0x47cb_4dc8_3555_7c03_83ff_fd04_4100_441d, .fpcr = fp.fpcr_fz16, .out = 0x441d, .fpsr_after = ioc },
    .{ .text = "fmaxnmv h0, v1.8h", .insn = 0x4e30_c820, .v1 = 0xc500_2e66_39ed_baf9_c500_0000_83ff_c500, .fpcr = fp.fpcr_dn, .out = 0x39ed },
    .{ .text = "fminnmp v0.8h, v1.8h, v2.8h", .insn = 0x6ec2_0420, .v1 = 0xc83d_ceb4_3a5d_cd89_8000_bb36_c500_4b7a, .v2 = 0x4d53_3cc4_b703_fd04_bd91_4100_bb44_c500, .fpcr = fp.fpcr_fz, .out = 0x3cc4_ff04_bd91_c500_ceb4_cd89_bb36_c500, .fpsr_after = ioc },
    .{ .text = "fminnmp h0, v1.2h", .insn = 0x5eb0_c820, .v1 = 0x8000_bc64_3c00_cad3_3a5a_470e_7c03_31bc, .fpcr = 2 << 22, .out = 0x7e03, .fpsr_after = ioc },
    .{ .text = "fminnmv h0, v1.4h", .insn = 0x0eb0_c820, .v1 = 0xfc00_7bff_cf19_0000_83ff_b8bf_3886_cefa, .fpcr = fp.fpcr_dn, .out = 0xcefa },
    .{ .text = "fminnmv h0, v1.8h", .insn = 0x4eb0_c820, .v1 = 0x4a90_4100_5640_bc00_b114_b748_3e00_4594, .fpcr = fp.fpcr_fz, .out = 0xbc00 },

    // Half precision: by element.
    .{ .text = "fmla v0.8h, v1.8h, v2.h[4]", .insn = 0x4f02_1820, .v0 = 0xb0fe_3fcf_bfad_3555_312b_2e66_c457_33ee, .v1 = 0xb616_cc84_8000_3aaa_3529_0400_fbff_4e5b, .v2 = 0x3d48_3b1a_bd0d_c500_475f_4248_4100_b711, .fpcr = fp.fpcr_fz, .out = 0x3efc_55c4_bfad_c3aa_bdce_2e61_7c00_d7ee, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fmla v0.4h, v1.4h, v2.h[6]", .insn = 0x0f22_1820, .v0 = 0x3207_3c00_7c03_fbff_3fa2_c500_0001_3c00, .v1 = 0x1_fd04_4cbb_0000_4248_0400_381d_fbff, .v2 = 0x7c03_bc00_377d_7c03_3c00_3555_c30f_bc00, .fpcr = 2 << 22, .out = 0xbcee_c501_b81d_7bff, .fpsr_after = ixc },
    .{ .text = "fmla h0, h1, v2.h[6]", .insn = 0x5f22_1820, .v0 = 0x5640_3c00_ba61_4248_7c00_4248_4248_2e66, .v1 = 0xc56d_4798_3e02_b7a8_4e55_0400_7e01_3e9b, .v2 = 0xbc00_cce1_3137_4248_457c_3555_7bff_0000, .fpcr = 1 << 22, .out = 0xd004, .fpsr_after = ixc },
    .{ .text = "fmls v0.8h, v1.8h, v2.h[6]", .insn = 0x4f22_5820, .v0 = 0x3555_323f_83ff_5640_c61e_c500_4667_cea2, .v1 = 0xc42c_4942_bc00_4294_0000_3555_5640_0400, .v2 = 0xbdb4_fbff_0400_bb58_bc00_bd76_fd04_3555, .out = 0xfc00_7c00_fbff_7c00_c61e_7554_7c00_cda2, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fmls v0.4h, v1.4h, v2.h[7]", .insn = 0x0f32_5820, .v0 = 0xb45e_b8b2_4100_4248_4bde_bc00_4c76_c500, .v1 = 0xc239_c507_cd6d_c905_0000_4142_bc00_cbf6, .v2 = 0x3555_0000_cc75_7c03_3391_7c03_3e00_3555, .fpcr = 1 << 22, .out = 0x4bde_bf81_4c8c_34e6, .fpsr_after = ixc },
    .{ .text = "fmls h0, h1, v2.h[3]", .insn = 0x5f32_5020, .v0 = 0x83ff_4248_353a_c500_0000_0001_3555_c500, .v1 = 0xfc00_3e00_fbff_b536_4021_b382_fe02_3b65, .v2 = 0x313b_3e00_3c89_3eaa_bc00_bc00_311e_0000, .fpcr = fp.fpcr_dn, .out = 0xc413, .fpsr_after = ixc },
    .{ .text = "fmul v0.8h, v1.8h, v2.h[4]", .insn = 0x4f02_9820, .v1 = 0x7bff_c695_8000_3f14_b15a_3c00_327a_3148, .v2 = 0xbc00_83ff_31b6_3c00_4683_4100_328c_5640, .fpcr = fp.fpcr_dn, .out = 0x7bff_c695_8000_3f14_b15a_3c00_327a_3148 },
    .{ .text = "fmul v0.4h, v1.4h, v2.h[1]", .insn = 0x0f12_9020, .v1 = 0x83ff_3d48_b195_4248_4100_2e66_7bff_2e66, .v2 = 0x1_4b35_7e01_39c7_4d21_4362_3ebf_4100, .out = 0x4437_3165_7c00_3165, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fmul h0, h1, v2.h[0]", .insn = 0x5f02_9020, .v1 = 0x2e66_ca55_2e66_b180_3e00_b69c_c712_3133, .v2 = 0xbc7f_5640_b8b6_48f9_fd04_c034_83ff_4100, .out = 0x3680, .fpsr_after = ixc },
    .{ .text = "fmulx v0.8h, v1.8h, v2.h[4]", .insn = 0x6f02_9820, .v1 = 0x4100_fe02_455b_4141_3e92_3449_b046_c578, .v2 = 0xcafe_46f3_0000_0000_bc00_bcb2_378d_bf14, .out = 0xfe02_0000_0000_0000_0000_8000_8000 },
    .{ .text = "fmulx v0.4h, v1.4h, v2.h[5]", .insn = 0x2f12_9820, .v1 = 0xb4a0_fc00_83ff_3c6c_4162_fd04_c264_b7f9, .v2 = 0xb212_0001_34b6_fc00_7e01_b092_30f5_337f, .out = 0x3a57_ff04_bb87_b0b2, .fpsr_after = ioc | ixc },
    .{ .text = "fmulx h0, h1, v2.h[7]", .insn = 0x7f32_9820, .v1 = 0x4cc0_4088_ba59_3871_b272_467f_4b81_83ff, .v2 = 0x3830_cc02_b746_b63b_0400_359d_32b8_38ad, .out = 0x8217, .fpsr_after = fp.ufc | ixc },

    // Half precision: two registers.
    .{ .text = "fabs v0.8h, v1.8h", .insn = 0x4ef8_f820, .v1 = 0xbc00_c457_cadb_7c00_b90b_b302_4b32_7c00, .out = 0x3c00_4457_4adb_7c00_390b_3302_4b32_7c00 },
    .{ .text = "fabs h0, h1", .insn = 0x1ee0_c020, .v1 = 0x2e66_cff0_323a_fe02_4248_4248_7e01_0000, .fpcr = 3 << 22, .out = 0 },
    .{ .text = "fneg v0.8h, v1.8h", .insn = 0x6ef8_f820, .v1 = 0x400_bd54_fc00_3e00_0400_0000_c33a_4da0, .fpcr = fp.fpcr_fz16, .out = 0x8400_3d54_7c00_be00_8400_8000_433a_cda0 },
    .{ .text = "fneg h0, h1", .insn = 0x1ee1_4020, .v1 = 0x4caa_3555_45ab_c500_c62c_ca97_3e00_b93d, .fpcr = fp.fpcr_dn, .out = 0x393d },
    .{ .text = "fsqrt v0.8h, v1.8h", .insn = 0x6ef9_f820, .v1 = 0x3e49_c41d_c891_b2fb_32a1_45f6_3ddf_8000, .out = 0x3d04_7e00_7e00_7e00_3748_40e2_3cd9_8000, .fpsr_after = ioc | ixc },
    .{ .text = "fsqrt h0, h1", .insn = 0x1ee1_c020, .v1 = 0x3e96_4ec2_4a55_3cdd_c500_2e66_fe02_3e00, .fpcr = 2 << 22, .out = 0x3ce6, .fpsr_after = ixc },
    .{ .text = "frecpe v0.8h, v1.8h", .insn = 0x4ef9_d820, .v1 = 0x3963_8000_baab_7bff_4bbf_7c03_cf43_4100, .fpcr = fp.fpcr_fz, .out = 0x3df0_fc00_bccc_0100_2c24_7e03_a868_3664, .fpsr_after = ioc | fp.dzc },
    .{ .text = "frecpe h0, h1", .insn = 0x5ef9_d820, .v1 = 0xc500_2e66_5640_bd43_4248_7c00_7c00, .fpcr = fp.fpcr_fz, .out = 0 },
    .{ .text = "frsqrte v0.8h, v1.8h", .insn = 0x6ef9_d820, .v1 = 0x2e66_7c00_7bff_c500_3c00_3555_c500_bc00, .fpcr = fp.fpcr_dn, .out = 0x4254_0000_1c00_7e00_3bfc_3ef0_7e00_7e00, .fpsr_after = ioc },
    .{ .text = "frsqrte h0, h1", .insn = 0x7ef9_d820, .v1 = 0xbe11_b8f5_0001_83ff_7c03_bc00_b079_3f1b, .fpcr = fp.fpcr_fz16, .out = 0x3a00 },
    .{ .text = "frecpx h0, h1", .insn = 0x5ef9_f820, .v1 = 0xb6b1_fe02_7e01_0400_bc00_4248_398b_b8dc, .fpcr = fp.fpcr_dn, .out = 0xc400 },
    .{ .text = "scvtf v0.8h, v1.8h", .insn = 0x4e79_d820, .v1 = 0x4248_c5e2_4100_bafc_5640_4100_ba32_324f, .fpcr = 3 << 22, .out = 0x7424_f343_7410_f450_7564_7410_f45c_7249, .fpsr_after = ixc },
    .{ .text = "scvtf h0, h1", .insn = 0x5e79_d820, .v1 = 0x83ff_c66b_349d_c379_5640_b476_8000_0001, .out = 0x3c00 },
    .{ .text = "ucvtf v0.8h, v1.8h", .insn = 0x6e79_d820, .v1 = 0x7bff_37ef_3f79_3cbc_b846_4ce9_c500_3551, .fpcr = fp.fpcr_fz16, .out = 0x77c0_72fe_73ef_7398_79c2_74cf_7a28_72aa, .fpsr_after = ixc },
    .{ .text = "ucvtf h0, h1", .insn = 0x7e79_d820, .v1 = 0xfbff_7e01_b757_3865_7c00_4248_7bff_b894, .fpcr = 3 << 22, .out = 0x79c4, .fpsr_after = ixc },
    .{ .text = "frintn v0.8h, v1.8h", .insn = 0x4e79_8820, .v1 = 0xbfec_fbff_bb86_8000_0000_cf2b_fbff_3555, .fpcr = fp.fpcr_fz16, .out = 0xc000_fbff_bc00_8000_0000_cf40_fbff_0000 },
    .{ .text = "frintn h0, h1", .insn = 0x1ee4_4020, .v1 = 0x5640_4987_449e_c9a7_334e_4ae9_4d9d_83ff, .out = 0x8000 },
    .{ .text = "frintp v0.8h, v1.8h", .insn = 0x4ef9_8820, .v1 = 0x8000_cccf_fc00_3d62_4d02_3555_46f8_3b6d, .fpcr = fp.fpcr_fz, .out = 0x8000_ccc0_fc00_4000_4d40_3c00_4700_3c00 },
    .{ .text = "frintp h0, h1", .insn = 0x1ee4_c020, .v1 = 0x4e94_2e66_b206_b94e_5640_2e66_367d_c6d3, .fpcr = 1 << 22, .out = 0xc600 },
    .{ .text = "frintm v0.8h, v1.8h", .insn = 0x4e79_9820, .v1 = 0x7c00_c4a2_cd57_c7f2_b551_7c03_0400_0000, .out = 0x7c00_c500_cd80_c800_bc00_7e03_0000_0000, .fpsr_after = ioc },
    .{ .text = "frintm h0, h1", .insn = 0x1ee5_4020, .v1 = 0x5640_3583_bc00_b3c0_b63b_bfc6_0000_be0e, .fpcr = 2 << 22, .out = 0xc000 },
    .{ .text = "frintz v0.8h, v1.8h", .insn = 0x4ef9_9820, .v1 = 0x37ad_bf4f_83ff_fe02_7bff_3208_c4b7_444b, .out = 0xbc00_8000_fe02_7bff_0000_c400_4400 },
    .{ .text = "frintz h0, h1", .insn = 0x1ee5_c020, .v1 = 0xc94f_3cdc_baba_b96a_fbff_3c00_b97b_0400, .out = 0 },
    .{ .text = "frinta v0.4h, v1.4h", .insn = 0x2e79_8820, .v1 = 0x34f5_4248_c488_fe02_365f_2e66_4b43_7bff, .fpcr = 1 << 22, .out = 0x4b80_7bff },
    .{ .text = "frinta h0, h1", .insn = 0x1ee6_4020, .v1 = 0xc564_4291_2e66_8000_413c_3268_4248_0001, .fpcr = fp.fpcr_fz16, .out = 0 },
    .{ .text = "frinti v0.8h, v1.8h", .insn = 0x6ef9_9820, .v1 = 0x3e00_2e66_7bff_35ec_349f_4609_fbff_c9db, .fpcr = 2 << 22, .out = 0x3c00_0000_7bff_0000_0000_4600_fbff_ca00 },
    .{ .text = "frinti h0, h1", .insn = 0x1ee7_c020, .v1 = 0xfbff_bef6_7c00_c500_3681_b7c7_c6f1_fbff, .fpcr = fp.fpcr_fz16, .out = 0xfbff },
    .{ .text = "frintx v0.8h, v1.8h", .insn = 0x6e79_9820, .v1 = 0xfd04_c218_b7d5_3888_3c00_4cd9_c500_bf42, .fpcr = 3 << 22, .out = 0xff04_c200_8000_0000_3c00_4cc0_c500_bc00, .fpsr_after = ioc | ixc },
    .{ .text = "frintx h0, h1", .insn = 0x1ee7_4020, .v1 = 0xfbff_2e66_3c61_4972_b0cf_7bff_3e00_b656, .fpcr = fp.fpcr_fz16, .out = 0x8000, .fpsr_after = ixc },
    .{ .text = "fcvtns v0.4h, v1.4h", .insn = 0x0e79_a820, .v1 = 0x3a5a_3c88_5640_c6f3_bd73_31fa_c23d_4100, .fpcr = fp.fpcr_fz, .out = 0xffff_0000_fffd_0002, .fpsr_after = ixc },
    .{ .text = "fcvtns h0, h1", .insn = 0x5e79_a820, .v1 = 0x4100_c500_36eb_4248_477b_fc00_7bff_83ff, .fpcr = 1 << 22, .out = 0, .fpsr_after = ixc },
    .{ .text = "fcvtnu v0.8h, v1.8h", .insn = 0x6e79_a820, .v1 = 0x3532_4b92_3eac_4100_31b7_7bff_fbff_7e01, .out = 0xf_0002_0002_0000_ffe0_0000_0000, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtnu h0, h1", .insn = 0x7e79_a820, .v1 = 0xcb39_407c_c34d_b093_4248_3ac7_3292_c10d, .fpcr = fp.fpcr_fz16, .out = 0, .fpsr_after = ioc },
    .{ .text = "fcvtps v0.8h, v1.8h", .insn = 0x4ef9_a820, .v1 = 0xc09e_fd04_4462_3555_cb63_b73f_4694, .out = 0xfffe_0000_0005_0001_fff2_0000_0007, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtps h0, h1", .insn = 0x5ef9_a820, .v1 = 0x4410_2e66_b892_c8e8_490b_c509_7c00_b8d3, .fpcr = fp.fpcr_fz16, .out = 0, .fpsr_after = ixc },
    .{ .text = "fcvtpu v0.8h, v1.8h", .insn = 0x6ef9_a820, .v1 = 0xfd04_fe02_cd63_7bff_7c03_430e_c500_4b1d, .fpcr = fp.fpcr_dn, .out = 0xffe0_0000_0004_0000_000f, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtpu h0, h1", .insn = 0x7ef9_a820, .v1 = 0xbc00_7bff_3aec_49c3_40a0_bb19_83ff_0001, .fpcr = fp.fpcr_dn, .out = 1, .fpsr_after = ixc },
    .{ .text = "fcvtms v0.8h, v1.8h", .insn = 0x4e79_b820, .v1 = 0x2e66_ba28_3618_35b7_0000_33c4_4b08_b0fd, .fpcr = 1 << 22, .out = 0xffff_0000_0000_0000_0000_000e_ffff, .fpsr_after = ixc },
    .{ .text = "fcvtms h0, h1", .insn = 0x5e79_b820, .v1 = 0x4df3_bdd4_b226_fc00_b4e6_7bff_7c00_c500, .fpcr = 3 << 22, .out = 0xfffb },
    .{ .text = "fcvtmu v0.8h, v1.8h", .insn = 0x6e79_b820, .v1 = 0xfbff_47da_83ff_3c50_0001_bd90_bb33_8000, .fpcr = 2 << 22, .out = 0x7_0000_0001_0000_0000_0000_0000, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtmu h0, h1", .insn = 0x7e79_b820, .v1 = 0x1_4100_3c00_b267_2e66_5640_4de6_c8b4, .out = 0, .fpsr_after = ioc },
    .{ .text = "fcvtzs v0.8h, v1.8h", .insn = 0x4ef9_b820, .v1 = 0xc500_5640_3aa7_3918_83ff_bd91_8000_cc9f, .fpcr = fp.fpcr_dn, .out = 0xfffb_0064_0000_0000_0000_ffff_0000_ffee, .fpsr_after = ixc },
    .{ .text = "fcvtzs h0, h1", .insn = 0x5ef9_b820, .v1 = 0x7bff_bc00_370a_4987_3ee0_458d_4f98_bf65, .out = 0xffff, .fpsr_after = ixc },
    .{ .text = "fcvtzu v0.8h, v1.8h", .insn = 0x6ef9_b820, .v1 = 0xfbff_4248_7bff_4248_43c5_3c00_cf87_c034, .out = 0x3_ffe0_0003_0003_0001_0000_0000, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtzu h0, h1", .insn = 0x7ef9_b820, .v1 = 0xb5d6_8000_b196_2e66_4b68_7bff_0400_c0fc, .out = 0, .fpsr_after = ioc },
    .{ .text = "fcvtas v0.4h, v1.4h", .insn = 0x0e79_c820, .v1 = 0x7bff_c357_bc00_c986_c8d0_8000_4751_351b, .fpcr = fp.fpcr_fz16, .out = 0xfff6_0000_0007_0000, .fpsr_after = ixc },
    .{ .text = "fcvtas h0, h1", .insn = 0x5e79_c820, .v1 = 0x7c00_4100_7bff_0000_b060_0400_ce37_3e7c, .fpcr = 2 << 22, .out = 2, .fpsr_after = ixc },
    .{ .text = "fcvtau v0.8h, v1.8h", .insn = 0x6e79_c820, .v1 = 0x3a8e_3ae5_c500_bced_ccdb_37a3_4902_4248, .fpcr = fp.fpcr_dn, .out = 0x1_0001_0000_0000_0000_0000_000a_0003, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtau h0, h1", .insn = 0x7e79_c820, .v1 = 0x4a81_c500_b54f_332a_0000_cd59_40a5_4a5a, .fpcr = 2 << 22, .out = 0xd, .fpsr_after = ixc },
    .{ .text = "fcmeq v0.4h, v1.4h, #0.0", .insn = 0x0ef8_d820, .v1 = 0x3c00_fbff_c500_3f86_7c00_7c00_c604_cdf9, .out = 0 },
    .{ .text = "fcmeq h0, h1, #0.0", .insn = 0x5ef8_d820, .v1 = 0xb7aa_c0cb_5640_7c03_3854_4ecb_4e04_4cc6, .out = 0 },
    .{ .text = "fcmge v0.8h, v1.8h, #0.0", .insn = 0x6ef8_c820, .v1 = 0xb3d2_3ac8_458a_b2eb_4dbc_83ff_c8b1_7c03, .fpcr = fp.fpcr_dn, .out = 0xffff_ffff_0000_ffff_0000_0000_0000, .fpsr_after = ioc },
    .{ .text = "fcmge h0, h1, #0.0", .insn = 0x7ef8_c820, .v1 = 0xb40a_cec6_b39e_b974_3c00_c500_40ae_41ce, .fpcr = 2 << 22, .out = 0xffff },
    .{ .text = "fcmgt v0.8h, v1.8h, #0.0", .insn = 0x4ef8_c820, .v1 = 0x5640_be43_47e4_4248_fc00_4dff_3ac6_c500, .out = 0xffff_0000_ffff_ffff_0000_ffff_ffff_0000 },
    .{ .text = "fcmgt h0, h1, #0.0", .insn = 0x5ef8_c820, .v1 = 0xb6de_b9fe_c21e_cb12_cac0_c5d9_3674_3e00, .out = 0xffff },
    .{ .text = "fcmle v0.4h, v1.4h, #0.0", .insn = 0x2ef8_d820, .v1 = 0xbf95_bf7b_83ff_4248_3d81_c760_4753_4111, .out = 0xffff_0000_0000 },
    .{ .text = "fcmle h0, h1, #0.0", .insn = 0x7ef8_d820, .v1 = 0x5640_8000_7bff_fbff_fc00_c5e6_3555_3495, .out = 0 },
    .{ .text = "fcmlt v0.8h, v1.8h, #0.0", .insn = 0x4ef8_e820, .v1 = 0x42f8_3555_3555_fc00_2e66_4100_cf4a_b1ce, .fpcr = fp.fpcr_dn, .out = 0xffff_0000_0000_ffff_ffff },
    .{ .text = "fcmlt h0, h1, #0.0", .insn = 0x5ef8_e820, .v1 = 0xfc00_fbff_7c03_404d_ce75_0400_3036_fd04, .fpcr = fp.fpcr_fz, .out = 0, .fpsr_after = ioc },
    .{ .text = "scvtf v0.8h, v1.8h, #3", .insn = 0x4f1d_e420, .v1 = 0x34a7_8000_cbb4_3cd8_fe02_ca35_3265_7c00, .fpcr = fp.fpcr_fz, .out = 0x6695_ec00_e68a_679b_d3f8_e6b9_664d_6bc0, .fpsr_after = ixc },
    .{ .text = "scvtf v0.4h, v1.4h, #3", .insn = 0x0f1d_e420, .v1 = 0x3e00_34d5_bc00_3239_3c00_39d5_bfbe_4caf, .out = 0x6780_673b_e804_68cb, .fpsr_after = ixc },
    .{ .text = "scvtf h0, h1, #3", .insn = 0x5f1d_e420, .v1 = 0x4100_c459_0001_7c00_b84b_b758_cc08_4eef, .out = 0x68ef, .fpsr_after = ixc },
    .{ .text = "ucvtf v0.8h, v1.8h, #16", .insn = 0x6f10_e420, .v1 = 0xb86d_4fc8_cf5b_0000_c500_fd04_3d23_b093, .out = 0x39c3_34fc_3a7b_0000_3a28_3be8_33a4_3985, .fpsr_after = ixc },
    .{ .text = "ucvtf v0.4h, v1.4h, #16", .insn = 0x2f10_e420, .v1 = 0x3d62_b252_fe02_8000_0400_48f7_7c00_ce7d, .fpcr = fp.fpcr_fz16, .out = 0x2400_348f_37c0_3a74, .fpsr_after = ixc },
    .{ .text = "ucvtf h0, h1, #16", .insn = 0x7f10_e420, .v1 = 0x4149_b44f_c7e1_c4f4_3cf1_fc00_4248_4af7, .out = 0x34af, .fpsr_after = ixc },
    .{ .text = "fcvtzs v0.8h, v1.8h, #5", .insn = 0x4f1b_fc20, .v1 = 0x400_5640_bc00_37b4_3e00_7e01_c18a_0000, .out = 0xc80_ffe0_000f_0030_0000_ffa8_0000, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtzs v0.4h, v1.4h, #5", .insn = 0x0f1b_fc20, .v1 = 0x4059_fe02_7bff_41c5_b258_487c_fbff_4808, .fpcr = fp.fpcr_fz, .out = 0xfffa_011f_8000_0102, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtzs h0, h1, #5", .insn = 0x5f1b_fc20, .v1 = 0x3600_7bff_3d02_42ad_0000_3e00_b05d_c500, .fpcr = 3 << 22, .out = 0xff60 },
    .{ .text = "fcvtzu v0.8h, v1.8h, #12", .insn = 0x6f14_fc20, .v1 = 0xc4d9_bc00_ce9d_bc00_fbff_3f00_3e00_ce48, .fpcr = fp.fpcr_dn, .out = 0x1c00_1800_0000, .fpsr_after = ioc },
    .{ .text = "fcvtzu v0.4h, v1.4h, #12", .insn = 0x2f14_fc20, .v1 = 0x4248_3e00_b7dc_4a2c_fbff_0001_3968_5640, .out = 0xad0_ffff, .fpsr_after = ioc | ixc },
    .{ .text = "fcvtzu h0, h1, #12", .insn = 0x7f14_fc20, .v1 = 0xc23e_c3ae_42f6_400c_3e08_4618_4322_fe02, .fpcr = 3 << 22, .out = 0, .fpsr_after = ioc },
    .{ .text = "fmov v0.8h, #1.5", .insn = 0x4f03_ff00, .out = 0x3e00_3e00_3e00_3e00_3e00_3e00_3e00_3e00 },
    .{ .text = "fmov v0.4h, #-0.125", .insn = 0x0f06_fc00, .out = 0xb000_b000_b000_b000 },
    .{ .text = "fmov h0, #31.0", .insn = 0x1ee7_f000, .out = 0x4fc0 },

    // Half precision: scalar only.
    .{ .text = "fmadd h0, h1, h2, h0", .insn = 0x1fc2_0020, .v0 = 0x3078_c262_3a24_b126_c57d_0400_367f_4f71, .v1 = 0xbccd_c49f_8000_4f0b_8000_3207_3717_0001, .v2 = 0xc85d_3555_fbff_fc00_3c00_4546_cf1c_ce4f, .fpcr = 1 << 22, .out = 0x4f71, .fpsr_after = ixc },
    .{ .text = "fmsub h0, h1, h2, h0", .insn = 0x1fc2_8020, .v0 = 0x4248_310a_47f3_c53e_3c00_3555_0000_cbc1, .v1 = 0xbc00_32e7_8000_0400_35c7_b267_0400_cb04, .v2 = 0xbc00_8000_bc00_bc00_477e_8000_c7d3_472a, .out = 0x5550, .fpsr_after = ixc },
    .{ .text = "fnmadd h0, h1, h2, h0", .insn = 0x1fe2_0020, .v0 = 0xcf78_3555_3555_5640_bc00_fbff_fc00, .v1 = 0x4100_fc00_4248_4248_3b52_83ff_beee, .v2 = 0xbcf6_ca9d_bc00_bc00_4ef8_3555_fbff_b608, .out = 0x7c00 },
    .{ .text = "fnmsub h0, h1, h2, h0", .insn = 0x1fe2_8020, .v0 = 0x3c00_3555_c559_bd68_c7f8_0000_b0a5_cb4e, .v1 = 0xc43f_4f52_37ad_4248_bbc8_4081_4504_48f5, .v2 = 0x4f17_83ff_b848_bc00_c1cf_3c8d_3fbc_0400, .fpcr = 1 << 22, .out = 0x4b4f, .fpsr_after = ixc },
    .{ .text = "fnmul h0, h1, h2", .insn = 0x1ee2_8820, .v1 = 0x4200, .v2 = 0x3555, .out = 0xbc00, .fpsr_after = ixc },
    .{ .text = "fcsel h0, h1, h2, eq", .insn = 0x1ee2_0c20, .out = 0x1110 },
    .{ .text = "fmov h0, h1", .insn = 0x1ee0_4020, .out = 0x100 },
    .{ .text = "fcmp h1, h2", .insn = 0x1ee2_2020, .v1 = 0x3c00, .v2 = 0x4000, .out = fill, .flags = 0b1000 },
    .{ .text = "fcmp h1, h2", .insn = 0x1ee2_2020, .v1 = 0x7e00, .v2 = 0x4000, .out = fill, .flags = 0b0011 },
    .{ .text = "fcmpe h1, h2", .insn = 0x1ee2_2030, .v1 = 0x7e00, .v2 = 0x4000, .out = fill, .flags = 0b0011, .fpsr_after = ioc },
    .{ .text = "fcmp h1, #0.0", .insn = 0x1ee0_2028, .v1 = 0x8000, .out = fill, .flags = 0b0110 },
    .{ .text = "fcmpe h1, #0.0", .insn = 0x1ee0_2038, .v1 = 1, .fpcr = fp.fpcr_fz16, .out = fill, .flags = 0b0110 },
    .{ .text = "fcmp h1, h2", .insn = 0x1ee2_2020, .v1 = 0x7c00, .v2 = 0x7bff, .out = fill, .flags = 0b0010 },
    .{ .text = "fccmp h1, h2, #5, eq", .insn = 0x1ee2_0425, .out = fill, .flags = 0b0101 },
    .{ .text = "fccmpe h1, h2, #5, ne", .insn = 0x1ee2_1435, .v1 = 0xbc00, .v2 = 0x3c00, .out = fill, .flags = 0b1000 },
    .{ .text = "fcvtzs w0, h1", .insn = 0x1ef8_0020, .v1 = 0xc700, .out = fill, .x0 = 0xffff_fff9 },
    .{ .text = "fcvtzu w0, h1", .insn = 0x1ef9_0020, .v1 = 0x4700, .out = fill, .x0 = 7 },
    .{ .text = "fcvtns w0, h1", .insn = 0x1ee0_0020, .v1 = 0xc540, .out = fill, .x0 = 0xffff_fffb, .fpsr_after = ixc },
    .{ .text = "fcvtpu w0, h1", .insn = 0x1ee9_0020, .v1 = 0x4540, .out = fill, .x0 = 6, .fpsr_after = ixc },
    .{ .text = "fcvtms w0, h1", .insn = 0x1ef0_0020, .v1 = 0xc540, .out = fill, .x0 = 0xffff_fffa, .fpsr_after = ixc },
    .{ .text = "fcvtau w0, h1", .insn = 0x1ee5_0020, .v1 = 0x4540, .out = fill, .x0 = 5, .fpsr_after = ixc },
    .{ .text = "fcvtzs x0, h1", .insn = 0x9ef8_0020, .v1 = 0xfbff, .out = fill, .x0 = 0xffff_ffff_ffff_0020 },
    .{ .text = "fcvtzu x0, h1", .insn = 0x9ef9_0020, .v1 = 0x7bff, .out = fill, .x0 = 0xffe0 },
    .{ .text = "fcvtzs w0, h1", .insn = 0x1ef8_0020, .v1 = 0x7bff, .out = fill, .x0 = 0xffe0 },
    .{ .text = "fcvtzu w0, h1", .insn = 0x1ef9_0020, .v1 = 0x7bff, .out = fill, .x0 = 0xffe0 },
    .{ .text = "fcvtzs w0, h1, #20", .insn = 0x1ed8_b020, .v1 = 0xc700, .out = fill, .x0 = 0xff90_0000 },
    .{ .text = "scvtf h0, w1", .insn = 0x1ee2_0020, .x1 = 0xffff_ff01, .out = 0xdbf8 },
    .{ .text = "scvtf h0, w1", .insn = 0x1ee2_0020, .x1 = 0x7fff_ffff, .out = 0x7c00, .fpsr_after = fp.ofc | ixc },
    .{ .text = "ucvtf h0, w1", .insn = 0x1ee3_0020, .x1 = 0xffef, .out = 0x7bff, .fpsr_after = ixc },
    .{ .text = "ucvtf h0, x1", .insn = 0x9ee3_0020, .x1 = 0xfff1, .out = 0x7c00, .fpsr_after = fp.ofc | ixc },
    .{ .text = "scvtf h0, x1", .insn = 0x9ee2_0020, .x1 = 0xffff_ffff_ffff_f7ff, .out = 0xe800, .fpsr_after = ixc },
    .{ .text = "scvtf h0, w1, #31", .insn = 0x1ec2_8420, .x1 = 0x8000_0001, .out = 0xbc00, .fpsr_after = ixc },
    .{ .text = "ucvtf h0, x1, #40", .insn = 0x9ec3_6020, .x1 = 0x12_3456_789a, .out = 0x2c8d, .fpsr_after = ixc },
    .{ .text = "fmov w0, h1", .insn = 0x1ee6_0020, .v1 = 0xffff_1234_f678, .out = fill, .x0 = 0xf678 },
    .{ .text = "fmov x0, h1", .insn = 0x9ee6_0020, .v1 = 0xffff_1234_f678, .out = fill, .x0 = 0xf678 },
    .{ .text = "fmov h0, w1", .insn = 0x1ee7_0020, .x1 = 0x1234_5678, .out = 0x5678 },
    .{ .text = "fmov h0, x1", .insn = 0x9ee7_0020, .x1 = 0x1234_5678, .out = 0x5678 },
    .{ .text = "fcvt s0, h1", .insn = 0x1ee2_4020, .v1 = 1, .fpcr = fp.fpcr_fz16, .out = 0x3380_0000 },
    .{ .text = "fcvt h0, s1", .insn = 0x1e23_c020, .v1 = 0x3300_0001, .fpcr = fp.fpcr_fz16, .out = 1, .fpsr_after = fp.ufc | ixc },
    .{ .text = "fcvt h0, d1", .insn = 0x1e63_c020, .v1 = 0x3ff0_0200_0000_0001, .out = 0x3c01, .fpsr_after = ixc },
    .{ .text = "fcvt d0, h1", .insn = 0x1ee2_c020, .v1 = 0xfd01, .out = 0xfffc_0400_0000_0000, .fpsr_after = ioc },

    // Half to single precision multiply-add (FEAT_FHM).
    .{ .text = "fmlal v0.2s, v1.2h, v2.2h", .insn = 0x0e22_ec20, .v0 = 0x40e8_613f_bf96_30b4_bff5_a295_7fc0_0001, .v1 = 0x3669_b02a_5640_334f_4fbf_bec8_7e01_3555, .v2 = 0xbdc1_c957_35d1_4c2e_cd82_4235_4248, .fpcr = fp.fpcr_dn, .out = 0x7fc0_0000_7fc0_0000 },
    .{ .text = "fmlal v0.2s, v1.2h, v2.h[1]", .insn = 0x0f92_0020, .v0 = 0xc094_629c_4005_6760_7f80_0000_c016_146e, .v1 = 0x4100_5640_7bff_5640_487b_c5bf_fc00_cfaa, .v2 = 0x2e66_8000_fbff_4600_39a1_5640_bc00_3c00, .out = 0x7f80_0000_41e2_7d72, .fpsr_after = ixc },
    .{ .text = "fmlal v0.4s, v1.4h, v2.4h", .insn = 0x4e22_ec20, .v0 = 0x3f80_0000_c042_7685_bfa7_a6bc_0000_0000, .v1 = 0x7c03_391e_c886_c51d_fd04_8000_c630_ca34, .v2 = 0x7bff_c337_8000_3c00_3ed5_4eea_c4bb_c095, .out = 0xffe0_8000_c042_7685_41df_ae14_41e3_6220, .fpsr_after = ioc | ixc },
    .{ .text = "fmlal v0.4s, v1.4h, v2.h[2]", .insn = 0x4fa2_0020, .v0 = 0x4048_efef_7f80_0000_3ee6_9843_401f_9cf8, .v1 = 0x4990_fbff_bca2_b6e0_bd41_4b4a_fd04_c488, .v2 = 0xbc00_83ff_4100_38ec_2e66_7bff_0400_b925, .out = 0xc7a8_096a_7f80_0000_ffe0_8000_c890_ed90, .fpsr_after = ioc | ixc },
    .{ .text = "fmlsl v0.2s, v1.2h, v2.2h", .insn = 0x0ea2_ec20, .v0 = 0x3f24_ebe5_7f7f_ffff_8000_0000_3ed6_4a4c, .v1 = 0xb4df_fd04_3555_3555_5640_be64_bf73_3c4e, .v2 = 0xc423_3675_3c00_4248_c8c9_c1dc_c828_cb78, .out = 0xc177_afc0_4183_f369, .fpsr_after = ixc },
    .{ .text = "fmlsl v0.2s, v1.2h, v2.h[5]", .insn = 0x0f92_4820, .v0 = 0xbf8f_4499_3e03_31ea_bedd_301a_40db_2839, .v1 = 0x4248_cecb_c500_41c1_7bff_c194_b8ad_3829, .v2 = 0x7e01_2e66_5640_3014_b951_7bff_0000_3c00, .fpcr = fp.fpcr_fz16, .out = 0x4268_0fa0_c234_9cf9, .fpsr_after = ixc },
    .{ .text = "fmlsl v0.4s, v1.4h, v2.4h", .insn = 0x4ea2_ec20, .v0 = 0x4011_53a3_c040_0000_40ff_dce1_be1f_fdef, .v1 = 0x2e66_b33d_fc00_3e00_7e01_4100_47ba_3a27, .v2 = 0x2e66_36bc_3555_3a15_440c_bb4d_2e66_fc00, .fpcr = fp.fpcr_fz, .out = 0xffc0_2000_bf37_f000_40e7_24d3_7f80_0000 },
    .{ .text = "fmlsl v0.4s, v1.4h, v2.h[4]", .insn = 0x4f82_4820, .v0 = 0x8000_0000_c017_e021_3f7c_0421_3e90_dcc9, .v1 = 0xbf31_b506_43c9_0000_3e10_c818_35ca_b75f, .v2 = 0xfc00_c7b0_4ad9_0400_3dfb_fbff_cad6_7bff, .out = 0xb8c2_0000_c017_d7f1_3f7c_02ae_3e90_e078, .fpsr_after = ixc },
    .{ .text = "fmlal2 v0.2s, v1.2h, v2.2h", .insn = 0x2e22_cc20, .v0 = 0x3f00_0000_40b6_8512_bf80_0000_c040_0000, .v1 = 0x5640_4ae1_cc1f_fc00_b17e_327a_cd26_3555, .v2 = 0xfe02_3e00_ccc6_c795_7bff_bd10_0000_3026, .out = 0xc62f_ae08_c050_64d0 },
    .{ .text = "fmlal2 v0.2s, v1.2h, v2.h[3]", .insn = 0x2fb2_8020, .v0 = 0x404d_9372_7f80_0000_40bb_b370_0000_0001, .v1 = 0x7bff_b294_c42b_7c00_3555_3efc_fe02_3e00, .v2 = 0xfc00_b469_8000_3cf4_429e_3386_0000_c44a, .out = 0x40de_fbe6_40b8_de20, .fpsr_after = ixc },
    .{ .text = "fmlal2 v0.4s, v1.4h, v2.4h", .insn = 0x6e22_cc20, .v0 = 0x3f80_0000_4096_5455_4049_0fdb_c0ac_cab3, .v1 = 0x4faa_3afe_3e52_fbff_83ff_fc00_7c00_b5b2, .v2 = 0x31ba_4621_4b4d_be94_c5d5_3e00_41af_4b57, .out = 0x40cf_8e10_4120_dfa6_41d1_b4a3_47d2_62fd, .fpsr_after = ixc },
    .{ .text = "fmlal2 v0.4s, v1.4h, v2.h[4]", .insn = 0x6f82_8820, .v0 = 0x7f7f_ffff_c013_9e63_3e65_1bb8, .v1 = 0xc7a5_7bff_0400_cf27_b264_fd04_4aea_0001, .v2 = 0x4bdc_7e01_cd65_3c00_0000_bbed_3e00_83ff, .fpcr = fp.fpcr_dn, .out = 0xc0f4_a000_7f7f_ffff_c013_9d63_c1e3_15c9, .fpsr_after = ixc },
    .{ .text = "fmlsl2 v0.2s, v1.2h, v2.2h", .insn = 0x2ea2_cc20, .v0 = 0xc040_0000_c0a3_2b52_ff80_0002_7f80_0000, .v1 = 0x1_3f8a_3105_0000_44a6_c336_bc00_3239, .v2 = 0xfbff_3c00_c56b_3e0d_b94f_3555_cd4c_386c, .out = 0xffc0_0002_7f80_0000, .fpsr_after = ioc },
    .{ .text = "fmlsl2 v0.2s, v1.2h, v2.h[7]", .insn = 0x2fb2_c820, .v0 = 0x7f80_0000_bfa8_75db_3f00_0000_3f18_d101, .v1 = 0xc9c5_cb19_3555_83ff_0000_fc00_c500_c500, .v2 = 0x457d_485a_cbf0_fd04_30d3_0001_3c00_c711, .fpcr = fp.fpcr_fz16, .out = 0x3f00_0000_7f80_0000 },
    .{ .text = "fmlsl2 v0.4s, v1.4h, v2.4h", .insn = 0x6ea2_cc20, .v0 = 0xc032_b890_4049_0fdb_3e35_0ee7_3400_0001, .v1 = 0xc500_0001_c9b2_3295_7bff_3973_bc35_b3f6, .v2 = 0x3555_494a_fbff_c933_b0f9_bb30_8000_c37b, .out = 0xbf90_2920_4049_0fd8_c936_2935_4008_e2bd, .fpsr_after = ixc },
    .{ .text = "fmlsl2 v0.4s, v1.4h, v2.h[0]", .insn = 0x6f82_c020, .v0 = 0xc010_6c9c_4049_0fdb_c062_6914_bf80_0000, .v1 = 0xccd1_4eca_c500_30a2_bdab_4c5a_3555_3671, .v2 = 0xfe02_3e00_c96a_2e66_ce0c_3e00_b661_0000, .fpcr = fp.fpcr_fz, .out = 0xc010_6c9c_4049_0fdb_c062_6914_bf80_0000 },

    // Complex numbers (FEAT_FCMA).
    .{ .text = "fcmla v0.4h, v1.4h, v2.4h, #0", .insn = 0x2e42_c420, .v0 = 0xbd08_4379_fd04_0001_ce83_3e0c_7bff_fd04, .v1 = 0xc015_c5bd_c1f7_3f8d_3e00_0000_3e00_c500, .v2 = 0xceed_4100_c7f2_8000_c67d_fe02_4509_0000, .out = 0xce83_fe02_7bfe_ff04, .fpsr_after = ioc | ixc },
    .{ .text = "fcmla v0.4h, v1.4h, v2.4h, #90", .insn = 0x2e42_cc20, .v0 = 0xfbff_3e00_4248_8000_3c00_bd7b_4767_3e00, .v1 = 0x4b37_fe02_c323_4bac_450e_303c_c275_4523, .v2 = 0x4b9e_b02c_b5ee_432a_83ff_43f3_c16d_7c00, .fpcr = fp.fpcr_fz16, .out = 0x4d46_bd7b_fc00_c742, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4h, v1.4h, v2.4h, #180", .insn = 0x2e42_d420, .v0 = 0x2e66_fc00_cbd9_ce44_2e66_b376_cadf_3b27, .v1 = 0x38ca_0001_5640_cd37_b856_2e66_4bed_cb3a, .v2 = 0x8000_31d6_39f6_3703_47c3_31ee_c727_353b, .out = 0xb968_b407_d752_459e, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4h, v1.4h, v2.4h, #270", .insn = 0x2e42_dc20, .v0 = 0xb599_3c00_bfab_3a6d_3d1a_33c5_b71e_fbff, .v1 = 0xb8ca_bc00_4100_2e66_3d58_3e58_fbff_0001, .v2 = 0x4bfa_31ac_fbff_5640_b150_301d_bf82_7bff, .out = 0x3c6a_2561_7c00_7b03, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fcadd v0.4h, v1.4h, v2.4h, #90", .insn = 0x2e42_e420, .v1 = 0x83ff_310b_35e2_4500_c500_33f4_3b83_3c00, .v2 = 0xba35_0000_0001_b3d9_bc00_b699_3c00_3555, .out = 0xc56a_3cfe_3d17_0000, .fpsr_after = ixc },
    .{ .text = "fcadd v0.4h, v1.4h, v2.4h, #270", .insn = 0x2e42_f420, .v1 = 0x400_b60d_3076_cdde_3d31_7e01_2e66_33dd, .v2 = 0xc6f5_3c00_7bff_7e01_4100_bc00_4f0e_ce6f, .out = 0x4098_7e01_4e75_4f1e, .fpsr_after = ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.8h, #0", .insn = 0x6e42_c420, .v0 = 0xbc00_4100_b239_b6e5_c500_b0d7_3fee_c97d, .v1 = 0xceff_c018_4071_bcde_7bff_bb6e_c62b_83ff, .v2 = 0x4d9d_3d95_0400_4076_bc00_48af_0001_b37f, .fpcr = fp.fpcr_fz16, .out = 0xd1df_b5b4_b23a_c24a_c412_c86d_3fee_c97d, .fpsr_after = ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.8h, #90", .insn = 0x6e42_cc20, .v0 = 0x4eb8_b54b_4f71_3555_c9d7_8000_83ff_44b2, .v1 = 0xce28_3afa_379b_4fdc_b42d_c67e_0400_5640, .v2 = 0xc500_fc00_3555_bdf3_3939_fe02_2e66_8000, .out = 0x7c00_d7b7_4f44_3198_fe02_3174_83ff_44b2, .fpsr_after = ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.8h, #180", .insn = 0x6e42_d420, .v0 = 0xb1aa_caa0_bc78_4100_b9b1_cd90_0000_c500, .v1 = 0x3e00_b013_4446_fbff_3284_cd10_4cd9_cab5, .v2 = 0x34bb_7bff_b658_4189_83ff_0000_7c00_4004, .out = 0xb076_7011_f657_7c00_b9b4_cd90_7c00_4d7c, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.8h, #270", .insn = 0x6e42_dc20, .v0 = 0xc778_7c00_c4ce_c3e6_350a_bc00_3e00_c1bf, .v1 = 0xb9ec_2e66_7c03_3555_2e66_fc00_b889_c704, .v2 = 0xb4bc_b12e_cef0_8000_fbff_c4c2_b491_4a24, .out = 0xc797_7c00_7e03_7e03_3a53_ee65_483b_c16c, .fpsr_after = ioc | ixc },
    .{ .text = "fcadd v0.8h, v1.8h, v2.8h, #90", .insn = 0x6e42_e420, .v1 = 0xb4b2_3000_40b3_48e0_4248_0001_3e0f_3d04, .v2 = 0x44fd_322b_32c0_4a32_405c_bc47_bc00_c119, .fpcr = fp.fpcr_fz16, .out = 0xae72_c4dd_4b5f_48c5_4024_c05c_bc23_4082, .fpsr_after = ixc },
    .{ .text = "fcadd v0.8h, v1.8h, v2.8h, #270", .insn = 0x6e42_f420, .v1 = 0x40ec_fe02_4ec8_4614_0001_3c00_2e66_7e01, .v2 = 0xfd04_b6c8_0400_3bac_4100_fc00_bc00_bc00, .fpcr = fp.fpcr_fz16, .out = 0x41c5_ff04_4e8b_4614_7c00_4300_3c66_7e01, .fpsr_after = ioc | ixc },
    .{ .text = "fcmla v0.2s, v1.2s, v2.2s, #0", .insn = 0x2e82_c420, .v0 = 0x3f80_0000_4086_e5de_0000_0001_4033_22d9, .v1 = 0x8000_0000_40fd_7bfb_3400_0001_3ef4_a80d, .v2 = 0xbfbd_961d_7f80_0000_3fb7_d03c_40c4_5668, .fpcr = fp.fpcr_fz, .out = 0x3f2f_ab23_40b7_630b, .fpsr_after = ixc | fp.idc },
    .{ .text = "fcmla v0.2s, v1.2s, v2.2s, #90", .insn = 0x2e82_cc20, .v0 = 0x40c0_7040_7fc0_0001_7fc0_0001_bf1c_4738, .v1 = 0xc0a9_4a93_3fb3_511f_3f93_02ce_3ffc_84f2, .v2 = 0x7f80_0000_3f80_0000_0000_0000_0000_0001, .fpcr = fp.fpcr_fz16, .out = 0x7fc0_0001_bf1c_4738 },
    .{ .text = "fcmla v0.2s, v1.2s, v2.2s, #180", .insn = 0x2e82_d420, .v0 = 0xbee9_cdf6_0000_0001_bf80_0000_4049_0fdb, .v1 = 0x3e11_33a1_4098_ab18_3e3b_6f1b_bf80_0000, .v2 = 0x8000_0000_3f92_32f8_3f12_30c3_be65_f5c4, .fpcr = fp.fpcr_fz16, .out = 0xbedb_9e7a_403a_b07f, .fpsr_after = ixc },
    .{ .text = "fcmla v0.2s, v1.2s, v2.2s, #270", .insn = 0x2e82_dc20, .v0 = 0x4090_ace0_bff3_fcb4_406e_449f, .v1 = 0xbfa2_b91d_bf34_4004_3f80_0000_bfe9_c98c, .v2 = 0x3e77_74da_c017_cf96_3fca_4c03_3e80_f06b, .out = 0xc00a_1c67_40a9_b550, .fpsr_after = ixc },
    .{ .text = "fcadd v0.2s, v1.2s, v2.2s, #90", .insn = 0x2e82_e420, .v1 = 0x3f7f_4672_bf89_c788_3f80_0000_0000_0000, .v2 = 0xff80_0002_bf07_2d1f_3f00_0000_7fc0_0001, .fpcr = fp.fpcr_fz, .out = 0x7fc0_0001_bf00_0000 },
    .{ .text = "fcadd v0.2s, v1.2s, v2.2s, #270", .insn = 0x2e82_f420, .v1 = 0x8000_0000_4013_dcca_7f80_0000_0000_0000, .v2 = 0xbec8_7d13_be39_a258_3e8c_bbf2_be5e_6307, .out = 0x7f80_0000_3e8c_bbf2 },
    .{ .text = "fcmla v0.4s, v1.4s, v2.4s, #0", .insn = 0x6e82_c420, .v0 = 0x3ee0_bda3_bf80_0000_7f7f_ffff_bf64_96fb, .v1 = 0x4049_0fdb_7fc0_0001_bfeb_f38e_7f80_0000, .v2 = 0x7f7f_ffff_3fc8_97b6_7f7f_ffff_7f80_0000, .out = 0x7fc0_0001_7fc0_0001_7f80_0000_7f80_0000 },
    .{ .text = "fcmla v0.4s, v1.4s, v2.4s, #90", .insn = 0x6e82_cc20, .v0 = 0xbf06_e327_3e3c_a521_3f8f_4fe2_be8d_8549, .v1 = 0x4049_0fdb_ff80_0002_ff80_0002_8000_0000, .v2 = 0x3400_0001_c0a5_8679_bfaa_f66c_3ec3_4312, .fpcr = fp.fpcr_fz16, .out = 0xc186_37ef_3e3c_a508_ffc0_0002_ffc0_0002, .fpsr_after = ioc | ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.4s, #180", .insn = 0x6e82_d420, .v0 = 0x409e_dcc7_4085_e560_bf80_0000_ff80_0002, .v1 = 0xbf4e_81d9_bf6d_3059_bf90_1ef7_3400_0001, .v2 = 0x401b_1fec_7fc0_0001_3f57_56ef_3f80_0000, .out = 0x40e6_b9b4_ffc0_0001_bf80_0001_ffc0_0002, .fpsr_after = ioc | ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.4s, #270", .insn = 0x6e82_dc20, .v0 = 0x4065_8068_bf98_0d5a_4049_0fdb_3fd0_0bb2, .v1 = 0x8000_0000_7f80_0000_bea7_dc77, .v2 = 0x402a_092b_7f7f_ffff_c0d7_48e5_bed6_8c7d, .out = 0x4065_8068_bf98_0d5a_7f80_0000_ff80_0000 },
    .{ .text = "fcadd v0.4s, v1.4s, v2.4s, #90", .insn = 0x6e82_e420, .v1 = 0x40ee_8c4e_3f80_0000_0000_0001_3f38_f8c5, .v2 = 0x3f80_0000_3f67_23fc_3f00_0000_be0a_2c7c, .out = 0x4105_b867_0000_0000_be0a_2c7c_3e63_e314, .fpsr_after = ixc },
    .{ .text = "fcadd v0.4s, v1.4s, v2.4s, #270", .insn = 0x6e82_f420, .v1 = 0x4003_806d_3400_0001_3e25_92eb_8000_0000, .v2 = 0x3ecf_1e32_c06c_e8ef_bf3c_e3eb_c099_b560, .out = 0x40b8_34ae_3ecf_1e36_409e_e1f7_bf3c_e3eb, .fpsr_after = ixc },
    .{ .text = "fcmla v0.2d, v1.2d, v2.2d, #0", .insn = 0x6ec2_c420, .v0 = 0xbff0_0000_0000_0000_3fee_6971_6895_5f59, .v1 = 0x8000_0000_0000_0000_c01c_ada9_4612_af92, .v2 = 0x4006_fdbf_ee1e_7c51_3ff0_0000_0000_0000, .out = 0xc035_9acd_6470_23e1_c018_e07b_1900_03a7, .fpsr_after = ixc },
    .{ .text = "fcmla v0.2d, v1.2d, v2.2d, #90", .insn = 0x6ec2_cc20, .v0 = 0x8000_0000_0000_0000_401e_257b_81cb_a6e6, .v1 = 0xbff0_0000_0000_0000, .v2 = 0x3fd5_5555_5555_5555_3fe0_ff43_e790_3167, .fpcr = fp.fpcr_fz16, .out = 0x401e_257b_81cb_a6e6 },
    .{ .text = "fcmla v0.2d, v1.2d, v2.2d, #180", .insn = 0x6ec2_d420, .v0 = 0xbfff_d828_f02d_4d60_7ff0_0000_0000_0000, .v1 = 0xc01e_45ee_3ef0_3f65_3ffe_58fb_59da_ff56, .v2 = 0x8000_0000_0000_0000, .out = 0xbfff_d828_f02d_4d60_7ff0_0000_0000_0000 },
    .{ .text = "fcmla v0.2d, v1.2d, v2.2d, #270", .insn = 0x6ec2_dc20, .v0 = 0xbfe7_c93b_b3ef_a992_400a_c1d0_dfc2_d0c1, .v1 = 0x4009_9cdb_60bc_9650_4009_21fb_5444_2d18, .v2 = 0xbfee_1655_42c7_61bd_3ff0_7321_859c_f045, .out = 0xc010_23bb_aff3_aea0_3fd5_6719_012d_789a, .fpsr_after = ixc },
    .{ .text = "fcadd v0.2d, v1.2d, v2.2d, #90", .insn = 0x6ec2_e420, .v1 = 0x4011_649d_c456_f7dc_bfea_2886_8e97_e46f, .v2 = 0x3fe7_174d_8d27_6ec2_4010_1036_34da_2473, .out = 0x4020_ba69_fc98_8e28_bff8_9fea_0ddf_a998, .fpsr_after = ixc },
    .{ .text = "fcadd v0.2d, v1.2d, v2.2d, #270", .insn = 0x6ec2_f420, .v1 = 0x7ff0_0000_0000_0000_4004_3c14_3695_5a97, .v2 = 0xbff0_0000_0000_0000_c00c_26ea_3657_9ba0, .out = 0x7ff0_0000_0000_0000_3ff8_7828_6d2a_b52e },
    .{ .text = "fcmla v0.4h, v1.4h, v2.h[1], #0", .insn = 0x2f62_1020, .v0 = 0xb029_c0ba_4667_83ff_c394_2e66_b63f_3e00, .v1 = 0x83ff_323a_342d_c3e3_3c00_b2f8_3899_ccff, .v2 = 0x3890_3555_4baf_caaf_8000_fbff_4061_7bff, .out = 0xc394_72f7_b63f_7c00, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.h[3], #90", .insn = 0x6f62_3820, .v0 = 0x3082_0001_3e3a_4971_3e00_0400_0001_b70f, .v1 = 0xc500_b93b_ca33_7c00_4964_47d2_bcd2_5640, .v2 = 0x3ba0_8000_3c00_c588_0001_3e00_4ccf_b945, .out = 0x3082_44c4_3e3a_4dad_3e00_c923_0001_39a9, .fpsr_after = ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.h[2], #180", .insn = 0x6f42_5820, .v0 = 0xc500_cee7_4248_4565_3bb1_7bff_fbff_4501, .v1 = 0xc80a_3e00_0001_be14_c8c4_4100_b9f0_fc00, .v2 = 0x7c00_bc00_c67c_7bff_5640_c3a2_bd55_3555, .out = 0x44ba_fc00_c6b6_7c00_4c4b_fc00_fc00_7c00, .fpsr_after = fp.ofc | ixc },
    .{ .text = "fcmla v0.8h, v1.8h, v2.h[1], #270", .insn = 0x6f62_7020, .v0 = 0x49ab_4248_83ff_4100_bc00_cb6d_b904_3555, .v1 = 0x400_35f0_2e66_4248_2e66_7bff_b40e_3c00, .v2 = 0x83ff_5640_c82e_8000_0400_bc00_c383_bf90, .out = 0x49ab_4248_2e65_4100_bb33_cb6d_bb0b_3555, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.s[0], #0", .insn = 0x6f82_1020, .v0 = 0x8000_0000_0000_0001_c09a_b0d7_3f80_0000, .v1 = 0x3400_0001_bfe7_fd99_3f80_0000_40b9_6839, .v2 = 0x400f_a3da_c09d_1ca0_c011_0f58_bf69_b7fe, .out = 0x4083_748b_3fd3_cc8d_c18f_bb5b_c089_451d, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.s[1], #90", .insn = 0x6f82_3820, .v0 = 0x406a_7c67_bf80_0000_c040_0000_3f00_0000, .v1 = 0x1_7f80_0000_3f76_5f2b_40db_3d85, .v2 = 0x1_7f80_0000_3e7c_a3f7_3f80_0000, .out = 0x7f80_0000_bf80_0000_7f80_0000_3f00_0000, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.s[1], #180", .insn = 0x6f82_5820, .v0 = 0x3400_0001_7f80_0000_bf80_0000_c0b0_85dc, .v1 = 0xc0a6_83bf_c0b2_2c19_3400_0001_405a_9d04, .v2 = 0x8000_0000_3fb8_aa01_bea0_c2f2_4072_2fc4, .out = 0x3400_0001_7f80_0000_bf80_0000_c127_1bf2, .fpsr_after = ixc },
    .{ .text = "fcmla v0.4s, v1.4s, v2.s[0], #270", .insn = 0x6f82_7020, .v0 = 0x3e75_4a24_bf80_0000_bf3c_48a9_0000_0001, .v1 = 0x7f7f_ffff_c040_0000_3f00_0000_c014_78ad, .v2 = 0x3f00_0000_8000_0000_0000_0000_bffd_4c06, .out = 0x7f80_0000_bf80_0000_3e82_06ba_0000_0001, .fpsr_after = fp.ofc | ixc },

    // JavaScript conversion (FEAT_JSCVT).
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0x3ff0_0000_0000_0000, .out = fill, .x0 = 1, .flags = 0b0100 },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0x8000_0000_0000_0000, .out = fill, .x0 = 0, .flags = 0b0000 },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0xbff8_0000_0000_0000, .out = fill, .x0 = 0xffff_ffff, .flags = 0b0000, .fpsr_after = ixc },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0x41e0_0000_0000_0000, .out = fill, .x0 = 0x8000_0000, .flags = 0b0000, .fpsr_after = ioc },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0xc1e0_0000_0000_0000, .out = fill, .x0 = 0x8000_0000, .flags = 0b0100 },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0xc1f0_0000_0054_0000, .out = fill, .x0 = 0xffff_fffb, .flags = 0b0000, .fpsr_after = ioc },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0x7ff8_0000_0000_0000, .out = fill, .x0 = 0, .flags = 0b0000, .fpsr_after = ioc },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 0x7e37_e43c_8800_759c, .out = fill, .x0 = 0, .flags = 0b0000, .fpsr_after = ioc },
    .{ .text = "fjcvtzs w0, d1", .insn = 0x1e7e_0020, .v1 = 1, .fpcr = fp.fpcr_fz, .out = fill, .x0 = 0, .flags = 0b0000, .fpsr_after = fp.idc },

    // Status registers.
    .{ .text = "mrs x0, fpsr", .insn = 0xd53b_4420, .fpsr = 0x0800_0010, .out = fill, .x0 = 0x0800_0010, .fpsr_after = 0x0800_0010 },
    .{ .text = "msr fpcr, x1", .insn = 0xd51b_4401, .x1 = 0xffff_ffff, .out = fill, .fpcr_after = 0x07c8_0000 },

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
