// Edge cases for the JIT, meant for check mode (?check=1), where every result is compared with
// the interpreter: division by zero and INT_MIN / -1, high multiplies, bit and byte reversal,
// all condition codes after compares (fused into integer compares by the JIT), after ADDS,
// TST and CCMP and across blocks (computed from NZCV), sign-extending and unaligned loads, and
// an unaligned store that reaches into a page of code. Every result goes to `results`.
// Prints "edge ok" (or "edge FAIL" if the patched code returned stale values).

    .macro  out reg
    str     \reg, [x23], #8
    .endm

    // Stores all 14 conditions (as 0/1) for the current flags.
    .macro  conds
    .irp    c, eq, ne, cs, cc, mi, pl, vs, vc, hi, ls, ge, lt, gt, le
    cset    x3, \c
    out     x3
    .endr
    .endm

    .section .text.boot, "ax"
    .global _start
_start:
    ldr     x0, =stack_top
    mov     sp, x0
    adr     x19, inputs
    mov     x21, #0                 // pass
1:  mov     x22, #0                 // input pair
2:  add     x9, x19, x22, lsl #4
    ldp     x1, x2, [x9]
    ldr     x23, =results
    bl      ops
    add     x22, x22, #1
    cmp     x22, #((inputs_end - inputs) / 16)
    b.ne    2b
    add     x21, x21, #1
    cmp     x21, #3
    b.ne    1b

    bl      cross_page
    b.ne    fail
    adr     x1, ok
    bl      print
    b       .
fail:
    adr     x1, failed
    bl      print
    b       .

// Computes everything from x1 and x2, storing at x23.
ops:
    udiv    x3, x1, x2
    out     x3
    sdiv    x3, x1, x2
    out     x3
    udiv    w3, w1, w2
    out     x3
    sdiv    w3, w1, w2
    out     x3
    sdiv    x3, x1, x1              // never zero unless x1 is
    out     x3
    umulh   x3, x1, x2
    out     x3
    smulh   x3, x1, x2
    out     x3
    smaddl  x3, w1, w2, x1
    out     x3
    umsubl  x3, w1, w2, x2
    out     x3
    msub    w3, w1, w2, w1
    out     x3
    cls     x3, x1
    out     x3
    cls     w3, w1
    out     x3
    clz     w3, w2
    out     x3
    rbit    x3, x1
    out     x3
    rbit    w3, w1
    out     x3
    rev     x3, x1
    out     x3
    rev     w3, w1
    out     x3
    rev16   x3, x1
    out     x3
    rev16   w3, w1
    out     x3
    rev32   x3, x1
    out     x3
    asr     x3, x1, x2
    out     x3
    asr     w3, w1, w2
    out     x3
    lsl     w3, w1, w2
    out     x3
    lsr     w3, w1, w2
    out     x3
    ror     x3, x1, x2
    out     x3
    ror     w3, w1, w2
    out     x3
    extr    x3, x1, x2, #13
    out     x3
    extr    w3, w1, w2, #7
    out     x3
    sbfx    x3, x1, #5, #17
    out     x3
    bfi     w3, w2, #9, #11
    out     x3
    sxtw    x3, w2
    out     x3
    add     x3, x1, w2, sxth #2
    out     x3

    // Flags: compares (fused), 32-bit compares, TST, ADDS and CMN (not fused).
    cmp     x1, x2
    conds
    cmp     w1, w2
    conds
    tst     x1, x2
    conds
    tst     w1, w2
    conds
    adds    x3, x1, x2
    out     x3
    conds
    adds    w3, w1, w2
    out     x3
    conds
    cmn     w1, #1
    conds
    // Carry chains.
    subs    x3, x1, x2
    sbcs    x4, x2, x1
    out     x4
    adcs    w4, w1, w2
    out     x4
    conds
    // CCMP picks the flags; then flags from the previous block.
    cmp     x1, #0
    ccmp    x1, x2, #0b1001, ne
    conds
    cmp     x2, x1
    b       3f
3:  conds
    // A conditional branch on fused flags, and one across blocks.
    mov     x3, #1
    cmp     x1, x2
    b.lt    4f
    mov     x3, #2
4:  out     x3
    adds    x4, x1, x2
    b       5f
5:  mov     x3, #1
    b.vs    6f
    mov     x3, #2
6:  out     x3
    csinc   x3, x1, x2, hi
    out     x3
    csneg   w3, w1, w2, lt
    out     x3

    // Loads: sign and zero extension, unaligned.
    ldrsb   x3, [x19, #7]
    out     x3
    ldrsb   w3, [x19, #15]
    out     x3
    ldrsh   x3, [x19, #22]
    out     x3
    ldrsh   w3, [x19, #30]
    out     x3
    ldrsw   x3, [x19, #36]
    out     x3
    ldrh    w3, [x19, #47]
    out     x3
    ldur    x3, [x19, #3]
    out     x3
    ret

// Calls page_fn, patching its `movz x0, #n` before every round with an 8-byte store at
// page_fn - 4, which also covers the end of the (code-free) page before it. Z is set if the
// sum is right.
cross_page:
    mov     x13, x30
    ldr     x5, =page_fn
    sub     x6, x5, #4
    ldr     x7, =0xd2800000         // movz x0, #0
    mov     x10, #0                 // sum
    mov     x12, #0                 // round
1:  add     x12, x12, #1
    orr     x9, x7, x12, lsl #5
    lsl     x9, x9, #32
    str     x9, [x6]
    dsb     ish
    isb
    mov     x11, #20
2:  blr     x5
    add     x10, x10, x0
    subs    x11, x11, #1
    b.ne    2b
    cmp     x12, #40
    b.ne    1b
    ldr     x11, =16400             // 20 * (1 + ... + 40)
    cmp     x10, x11
    ret     x13

// Prints the NUL-terminated string at x1.
print:
    ldr     x2, =0x09000000
7:  ldrb    w0, [x1], #1
    cbz     w0, 8f
    str     w0, [x2]
    b       7b
8:  ret

    .ltorg
    .balign 16
inputs:
    .quad   0x0000000000000007, 0x0000000000000003
    .quad   0xfffffffffffffff9, 0x0000000000000003
    .quad   0x123456789abcdef0, 0x0000000000000000
    .quad   0x8000000000000000, 0xffffffffffffffff
    .quad   0xffffffff80000000, 0x00000000ffffffff
    .quad   0x7fffffffffffffff, 0x8000000000000001
    .quad   0x00000000fffffffe, 0x00000000fffffffe
    .quad   0xdeadbeefcafef00d, 0x0123456789abcdef
    .quad   0x0000000000000000, 0x000000000000003f
    .quad   0x00000000000000ff, 0xffffffffffffff41
inputs_end:
ok:
    .asciz  "edge ok\n"
failed:
    .asciz  "edge FAIL\n"

    // A page without code, then a page that starts with page_fn.
    .balign 4096
    .space  4096
page_fn:
    movz    x0, #0
    ret

    .bss
    .balign 8
results:
    .space  4096
