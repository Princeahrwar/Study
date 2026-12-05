#!/bin/bash
# kgdb.sh: boot with kgdb on ttyS1 (QEMU's second serial port, exposed as TCP :1235) and wait for gdb at boot
K=${K:-/home/claude/kbuild/linux-source-6.8.0}
qemu-system-x86_64 -m 256 -display none -no-reboot -kernel $K/arch/x86/boot/bzImage -initrd initramfs.gz \
    -serial file:/tmp/kgdb-console.log -serial tcp::1235,server,nowait \
    -append "console=ttyS0 nokaslr panic=-1 kgdboc=ttyS1,115200 kgdbwait" 2> /dev/null &
Q=$!; sleep 3
timeout 120 gdb -q -batch -iex "add-auto-load-safe-path $K" -x kgdb.gdb $K/vmlinux 2>&1 | grep -vE '^$|^\[Inferior|warning: (Could not|Unable)'
sleep 2; echo "--- the console log around the kgdb stop"
grep -E 'KGDB' /tmp/kgdb-console.log | cut -c1-90
kill $Q 2>/dev/null; wait $Q 2>/dev/null; true
