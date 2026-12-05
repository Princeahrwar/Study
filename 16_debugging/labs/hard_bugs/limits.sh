#!/bin/bash
# limits.sh: what gdb's software recorder costs, and what it cannot record
t() { local s=$(date +%s.%N); "$@" > /tmp/lim.out 2>&1; echo "$(date +%s.%N) - $s" | bc; }
printf "native run:                         %6.3f s\n" $(t ./loop)
printf "under gdb, not recording:           %6.3f s\n" $(t gdb -q -batch -ex 'break work' -ex run -ex finish ./loop)
printf "under gdb, record full:             %6.3f s\n" $(t gdb -q -batch -ex 'break work' -ex run -ex 'set record full insn-number-max unlimited' -ex 'record full' -ex 'finish' -ex 'info record' ./loop)
grep -E 'Log contains' /tmp/lim.out
echo "--- recording into glibc's strlen"
gdb -q -batch -ex 'break work' -ex 'run hello' -ex 'finish' -ex 'record full' -ex 'next' -ex 'next' -ex 'next' ./loop 2>&1 | grep -iE 'does not support|Process record' | head -3
