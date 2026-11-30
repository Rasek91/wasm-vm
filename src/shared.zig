//! Code shared by the native CLI and the engine: the Wisp packets, flow control and client,
//! and the WebSocket framing. The build compiles this for the engine's wasm32/wasm64 freestanding
//! targets, analysing every function, so the shared code keeps building there before the
//! engine uses it.

const std = @import("std");

pub const wisp_frame = @import("wisp/frame.zig");
pub const wisp_client = @import("wisp/client.zig");
pub const websocket_frame = @import("websocket/frame.zig");

comptime {
    refAll(wisp_frame);
    refAll(wisp_client);
    refAll(websocket_frame);
}

/// References every declaration of `T` and of its nested types, so they all get compiled.
fn refAll(comptime T: type) void {
    @setEvalBranchQuota(10_000);
    inline for (comptime std.meta.declarations(T)) |decl| {
        const field = @field(T, decl.name);
        if (@TypeOf(field) == type) {
            switch (@typeInfo(field)) {
                .@"struct", .@"enum", .@"union", .@"opaque" => refAll(field),
                else => {},
            }
        } else if (@typeInfo(@TypeOf(field)) == .@"fn" and !isGeneric(@TypeOf(field))) {
            _ = &field;
        }
    }
}

fn isGeneric(comptime F: type) bool {
    const info = @typeInfo(F).@"fn";
    if (info.is_generic) return true;
    inline for (info.params) |p| if (p.is_generic or p.type == null) return true;
    return false;
}
