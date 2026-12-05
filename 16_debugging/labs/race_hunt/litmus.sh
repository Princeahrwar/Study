#!/bin/bash
# litmus.sh: store buffering and message passing on this x86 machine, without and with fences
gcc -O2 -pthread -o litmus litmus.c
for t in sb mp; do for f in relaxed fenced; do ./litmus $t $f; done; done
echo "--- what 'fenced' compiles to on x86"
objdump -d --no-show-raw-insn litmus | grep -m2 -E 'mfence|lock or'
