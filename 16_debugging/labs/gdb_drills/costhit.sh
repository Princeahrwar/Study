#!/bin/sh
# costhit.sh: what a conditional breakpoint costs when its condition is almost always false
n=20000
t0=$(date +%s.%N); ./hits $n >/dev/null; t1=$(date +%s.%N)
printf "no debugger                          %6.3f s\n" $(echo "$t1 - $t0" | bc)
t0=$(date +%s.%N); gdb -q -batch -ex run --args ./hits $n >/dev/null 2>&1; t1=$(date +%s.%N)
printf "under gdb, no breakpoint             %6.3f s\n" $(echo "$t1 - $t0" | bc)
t0=$(date +%s.%N); gdb -q -batch -ex 'break score if id == -1' -ex run --args ./hits $n >/dev/null 2>&1; t1=$(date +%s.%N)
d=$(echo "$t1 - $t0" | bc)
printf "break score if id == -1 (%d hits)  %6.3f s, about %.0f us per hit\n" $n $d $(echo "$d * 1000000 / $n" | bc -l)
