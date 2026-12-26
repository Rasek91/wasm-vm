//! Disk images: file trees, the ext4 writer and the chunked format the page loads lazily, and
//! OCI images (registry, layouts, layers) turned into file trees.

pub const tree = @import("tree.zig");
pub const ext4 = @import("ext4_writer.zig");
pub const chunk = @import("chunk.zig");
pub const initramfs = @import("initramfs.zig");
pub const tar = @import("tar.zig");
pub const oci = @import("oci.zig");
pub const registry = @import("registry.zig");
pub const qcow2 = @import("qcow2.zig");
pub const qcow2_writer = @import("qcow2_writer.zig");
pub const source = @import("source.zig");
pub const inflate = @import("deflate");
pub const backing = @import("backing.zig");
pub const fat = @import("fat_writer.zig");

test {
    _ = tree;
    _ = ext4;
    _ = chunk;
    _ = initramfs;
    _ = tar;
    _ = oci;
    _ = registry;
    _ = qcow2;
    _ = qcow2_writer;
    _ = source;
    _ = inflate;
    _ = backing;
    _ = fat;
}
