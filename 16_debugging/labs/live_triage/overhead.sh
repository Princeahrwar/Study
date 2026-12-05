#!/bin/bash
# overhead.sh: one program, 200,000 getppid calls, under different tracers
t() { local s=$(date +%s.%N); "$@" > /dev/null 2>&1; echo "$(date +%s.%N) - $s" | bc; }
base=$(t ./sysloop)
row() { printf "%-48s %7.3f s  %6.0fx\n" "$1" $2 $(echo "$2 / $base" | bc -l); }
row "native" $base
row "strace (every call printed to /dev/null)" $(t strace -o /dev/null ./sysloop)
row "strace -e trace=openat (stops on every call)" $(t strace -o /dev/null -e trace=openat ./sysloop)
row "strace --seccomp-bpf -e trace=openat" $(t strace -o /dev/null --seccomp-bpf -f -e trace=openat ./sysloop)
row "bpftrace counting syscalls (in-kernel)" $(t bpftrace -e 'tracepoint:raw_syscalls:sys_enter /comm == "sysloop"/ { @n = count(); }' -c ./sysloop)
row "  of which bpftrace's own start-up and exit" $(t bpftrace -e 'tracepoint:raw_syscalls:sys_enter /comm == "nosuchcomm"/ { @n = count(); }' -c ./sysloop_none)
