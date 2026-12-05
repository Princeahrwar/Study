#!/bin/bash
# spin.sh: a process at 100% CPU, sampled without stopping it for long
./svc spin > /dev/null 2>&1 & P=$!; sleep 0.5
echo "--- ps and pidstat: where the CPU goes (user or system)"
ps -o pid,stat,%cpu,time,comm -p $P
pidstat -u -p $P 1 1 | grep -E 'UID|svc' | head -2
echo "--- the poor man's profiler: 20 gdb stack samples, counted"
for i in $(seq 20); do
  gdb -q -batch -p $P -ex 'bt 3' 2>/dev/null | grep -oE '^#[0-9]+ +(0x[0-9a-f]+ in )?[a-z_]+' | awk '{print $NF}' | tr '\n' ' '; echo
  sleep 0.05
done | sort | uniq -c | sort -rn
s0=$(date +%s.%N); gdb -q -batch -p $P -ex "bt 3" > /dev/null 2>&1; s1=$(date +%s.%N)
printf "one gdb sample took about %.0f ms, and the process is stopped from attach to detach\n" $(echo "($s1 - $s0) * 1000" | bc)
echo "--- perf record with the cpu-clock software event (this VM has no hardware counters), 2 seconds"
perf record -e cpu-clock -F 999 -g -p $P -o /tmp/perf.data -- sleep 2 2>&1 | grep -v '^\[ perf record'
perf report -i /tmp/perf.data --stdio --no-children --sort symbol 2>/dev/null | grep -E "^ +[0-9]" | awk "{print \$1, \$2, \$3}" | head -3
kill $P; wait $P 2>/dev/null; true
