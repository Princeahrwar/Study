#!/bin/bash
# kernel.sh: boot the kernel in QEMU, stopped at the first instruction (-S) with a gdb stub on :1234 (-s), and debug it
K=${K:-/home/claude/kbuild/linux-source-6.8.0}
qemu-system-x86_64 -m 256 -nographic -no-reboot -s -S -kernel $K/arch/x86/boot/bzImage -initrd initramfs.gz \
    -append "console=ttyS0 nokaslr panic=-1" > /tmp/console.log 2>&1 &
sleep 1
timeout 120 gdb -q -batch -iex "add-auto-load-safe-path $K" -x kernel.gdb $K/vmlinux 2>&1 \
  | grep -vE '^$|^\[Inferior|^warning: (Could not|Unable)'
wait 2>/dev/null; true
