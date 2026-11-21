// Prints "hello\n" through the PL011 data register, then spins on `b .`.

    .section .text.boot, "ax"
    .global _start
_start:
    ldr     x1, uart_base           // PL011 base (LDR literal)
    adr     x2, msg
1:  ldrb    w0, [x2], #1
    cbz     w0, 2f
    str     w0, [x1]                // UARTDR
    b       1b
2:  b       2b

    .balign 8
uart_base:
    .quad   0x09000000
msg:
    .asciz  "hello\n"
