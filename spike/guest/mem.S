// Memory loop: x9 = buffer, x8 = 16-byte slots per pass, x7 = passes.
// 9 instructions per inner iteration, 4 of them loads/stores.
outer:
    add  x0, x8, #0
    add  x1, x9, #0
inner:
    ldr  x3, [x1]
    add  x3, x3, #1
    str  x3, [x1]
    ldr  x4, [x1, #8]
    add  x4, x4, x3
    str  x4, [x1, #8]
    add  x1, x1, #16
    subs x0, x0, #1
    b.ne inner
    subs x7, x7, #1
    b.ne outer
halt:
    b    halt
