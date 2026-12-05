#!/bin/bash
# grow.sh: memory that keeps growing, measured from outside, then asked from inside
./svc grow > /dev/null 2> /tmp/grow.err & P=$!
echo "--- /proc/$P/status over time"
for i in 1 2 3 4; do sleep 0.5; echo "after $((i * 500)) ms  $(grep -E 'VmRSS|VmData' /proc/$P/status | tr -s ' \t' ' ' | tr '\n' ' ')"; done
echo "--- which mappings hold it (largest resident first)"
pmap -x $P | sort -k3 -n -r | head -3
echo "--- glibc's view, printed by the process itself when gdb calls malloc_stats()"
gdb -q -batch -p $P -ex 'call (void) malloc_stats()' > /dev/null 2>&1
cat /tmp/grow.err
kill $P; wait $P 2>/dev/null; true
