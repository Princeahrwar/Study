#!/bin/bash
# asm_shadow.sh: the check ASan put in front of the store a[i] = i
gdb -q -batch -ex 'disassemble /s heap_overflow' ./bugs_asan | grep -A10 'a\[i\] = i' | head -11
gdb -q -batch -ex 'disassemble heap_overflow' ./bugs_asan | grep -m1 '__asan_report_store4'
