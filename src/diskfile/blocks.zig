//! What the formats that cut the disk into blocks of one size (vmdk.zig, vdi.zig, vhd.zig, vhdx.zig)
//! have in common: a table says where each block is in the file, or that it isn't.

const std = @import("std");
const Source = @import("image").source.Source;

/// Where a block's bytes are.
pub const Place = union(enum) {
    /// Not in the file: all zeros.
    zero,
    /// At this offset of the file.
    at: u64,
    /// Here (inflated).
    bytes: []const u8,
};

/// Reads `out` from `offset` of the disk `d`: its `size` bytes are in blocks of `block_size`, which
/// `d.place(index)` finds. Zeros past the disk's end. False if there was no data to read: `out` is all
/// zeros.
pub fn read(d: anytype, source: Source, block_size: u64, offset: u64, out: []u8) anyerror!bool {
    var done: usize = 0;
    var any = false;
    while (done < out.len) {
        const pos = offset + done;
        if (pos >= d.size) {
            @memset(out[done..], 0);
            break;
        }
        const in = pos % block_size;
        const dst = out[done..][0..@intCast(@min(out.len - done, block_size - in, d.size - pos))];
        switch (try d.place(pos / block_size)) {
            .zero => @memset(dst, 0),
            .at => |at| {
                try source.read(at +| in, dst);
                any = true;
            },
            .bytes => |bytes| {
                @memcpy(dst, bytes[@intCast(in)..][0..dst.len]);
                any = true;
            },
        }
        done += dst.len;
    }
    return any;
}
