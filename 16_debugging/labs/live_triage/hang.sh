#!/bin/bash
# hang.sh: a process that "does nothing", examined from outside
./svc hang > /dev/null 2>&1 & P=$!; sleep 0.3
echo "--- ps: state and kernel wait channel"
ps -o pid,stat,wchan:20,etime,time,comm -p $P
echo "--- /proc/$P/syscall: the system call it is in (number, then arguments)"
cat /proc/$P/syscall
echo "--- /proc/$P/stack: its kernel stack"
cat /proc/$P/stack
echo "--- strace -p: attach and watch for 1 second"
timeout 1 strace -p $P 2>&1
echo "--- /proc/$P/fd: what fd 3 and 4 are"
ls -l /proc/$P/fd | awk 'NR > 1 {print $9, $10, $11}'
echo "--- ss: who holds the other end of that socket"
ss -xp | grep "pid=$P" | awk '{print $1, $2, $5, $6, $7, $8, $9}'
kill $P; wait $P 2>/dev/null; true
