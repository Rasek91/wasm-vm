//! Disk images: file trees and the ext4 writer.

pub const tree = @import("tree.zig");
pub const ext4 = @import("ext4_writer.zig");

test {
    _ = tree;
    _ = ext4;
}
