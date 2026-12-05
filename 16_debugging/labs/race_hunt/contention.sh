#!/bin/bash
# contention.sh: one global lock against per-thread locks, timed, and the futex waits seen by bpftrace
gcc -g -O2 -pthread -o contend contend.c
for m in global sharded; do
  echo "=== $m"
  timeout 100 bpftrace lockwait.bt -c "./contend $m" 2>&1 | grep -v -E 'RLIMIT|Attaching|^$|Addrspace|tracepoint:syscalls|~~'
done
