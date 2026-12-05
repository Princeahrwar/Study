#!/bin/bash
# dstate.sh: what a process in state D looks like, and what a signal does to it
./dstate > /tmp/d.out & P=$!; sleep 0.3
C=$(pgrep -P $P)
echo "--- ps: parent and child"
ps -o pid,ppid,stat,wchan:22,comm -p $P,$C
echo "--- the parent's kernel stack"
cat /proc/$P/stack
echo "--- SIGTERM to the parent"
kill -TERM $P; sleep 0.3
ps -o pid,stat,comm -p $P > /dev/null && echo "still there" || echo "parent exited: this wait is killable (TASK_KILLABLE), shown as D"
kill $C 2>/dev/null; wait 2>/dev/null; true
