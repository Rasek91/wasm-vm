// ALU loop: x10 = iterations. 7 instructions per iteration.
    add  x0, x10, #0
loop:
    add  x1, x1, #3
    sub  x2, x2, x1
    add  x3, x3, x2, lsl #1
    sub  x4, x3, #1
    add  x5, x5, x4
    subs x0, x0, #1
    b.ne loop
halt:
    b    halt
