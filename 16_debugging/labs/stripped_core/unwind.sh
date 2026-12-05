#!/bin/bash
# unwind.sh: the same crash, unwound with and without frame pointers and CFI (.eh_frame)
ulimit -S -c unlimited
for v in "fp cfi:-fno-omit-frame-pointer:keep" "nofp cfi:-fomit-frame-pointer:keep" "fp nocfi:-fno-omit-frame-pointer:drop" "nofp nocfi:-fomit-frame-pointer:drop"; do
  name=${v%%:*}; rest=${v#*:}; flags=${rest%%:*}; cfi=${rest#*:}
  gcc -O2 $flags -o deep_v deep.c
  [ $cfi = drop ] && objcopy --remove-section .eh_frame --remove-section .eh_frame_hdr deep_v
  rm -f /tmp/cores/core.deep_v.*
  ./deep_v 2>/dev/null
  printf "%-11s frames: " "$name"
  gdb -q -batch -ex bt ./deep_v /tmp/cores/core.deep_v.* 2>&1 | grep -E '^#[0-9]+ ' | awk '!seen[$1]++' | awk '{for (i = 1; i <= NF; i++) if ($i == "in") { print $(i+1); next } print $2}' | tr '\n' ' '
  gdb -q -batch -ex bt ./deep_v /tmp/cores/core.deep_v.* 2>&1 | grep -o 'Backtrace stopped.*' | head -1
  echo
done
