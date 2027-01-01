//! A wasm validator for the modules the JIT emits, for the host tests (which can't load wasm,
//! and node can't load memory64). It checks the module shape module.zig produces and type-checks
//! the function body like the spec's validation algorithm, for the opcodes in `emit.Op`.

const std = @import("std");
const emit = @import("emit.zig");
const Op = emit.Op;
const SimdOp = @import("emit_simd.zig").Op;

pub const Error = error{
    Truncated,
    BadHeader,
    BadSection,
    BadType,
    BadImport,
    BadExport,
    BadCode,
    BadLocal,
    BadMemarg,
    BadLabel,
    UnknownOpcode,
    TypeMismatch,
    StackHeight,
    TrailingBytes,
};

const T = enum { i32, i64, v128, unknown };

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.bytes.len) return error.Truncated;
        r.pos += 1;
        return r.bytes[r.pos - 1];
    }

    fn expect(r: *Reader, s: []const u8, err: Error) Error!void {
        for (s) |c| if (try r.byte() != c) return err;
    }

    fn uleb(r: *Reader, comptime U: type) Error!U {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            if (shift >= @bitSizeOf(U)) return error.BadCode;
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 == 0) break;
        }
        return std.math.cast(U, v) orelse error.BadCode;
    }

    fn sleb(r: *Reader, bits: u7) Error!void {
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            shift += 7;
            if (b & 0x80 == 0) break;
            if (shift >= bits + 7) return error.BadCode;
        }
    }

    /// A section with the given id; returns a reader over its contents.
    fn section(r: *Reader, id: u8) Error!Reader {
        if (try r.byte() != id) return error.BadSection;
        const len = try r.uleb(u32);
        if (r.bytes.len - r.pos < len) return error.Truncated;
        const s: Reader = .{ .bytes = r.bytes[r.pos..][0..len] };
        r.pos += len;
        return s;
    }

    fn done(r: *const Reader) Error!void {
        if (r.pos != r.bytes.len) return error.TrailingBytes;
    }
};

/// The custom section of the region function's branch hints: offsets in ascending order of `if`
/// or `br_if` opcodes in `body` (from the locals' declarations on), each hint one byte, 0 or 1.
fn branchHints(section: Reader, body: []const u8) Error!void {
    var r = section;
    const name = "metadata.code.branch_hint";
    if (try r.uleb(u32) != name.len) return error.BadSection;
    try r.expect(name, error.BadSection);
    try r.expect(&.{ 1, 1 }, error.BadSection);
    const n = try r.uleb(u32);
    var last: ?u32 = null;
    for (0..n) |_| {
        const offset = try r.uleb(u32);
        if (last) |l| if (offset <= l) return error.BadSection;
        last = offset;
        if (offset >= body.len) return error.BadSection;
        if (body[offset] != @intFromEnum(Op.@"if") and body[offset] != @intFromEnum(Op.br_if)) return error.BadSection;
        try r.expect(&.{1}, error.BadSection);
        if (try r.byte() > 1) return error.BadSection;
    }
    try r.done();
}

fn valType(b: u8) Error!T {
    return switch (b) {
        0x7f => .i32,
        0x7e => .i64,
        0x7b => .v128,
        else => error.BadType,
    };
}

/// Validates a JIT module for the given memory size.
pub fn module(bytes: []const u8, memory64: bool) Error!void {
    const addr: T = if (memory64) .i64 else .i32;
    var r: Reader = .{ .bytes = bytes };
    try r.expect("\x00asm\x01\x00\x00\x00", error.BadHeader);

    // Type 0: the region function; type 1: the helper; type 2: the swap of fast TLB ways.
    var types = try r.section(1);
    try types.expect(&.{ 3, 0x60, 4 }, error.BadType);
    var params: [4]T = undefined;
    for (&params) |*t| t.* = try valType(try types.byte());
    if (!std.mem.eql(T, &params, &.{ addr, .i32, .i64, .i32 })) return error.BadType;
    try types.expect(&.{ 1, 0x7f, 0x60, 4 }, error.BadType);
    if (try valType(try types.byte()) != addr) return error.BadType;
    try types.expect(&.{ 0x7f, 0x7f, 0x7e, 1, 0x7e, 0x60, 1 }, error.BadType);
    if (try valType(try types.byte()) != addr) return error.BadType;
    try types.expect(&.{0}, error.BadType);
    try types.done();

    var imports = try r.section(2);
    try imports.expect(&.{ 2, 1, 'e', 1, 'm', 0x02 }, error.BadImport);
    if (try imports.byte() != @as(u8, if (memory64) 0x07 else 0x03)) return error.BadImport;
    _ = try imports.uleb(u64);
    const max_pages = try imports.uleb(u64);
    if (max_pages > @as(u64, if (memory64) 262144 else 65536)) return error.BadImport;
    try imports.expect(&.{ 1, 'e', 1, 's', 0x00, 1 }, error.BadImport);
    try imports.done();

    var functions = try r.section(3);
    try functions.expect(&.{ 2, 0, 2 }, error.BadSection);
    try functions.done();

    var exports = try r.section(7);
    try exports.expect(&.{ 1, 1, 'f', 0x00, 1 }, error.BadExport);
    try exports.done();

    // The branch hints, if any (module.zig).
    const hints: ?Reader = if (r.pos < r.bytes.len and r.bytes[r.pos] == 0) try r.section(0) else null;

    var code = try r.section(10);
    try code.expect(&.{2}, error.BadCode);
    const size = try code.uleb(u32);
    if (code.bytes.len - code.pos < size) return error.Truncated;
    var body: Reader = .{ .bytes = code.bytes[code.pos..][0..size] };
    code.pos += size;
    try function(&body, params, memory64);
    if (hints) |h| try branchHints(h, body.bytes);
    // The swap, always the same bytes.
    var swap_buf: [256]u8 = undefined;
    var swap: emit.Writer = .{ .buf = &swap_buf };
    emit.swapWays(&swap);
    try code.expect(swap.written(), error.BadCode);
    try code.done();
    try r.done();
}

const Frame = struct {
    op: Op,
    result: ?T,
    height: usize,
    unreachable_: bool = false,
};

const Checker = struct {
    stack: [256]T = undefined,
    height: usize = 0,
    frames: [128]Frame = undefined,
    depth: usize = 0,

    fn top(c: *Checker) *Frame {
        return &c.frames[c.depth - 1];
    }

    fn push(c: *Checker, t: T) Error!void {
        if (c.height == c.stack.len) return error.StackHeight;
        c.stack[c.height] = t;
        c.height += 1;
    }

    fn pop(c: *Checker, want: T) Error!T {
        const f = c.top();
        if (c.height == f.height) {
            if (f.unreachable_) return want;
            return error.StackHeight;
        }
        c.height -= 1;
        const t = c.stack[c.height];
        if (t != want and t != .unknown and want != .unknown) return error.TypeMismatch;
        return if (t == .unknown) want else t;
    }

    fn open(c: *Checker, op: Op, result: ?T) Error!void {
        if (c.depth == c.frames.len) return error.StackHeight;
        c.frames[c.depth] = .{ .op = op, .result = result, .height = c.height };
        c.depth += 1;
    }

    /// Pops the frame's results and checks the stack is back at its height.
    fn closeCheck(c: *Checker) Error!void {
        const f = c.top();
        if (f.result) |t| _ = try c.pop(t);
        if (c.height != f.height) return error.StackHeight;
    }

    fn setUnreachable(c: *Checker) void {
        c.height = c.top().height;
        c.top().unreachable_ = true;
    }

    fn label(c: *Checker, depth: u32) Error!?T {
        if (depth >= c.depth) return error.BadLabel;
        const f = c.frames[c.depth - 1 - depth];
        return if (f.op == .loop) null else f.result;
    }

    fn unary(c: *Checker, in: T, out: T) Error!void {
        _ = try c.pop(in);
        try c.push(out);
    }

    fn binary(c: *Checker, in: T, out: T) Error!void {
        _ = try c.pop(in);
        _ = try c.pop(in);
        try c.push(out);
    }
};

fn blockType(b: u8) Error!?T {
    if (b == emit.void_block) return null;
    return try valType(b);
}

fn memarg(r: *Reader, natural: u8, memory64: bool) Error!void {
    if (try r.byte() > natural) return error.BadMemarg;
    const offset = r.uleb(u64) catch return error.BadMemarg;
    if (!memory64 and offset > std.math.maxInt(u32)) return error.BadMemarg;
}

fn function(r: *Reader, params: [4]T, memory64: bool) Error!void {
    const addr: T = if (memory64) .i64 else .i32;
    var locals: [8192]T = undefined;
    var n_locals: usize = params.len;
    @memcpy(locals[0..params.len], &params);
    const groups = try r.uleb(u32);
    for (0..groups) |_| {
        const count = try r.uleb(u32);
        const t = try valType(try r.byte());
        if (locals.len - n_locals < count) return error.BadLocal;
        @memset(locals[n_locals..][0..count], t);
        n_locals += count;
    }

    var c: Checker = .{};
    try c.open(.block, .i32); // the function's own frame
    while (c.depth > 0) {
        const op: Op = @enumFromInt(try r.byte());
        switch (op) {
            .@"unreachable" => c.setUnreachable(),
            .block, .loop, .@"if" => {
                const result = try blockType(try r.byte());
                if (op == .@"if") _ = try c.pop(.i32);
                try c.open(op, result);
            },
            .@"else" => {
                if (c.top().op != .@"if") return error.BadCode;
                try c.closeCheck();
                c.top().op = .@"else";
                c.top().unreachable_ = false;
            },
            .end => {
                try c.closeCheck();
                const f = c.top().*;
                if (f.op == .@"if" and f.result != null) return error.TypeMismatch; // no else
                c.depth -= 1;
                if (f.result) |t| try c.push(t);
            },
            .br => {
                if (try c.label(try r.uleb(u32))) |t| _ = try c.pop(t);
                c.setUnreachable();
            },
            .br_if => {
                const result = try c.label(try r.uleb(u32));
                _ = try c.pop(.i32);
                if (result) |t| {
                    _ = try c.pop(t);
                    try c.push(t);
                }
            },
            .br_table => {
                const n = try r.uleb(u32);
                for (0..n + 1) |_| {
                    if (try c.label(try r.uleb(u32)) != null) return error.BadLabel;
                }
                _ = try c.pop(.i32);
                c.setUnreachable();
            },
            .@"return" => {
                _ = try c.pop(.i32);
                c.setUnreachable();
            },
            .call => switch (try r.uleb(u32)) {
                // The helper, function 0: (addr i32 i32 i64) -> i64.
                0 => {
                    _ = try c.pop(.i64);
                    _ = try c.pop(.i32);
                    _ = try c.pop(.i32);
                    _ = try c.pop(addr);
                    try c.push(.i64);
                },
                // The swap of fast TLB ways, function 2: (addr) -> ().
                2 => _ = try c.pop(addr),
                else => return error.BadCode,
            },
            .drop => _ = try c.pop(.unknown),
            .select => {
                _ = try c.pop(.i32);
                const t = try c.pop(.unknown);
                _ = try c.pop(t);
                try c.push(t);
            },
            .local_get, .local_set, .local_tee => {
                const i = try r.uleb(u32);
                if (i >= n_locals) return error.BadLocal;
                const t = locals[i];
                if (op == .local_get) try c.push(t) else _ = try c.pop(t);
                if (op == .local_tee) try c.push(t);
            },
            .i32_load, .i32_load8_u => {
                try memarg(r, if (op == .i32_load) 2 else 0, memory64);
                try c.unary(addr, .i32);
            },
            .i64_load, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => {
                const natural: u8 = switch (op) {
                    .i64_load => 3,
                    .i64_load8_s, .i64_load8_u => 0,
                    .i64_load16_s, .i64_load16_u => 1,
                    else => 2,
                };
                try memarg(r, natural, memory64);
                try c.unary(addr, .i64);
            },
            .i64_store, .i64_store8, .i64_store16, .i64_store32 => {
                const natural: u8 = switch (op) {
                    .i64_store => 3,
                    .i64_store8 => 0,
                    .i64_store16 => 1,
                    else => 2,
                };
                try memarg(r, natural, memory64);
                _ = try c.pop(.i64);
                _ = try c.pop(addr);
            },
            .i32_const => {
                try r.sleb(32);
                try c.push(.i32);
            },
            .i64_const => {
                try r.sleb(64);
                try c.push(.i64);
            },
            .i32_eqz, .i32_clz => try c.unary(.i32, .i32),
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => try c.binary(.i32, .i32),
            .i32_add, .i32_sub, .i32_div_s, .i32_div_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotr => try c.binary(.i32, .i32),
            .i64_eqz => try c.unary(.i64, .i32),
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => try c.binary(.i64, .i32),
            .i64_clz, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s => try c.unary(.i64, .i64),
            .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotr => try c.binary(.i64, .i64),
            .i32_wrap_i64 => try c.unary(.i64, .i32),
            .i64_extend_i32_u, .i64_extend_i32_s => try c.unary(.i32, .i64),
            .simd => try simdOp(r, &c, addr, memory64),
            .atomic => switch (@as(emit.AtomicOp, @enumFromInt(try r.uleb(u8)))) {
                .fence => if (try r.byte() != 0) return error.BadCode,
                .i64_load => {
                    // Atomic accesses must give the natural alignment.
                    if (try r.byte() != 3) return error.BadMemarg;
                    const offset = r.uleb(u64) catch return error.BadMemarg;
                    if (!memory64 and offset > std.math.maxInt(u32)) return error.BadMemarg;
                    try c.unary(addr, .i64);
                },
                .i64_rmw_cmpxchg, .i64_rmw8_cmpxchg_u, .i64_rmw16_cmpxchg_u, .i64_rmw32_cmpxchg_u => |o| {
                    const natural: u8 = switch (o) {
                        .i64_rmw8_cmpxchg_u => 0,
                        .i64_rmw16_cmpxchg_u => 1,
                        .i64_rmw32_cmpxchg_u => 2,
                        else => 3,
                    };
                    if (try r.byte() != natural) return error.BadMemarg;
                    const offset = r.uleb(u64) catch return error.BadMemarg;
                    if (!memory64 and offset > std.math.maxInt(u32)) return error.BadMemarg;
                    _ = try c.pop(.i64);
                    _ = try c.pop(.i64);
                    _ = try c.pop(addr);
                    try c.push(.i64);
                },
                // The other read-modify-writes: add, and, or, xor, xchg; the opcodes of the
                // sizes go 64, 8, 16, 32 bits in each.
                .i64_rmw_add, .i64_rmw8_add_u, .i64_rmw16_add_u, .i64_rmw32_add_u, .i64_rmw_and, .i64_rmw8_and_u, .i64_rmw16_and_u, .i64_rmw32_and_u, .i64_rmw_or, .i64_rmw8_or_u, .i64_rmw16_or_u, .i64_rmw32_or_u, .i64_rmw_xor, .i64_rmw8_xor_u, .i64_rmw16_xor_u, .i64_rmw32_xor_u, .i64_rmw_xchg, .i64_rmw8_xchg_u, .i64_rmw16_xchg_u, .i64_rmw32_xchg_u => |o| {
                    const natural: u8 = switch ((@intFromEnum(o) - 0x1f) % 7) {
                        0 => 3,
                        3 => 0,
                        4 => 1,
                        5 => 2,
                        else => unreachable,
                    };
                    if (try r.byte() != natural) return error.BadMemarg;
                    const offset = r.uleb(u64) catch return error.BadMemarg;
                    if (!memory64 and offset > std.math.maxInt(u32)) return error.BadMemarg;
                    _ = try c.pop(.i64);
                    _ = try c.pop(addr);
                    try c.push(.i64);
                },
                _ => return error.UnknownOpcode,
            },
            _ => return error.UnknownOpcode,
        }
    }
    try r.done();
}

fn simdOp(r: *Reader, c: *Checker, addr: T, memory64: bool) Error!void {
    const op: SimdOp = @enumFromInt(try r.uleb(u32));
    switch (op) {
        .v128_load => {
            try memarg(r, 4, memory64);
            try c.unary(addr, .v128);
        },
        .v128_store => {
            try memarg(r, 4, memory64);
            _ = try c.pop(.v128);
            _ = try c.pop(addr);
        },
        .v128_const => {
            for (0..16) |_| _ = try r.byte();
            try c.push(.v128);
        },
        .i8x16_shuffle => {
            for (0..16) |_| if (try r.byte() >= 32) return error.BadCode;
            try c.binary(.v128, .v128);
        },
        .i8x16_splat, .i16x8_splat, .i32x4_splat => try c.unary(.i32, .v128),
        .i64x2_splat => try c.unary(.i64, .v128),
        .i8x16_extract_lane_s, .i8x16_extract_lane_u, .i16x8_extract_lane_s, .i16x8_extract_lane_u, .i32x4_extract_lane, .i64x2_extract_lane => {
            if (try r.byte() >= lanesOf(op)) return error.BadCode;
            try c.unary(.v128, if (op == .i64x2_extract_lane) .i64 else .i32);
        },
        .i8x16_replace_lane, .i16x8_replace_lane, .i32x4_replace_lane, .i64x2_replace_lane => {
            if (try r.byte() >= lanesOf(op)) return error.BadCode;
            _ = try c.pop(if (op == .i64x2_replace_lane) .i64 else .i32);
            try c.unary(.v128, .v128);
        },
        .v128_not,
        .i8x16_abs,
        .i8x16_neg,
        .i8x16_popcnt,
        .i16x8_abs,
        .i16x8_neg,
        .i32x4_abs,
        .i32x4_neg,
        .i64x2_abs,
        .i64x2_neg,
        .i16x8_extend_low_i8x16_s,
        .i16x8_extend_high_i8x16_s,
        .i16x8_extend_low_i8x16_u,
        .i16x8_extend_high_i8x16_u,
        .i32x4_extend_low_i16x8_s,
        .i32x4_extend_high_i16x8_s,
        .i32x4_extend_low_i16x8_u,
        .i32x4_extend_high_i16x8_u,
        .i64x2_extend_low_i32x4_s,
        .i64x2_extend_high_i32x4_s,
        .i64x2_extend_low_i32x4_u,
        .i64x2_extend_high_i32x4_u,
        .i16x8_extadd_pairwise_i8x16_s,
        .i16x8_extadd_pairwise_i8x16_u,
        .i32x4_extadd_pairwise_i16x8_s,
        .i32x4_extadd_pairwise_i16x8_u,
        .f32x4_abs,
        .f32x4_neg,
        .f32x4_sqrt,
        .f32x4_trunc,
        .f32x4_ceil,
        .f32x4_floor,
        .f32x4_nearest,
        .f64x2_abs,
        .f64x2_neg,
        .f64x2_sqrt,
        .f64x2_trunc,
        .f64x2_ceil,
        .f64x2_floor,
        .f64x2_nearest,
        .f32x4_demote_f64x2_zero,
        .f64x2_promote_low_f32x4,
        .i32x4_trunc_sat_f32x4_s,
        .i32x4_trunc_sat_f32x4_u,
        .f32x4_convert_i32x4_s,
        .f32x4_convert_i32x4_u,
        .i32x4_trunc_sat_f64x2_s_zero,
        .i32x4_trunc_sat_f64x2_u_zero,
        .f64x2_convert_low_i32x4_s,
        .f64x2_convert_low_i32x4_u,
        => try c.unary(.v128, .v128),
        .v128_any_true => try c.unary(.v128, .i32),
        .v128_bitselect, .f32x4_relaxed_madd, .f64x2_relaxed_madd => {
            _ = try c.pop(.v128);
            try c.binary(.v128, .v128);
        },
        .i8x16_shl, .i8x16_shr_s, .i8x16_shr_u, .i16x8_shl, .i16x8_shr_s, .i16x8_shr_u, .i32x4_shl, .i32x4_shr_s, .i32x4_shr_u, .i64x2_shl, .i64x2_shr_s, .i64x2_shr_u => {
            _ = try c.pop(.i32);
            try c.unary(.v128, .v128);
        },
        _ => return error.UnknownOpcode,
        // The binary operations.
        else => try c.binary(.v128, .v128),
    }
}

fn lanesOf(op: SimdOp) u8 {
    return switch (op) {
        .i8x16_extract_lane_s, .i8x16_extract_lane_u, .i8x16_replace_lane => 16,
        .i16x8_extract_lane_s, .i16x8_extract_lane_u, .i16x8_replace_lane => 8,
        .i32x4_extract_lane, .i32x4_replace_lane => 4,
        else => 2,
    };
}

/// For the tests: a wasm32 module as jit/module.zig makes them (without branch hints), with
/// `body` (the locals' declarations and the code) as the region function, written into `buf`.
pub fn testModule(buf: []u8, body: []const u8) []const u8 {
    const header = "\x00asm\x01\x00\x00\x00" ++
        "\x01\x15\x03\x60\x04\x7f\x7f\x7e\x7f\x01\x7f\x60\x04\x7f\x7f\x7f\x7e\x01\x7e\x60\x01\x7f\x00" ++
        "\x02\x11\x02\x01e\x01m\x02\x03\x00\x80\x80\x04\x01e\x01s\x00\x01" ++
        "\x03\x03\x02\x00\x02" ++
        "\x07\x05\x01\x01f\x00\x01";
    var w: emit.Writer = .{ .buf = buf };
    w.bytes(header);
    w.byte(10);
    const at = w.reserve();
    w.uleb(2);
    w.uleb(body.len);
    w.bytes(body);
    emit.swapWays(&w);
    w.patch(at);
    std.debug.assert(!w.overflow);
    return w.written();
}

test "the validator rejects broken bodies" {
    const Case = struct { body: []const u8, err: ?Error };
    const cases = [_]Case{
        .{ .body = "\x00\x41\x00\x0b", .err = null }, // i32.const 0
        .{ .body = "\x00\x42\x00\x0b", .err = error.TypeMismatch }, // i64 result
        .{ .body = "\x00\x0b", .err = error.StackHeight }, // nothing returned
        .{ .body = "\x00\x41\x00\x41\x00\x0b", .err = error.StackHeight }, // one too many
        .{ .body = "\x00\x02\x40\x0c\x02\x0b\x41\x00\x0b", .err = error.BadLabel },
        .{ .body = "\x00\x02\x40\x0c\x00\x1a\x0b\x41\x00\x0b", .err = null }, // a pop after br
        .{ .body = "\x00\x02\x40\x0c\x00\x42\x00\x0b\x41\x00\x0b", .err = error.StackHeight }, // a push after br
        .{ .body = "\x00\x20\x04\x0b", .err = error.BadLocal },
        .{ .body = "\x01\x01\x7e\x20\x04\x0b", .err = error.TypeMismatch },
        .{ .body = "\x00\x41\x00\x29\x04\x00\xa7\x0b", .err = error.BadMemarg }, // align 16 for i64.load
        .{ .body = "\x00\x41\x00\x29\x03\x00\xa7\x0b", .err = null },
        .{ .body = "\x00\xfc\x0b", .err = error.UnknownOpcode },
        .{ .body = "\x00\xfe\x03\x00\x41\x00\x0b", .err = null }, // atomic.fence
        .{ .body = "\x00\x41\x00\xfe\x11\x03\x08\xa7\x0b", .err = null }, // i64.atomic.load
        .{ .body = "\x00\x41\x00\xfe\x11\x00\x08\xa7\x0b", .err = error.BadMemarg }, // unaligned
        .{ .body = "\x00\x41\x00\x0b\x0b", .err = error.TrailingBytes },
        .{ .body = "\x00\x41\x00\x41\x00\x41\x00\x42\x00\x10\x00\xa7\x0b", .err = null }, // call
        .{ .body = "\x00\x41\x00\x41\x00\x41\x00\x41\x00\x10\x00\xa7\x0b", .err = error.TypeMismatch },
        .{ .body = "\x00\x41\x00\x41\x00\x41\x00\x42\x00\x10\x01\xa7\x0b", .err = error.BadCode },
        .{ .body = "\x00\x41\x00\x10\x02\x41\x00\x0b", .err = null }, // the swap of fast TLB ways
        .{ .body = "\x00\x42\x00\x10\x02\x41\x00\x0b", .err = error.TypeMismatch },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var full: [512]u8 = undefined;
        const bytes = testModule(&full, case.body);
        if (case.err) |err| {
            try std.testing.expectError(err, module(bytes, false));
        } else try module(bytes, false);
    }
}
