# kernel.gdb: QEMU's gdb stub stops the virtual CPU; gdb reads vmlinux and the kernel's own gdb scripts
set pagination off
target remote :1234
break do_init_module
continue
echo --- a module is being loaded: let the helpers find its symbols\n
lx-symbols mod
break hello_per_slot
continue
echo --- inside the module\n
bt 5
print slots
print $lx_current().comm
print $lx_current().pid
echo --- the kernel's view, through the lx- helpers\n
lx-lsmod
pipe lx-ps | head -4
pipe lx-ps | tail -2
echo --- run on until init powers the machine off, then read the kernel log from memory\n
break kernel_power_off
continue
pipe lx-dmesg | grep -E 'hello|Linux version' | cut -c1-90
kill
