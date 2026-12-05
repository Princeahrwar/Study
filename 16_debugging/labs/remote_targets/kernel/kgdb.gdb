# kgdb.gdb: talk to the kernel's own debugger stub (kgdb) over the second serial port, not to QEMU
set pagination off
target remote :1235
echo --- where kgdbwait stopped the kernel\n
bt 4
echo --- kgdb shows kernel threads and CPUs as gdb threads\n
pipe info threads | head -5
break kernel_power_off
continue
bt 3
detach
