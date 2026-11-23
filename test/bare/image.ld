/* boot.zig: an arm64 Linux Image (64-byte header first), loaded 2 MiB into guest RAM like a
   kernel, with a 64 KiB stack after it. The header's image_size covers everything up to _end. */
ENTRY(_head)

SECTIONS
{
    . = 0x40200000;
    .text : { KEEP(*(.text.head)) KEEP(*(.text.boot)) *(.text*) }
    .rodata : { *(.rodata*) }
    . = ALIGN(4096);
    data_start = .;
    .data : { *(.data*) }
    .bss : { *(.bss*) *(COMMON) }
    . = ALIGN(16);
    . += 0x10000;
    stack_top = .;
    _end = .;
}
