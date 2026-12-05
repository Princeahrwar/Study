#!/bin/bash
# fuzz.sh: let libFuzzer find the crash, then minimise the crashing input
clang -g -O1 -fsanitize=fuzzer,address -o record_fuzz record_fuzz.c
D=$(pwd); rm -rf /tmp/fz && mkdir -p /tmp/fz/corpus && cd /tmp/fz
echo "--- fuzzing (stops at the first crash)"
s=$(date +%s.%N); $D/record_fuzz -seed=1 -max_total_time=120 -print_final_stats=1 corpus > run.log 2>&1; e=$(date +%s.%N)
grep -m1 'ERROR: AddressSanitizer' run.log | sed -E 's/ on address.*//'
grep -m1 -A3 'WRITE of size' run.log | sed -E "s/ 0x[0-9a-f]+ in / in /; s#$D/##; s/ \(BuildId: [0-9a-f]+\)//; s/ at 0x[0-9a-f]+//"
printf "time to crash: %.1f s, inputs tried: %s\n" $(echo "$e - $s" | bc) "$(grep -oE 'stat::number_of_executed_units: [0-9]+' run.log | awk '{print $2}')"
c=$(ls crash-* | head -1); echo "crashing input ($(stat -c%s $c) bytes):"; od -An -c $c | head -3
echo "--- minimise it"
$D/record_fuzz -minimize_crash=1 -runs=20000 -seed=1 -exact_artifact_path=min $c > min.log 2>&1
echo "minimal input ($(stat -c%s min) bytes):"; od -An -c min
