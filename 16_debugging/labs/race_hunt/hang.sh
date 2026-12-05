#!/bin/bash
# hang.sh: a hung process, seen from outside without a debugger, then with one gdb command
./deadlock > /dev/null & P=$!; sleep 0.5
echo "--- ps: threads, state and where each sleeps in the kernel"
ps -L -o tid,stat,wchan:22,comm -p $P
echo "--- /proc: CPU time is not moving"
for t in /proc/$P/task/*; do echo "$(basename $t) utime+stime ticks: $(awk '{print $14 + $15}' $t/stat)"; done
echo "--- one gdb command: every thread's stack (frames in main and the workers)"
gdb -q -batch -p $P -ex 'thread apply all bt' 2>/dev/null | grep -E '^Thread|in (main|transfer_ab|transfer_ba) '
kill $P; wait $P 2>/dev/null
true
