#!/bin/bash
# flag.sh: the three waits at -O0 and -O2, each given 2 seconds
for opt in -O0 -O2; do
  gcc -g $opt -pthread -o flag flag.c
  for m in plain printf atomic; do
    printf "%s  " $opt; timeout 2 ./flag $m || echo "$m   still spinning after 2 s (killed)"
  done
done
echo "--- the -O2 loop for mode plain"
gdb -q -batch -ex 'disassemble waiter' ./flag | sed -n '/strcmp@plt/,/jmp /p' | head -7
