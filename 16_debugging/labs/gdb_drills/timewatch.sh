#!/bin/sh
# timewatch.sh: run spin under gdb with a watchpoint on a variable it never writes, hardware against software
for n in 2000 20000; do
  for hw in 1 0; do
    t0=$(date +%s.%N)
    gdb -q -batch -ex "set can-use-hw-watchpoints $hw" -ex 'break main' -ex run -ex 'watch flag' -ex continue \
        --args ./spin $n > /tmp/o_$hw 2>&1
    t1=$(date +%s.%N)
    printf "%6d iterations  %-22s %6.2f s\n" $n "$(grep -o '^[A-Za-z]* *[Ww]atchpoint 2' /tmp/o_$hw | head -1)" $(echo "$t1 - $t0" | bc)
  done
done
t0=$(date +%s.%N); ./spin 20000 >/dev/null; t1=$(date +%s.%N)
printf "%6d iterations  %-22s %6.3f s\n" 20000 "no debugger" $(echo "$t1 - $t0" | bc)
