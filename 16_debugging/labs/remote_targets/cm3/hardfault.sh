#!/bin/bash
# hardfault.sh: run fault.elf on an emulated Cortex-M3 board, stopped (-S) with a gdb stub (-s, port 1234); fault it twice
arm-none-eabi-gcc -mcpu=cortex-m3 -mthumb -g -O1 -nostdlib -ffreestanding -T link.ld -o fault.elf fault.c
for m in 1 2; do
  echo "=== mode $m: $([ $m = 1 ] && echo 'load from an unmapped address' || echo 'call through a pointer with the Thumb bit clear')"
  qemu-system-arm -M mps2-an385 -nographic -kernel fault.elf -S -s > /dev/null 2>&1 &
  sleep 0.5
  timeout 30 gdb-multiarch -q -batch -ex "set \$mode = $m" -x hardfault.gdb fault.elf 2>&1 | grep -vE '^$|^Temporary breakpoint|^Breakpoint [0-9] at|detached|^reset_handler \(\) at|^2[0-9]\s|^3[0-9]\s'
  kill %1 2>/dev/null; wait 2>/dev/null
done
true
