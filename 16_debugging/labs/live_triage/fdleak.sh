#!/bin/bash
# fdleak.sh: a file-descriptor leak, watched as it grows to the limit
ulimit -n 256
./svc fdleak > /tmp/fdleak.out 2>&1 & P=$!
echo "--- limit, from /proc/$P/limits"
grep 'Max open files' /proc/$P/limits
echo "--- open descriptors over time"
for i in 1 2 3 4 5 6; do echo "after ${i}00 ms  fds: $(ls /proc/$P/fd | wc -l)"; sleep 0.1; done
sleep 1
echo "--- what they are: /proc/$P/fd targets by kind, and lsof's view of two"
ls -l /proc/$P/fd | awk 'NR > 1 {sub(/:.*/, "", $11); print $11}' | sort | uniq -c | sort -rn
lsof -p $P -a -d 10,11 2>/dev/null
echo "--- the program's own error"
cat /tmp/fdleak.out
kill $P; wait $P 2>/dev/null; true
