/* Bare test programs: loaded at the start of guest RAM, with a 64 KiB stack after the image. */
ENTRY(_start)

SECTIONS
{
    . = 0x40000000;
    .text : { KEEP(*(.text.boot)) *(.text*) }
    .rodata : { *(.rodata*) }
    .data : { *(.data*) }
    .bss : { *(.bss*) *(COMMON) }
    . = ALIGN(16);
    . += 0x10000;
    stack_top = .;
}
