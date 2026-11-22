/* Bare test programs: loaded at the start of guest RAM, with a 64 KiB stack after the image. */
ENTRY(_start)

SECTIONS
{
    . = 0x40000000;
    .text : { KEEP(*(.text.boot)) *(.text*) }
    .rodata : { *(.rodata*) }
    /* Data on pages of its own: a write to a page with code drops its translations. */
    . = ALIGN(4096);
    data_start = .;
    .data : { *(.data*) }
    .bss : { *(.bss*) *(COMMON) }
    . = ALIGN(16);
    . += 0x10000;
    stack_top = .;
}
