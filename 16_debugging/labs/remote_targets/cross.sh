#!/bin/bash
# cross.sh: the same program built for AArch64, run under QEMU user mode with its gdb stub, debugged with gdb-multiarch
aarch64-linux-gnu-gcc -g -O1 -o target.arm64 target.c
file target.arm64 | cut -d, -f1-2
echo "--- run it: qemu-aarch64 with the AArch64 sysroot (-L), stopped until gdb connects (-g)"
qemu-aarch64 -L /usr/aarch64-linux-gnu -g 1234 ./target.arm64 "rate=1000 divisorr=4" > /tmp/q.out 2>&1 &
sleep 0.5
gdb-multiarch -q -batch -ex 'set sysroot /usr/aarch64-linux-gnu' -ex 'file target.arm64' -ex 'target remote :1234' \
    -ex 'break per_slot' -ex continue -ex 'info registers x0 pc' -ex 'x/3i $pc' -ex 'print *c' -ex continue 2>&1 \
    | grep -vE '^$|Reading|libthread_db|warning: (Unable|Could not|BFD)|^For more|^Download'
wait; cat /tmp/q.out
