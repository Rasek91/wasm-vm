// Self-modifying code: rewrites instructions that were already translated (and JIT-compiled,
// once hot), runs them, and prints "smc ok" or "smc FAIL" on the PL011.
//
// Part 1 rewrites a function on its own page from a loop on another page. Part 2 rewrites an
// instruction of the running loop itself, every 64 iterations.

    .section .text.boot, "ax"
    .global _start
_start:
    ldr     w6, =0xd2800000         // movz x0, #0
    adr     x5, patch_fn

    // Part 1: 10 rounds of `patch_fn = movz x0, #round; ret`, each called 100 times.
    mov     x7, #0                  // round
    mov     x8, #0                  // sum
1:  add     x7, x7, #1
    orr     w9, w6, w7, lsl #5
    str     w9, [x5]
    dsb     ish
    isb
    mov     x10, #100
2:  blr     x5
    add     x8, x8, x0
    subs    x10, x10, #1
    b.ne    2b
    cmp     x7, #10
    b.ne    1b
    mov     x10, #5500              // 100 * (1 + ... + 10)
    cmp     x8, x10
    b.ne    fail

    // Part 2: the loop rewrites its own `movz` at 4: whenever i % 64 == 0.
    adr     x5, 4f
    mov     x7, #0                  // i
    mov     x8, #0                  // sum
    mov     x11, #0                 // the immediate
3:  and     x12, x7, #63
    cbnz    x12, 4f
    add     x11, x11, #1
    orr     w9, w6, w11, lsl #5
    str     w9, [x5]
    dsb     ish
    isb
4:  movz    x0, #0xffff             // rewritten
    add     x8, x8, x0
    add     x7, x7, #1
    cmp     x7, #640
    b.ne    3b
    cmp     x8, #3520               // 64 * (1 + ... + 10)
    b.ne    fail

    adr     x1, ok
    bl      print
    b       .
fail:
    adr     x1, failed
    bl      print
    b       .

// Prints the NUL-terminated string at x1.
print:
    ldr     x2, uart_base
5:  ldrb    w0, [x1], #1
    cbz     w0, 6f
    str     w0, [x2]
    b       5b
6:  ret

    .balign 8
uart_base:
    .quad   0x09000000
    .ltorg
ok:
    .asciz  "smc ok\n"
failed:
    .asciz  "smc FAIL\n"

    // A page of its own, so rewriting it leaves the loop above compiled.
    .balign 4096
patch_fn:
    movz    x0, #0
    ret
