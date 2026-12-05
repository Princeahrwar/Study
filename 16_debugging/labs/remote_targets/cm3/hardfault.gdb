# hardfault.gdb: run with  gdb-multiarch -ex 'set $mode = 1' -x hardfault.gdb fault.elf
target remote :1234
tbreak fault.c:29
continue
set var mode = $mode
break hardfault_c
continue
echo --- the frame the hardware pushed on exception entry\n
print/x *f
echo --- CFSR, HFSR, BFAR\n
x/wx 0xE000ED28
x/wx 0xE000ED2C
x/wx 0xE000ED38
echo --- the faulting instruction, and the stack as gdb unwinds it\n
x/i f->pc
bt
