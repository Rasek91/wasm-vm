const std = @import("std");
const build_options = @import("build_options");

/// The engine version as `major << 16 | minor << 8 | patch`, so JS reads it from one i32.
export fn version() u32 {
    return comptime pack(build_options.version);
}

fn pack(v: std.SemanticVersion) u32 {
    return @as(u32, @as(u8, @intCast(v.major))) << 16 |
        @as(u32, @as(u8, @intCast(v.minor))) << 8 |
        @as(u8, @intCast(v.patch));
}

test pack {
    try std.testing.expectEqual(0x010203, pack(.{ .major = 1, .minor = 2, .patch = 3 }));
}

test version {
    const v = version();
    try std.testing.expectEqual(build_options.version.major, v >> 16);
    try std.testing.expectEqual(build_options.version.minor, v >> 8 & 0xff);
    try std.testing.expectEqual(build_options.version.patch, v & 0xff);
}
