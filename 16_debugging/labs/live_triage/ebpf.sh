#!/bin/bash
# ebpf.sh: the same questions answered in the kernel, with perf trace and bpftrace
echo "--- perf trace -s: per-syscall summary for one run"
perf trace -s ./svc slow 2>&1 >/dev/null | grep -E '^ +(syscall|-+|fsync|openat|write|close) ' | head -6
echo "--- bpftrace: which files does svc open (an opensnoop in one line)"
bpftrace -q -e 'tracepoint:syscalls:sys_enter_openat /comm == "svc"/ { @[str(args->filename)] = count(); }' -c './svc slow' 2>&1 | grep -v '^pid' | grep -E '^@' | head -6
echo "--- bpftrace: fsync latency histogram, in microseconds"
bpftrace -q -e 'tracepoint:syscalls:sys_enter_fsync /comm == "svc"/ { @s[tid] = nsecs; }
  tracepoint:syscalls:sys_exit_fsync /@s[tid]/ { @us = hist((nsecs - @s[tid]) / 1000); delete(@s[tid]); }
  END { clear(@s); }' -c './svc slow' 2>&1 | grep -vE '^pid|^$|RLIMIT_MEMLOCK'
