//! Minimal ELF loading for bare aarch64 programs: copies the PT_LOAD segments to their physical
//! addresses in RAM and zeroes their .bss part. No relocation, no dynamic linking.

const std = @import("std");
const elf = std.elf;

pub const Error = error{ InvalidElf, NotAarch64, SegmentOutsideRam };

/// Loads `image` into `ram` (which starts at guest-physical `ram_base`) and returns the entry.
pub fn load(ram: []u8, ram_base: u64, image: []const u8) Error!u64 {
    var reader: std.Io.Reader = .fixed(image);
    const header = elf.Header.read(&reader) catch return error.InvalidElf;
    if (!header.is_64 or header.endian != .little) return error.NotAarch64;
    if (header.machine != .AARCH64) return error.NotAarch64;
    if (header.phoff > image.len or image.len - header.phoff < @as(u64, header.phnum) * @sizeOf(elf.Elf64_Phdr))
        return error.InvalidElf;

    // Not `header.iterateProgramHeadersBuffer`: it doesn't compile for 32-bit targets (wasm32).
    reader = .fixed(image[@intCast(header.phoff)..]);
    for (0..header.phnum) |_| {
        const ph = reader.takeStruct(elf.Elf64_Phdr, .little) catch return error.InvalidElf;
        if (ph.p_type != elf.PT_LOAD or ph.p_memsz == 0) continue;
        if (ph.p_filesz > ph.p_memsz or ph.p_offset > image.len or image.len - ph.p_offset < ph.p_filesz)
            return error.InvalidElf;
        const offset = ph.p_paddr -% ram_base;
        if (offset >= ram.len or ram.len - offset < ph.p_memsz) return error.SegmentOutsideRam;

        const dest = ram[@intCast(offset)..][0..@intCast(ph.p_memsz)];
        const file_size: usize = @intCast(ph.p_filesz);
        @memcpy(dest[0..file_size], image[@intCast(ph.p_offset)..][0..file_size]);
        @memset(dest[file_size..], 0);
    }
    return header.entry;
}

test load {
    // A tiny hand-made image: one segment of 4 file bytes + 4 zeroed bytes at 0x4000_0010.
    const Ehdr = elf.Elf64_Ehdr;
    const Phdr = elf.Elf64_Phdr;
    var image: [@sizeOf(Ehdr) + @sizeOf(Phdr) + 4]u8 align(8) = @splat(0);
    const ehdr: *Ehdr = @ptrCast(&image);
    ehdr.* = .{
        .e_ident = .{ 0x7f, 'E', 'L', 'F', elf.ELFCLASS64, elf.ELFDATA2LSB, 1 } ++ @as([9]u8, @splat(0)),
        .e_type = .EXEC,
        .e_machine = .AARCH64,
        .e_version = 1,
        .e_entry = 0x4000_0010,
        .e_phoff = @sizeOf(Ehdr),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(Ehdr),
        .e_phentsize = @sizeOf(Phdr),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const phdr: *align(1) Phdr = @ptrCast(&image[@sizeOf(Ehdr)]);
    phdr.* = .{
        .p_type = elf.PT_LOAD,
        .p_flags = elf.PF_R | elf.PF_X,
        .p_offset = @sizeOf(Ehdr) + @sizeOf(Phdr),
        .p_vaddr = 0x4000_0010,
        .p_paddr = 0x4000_0010,
        .p_filesz = 4,
        .p_memsz = 8,
        .p_align = 4,
    };
    image[image.len - 4 ..].* = .{ 1, 2, 3, 4 };

    var ram: [32]u8 = @splat(0xaa);
    try std.testing.expectEqual(0x4000_0010, try load(&ram, 0x4000_0000, &image));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 0, 0, 0, 0 }, ram[16..24]);
    try std.testing.expectEqual(0xaa, ram[24]);

    try std.testing.expectError(error.SegmentOutsideRam, load(ram[0..20], 0x4000_0000, &image));
    try std.testing.expectError(error.InvalidElf, load(&ram, 0x4000_0000, image[0..70]));
    ehdr.e_machine = .X86_64;
    try std.testing.expectError(error.NotAarch64, load(&ram, 0x4000_0000, &image));
}
