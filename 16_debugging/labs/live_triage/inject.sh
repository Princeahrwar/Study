#!/bin/bash
# inject.sh: wrap and break fsync, with an LD_PRELOAD shim and with strace's fault injection
gcc -shared -fPIC -O2 -o shim.so shim.c -ldl
echo "--- LD_PRELOAD shim: count and time"
LD_PRELOAD=./shim.so ./svc slow; echo "exit status $?"
echo "--- LD_PRELOAD shim: every 50th fsync fails with EIO"
SHIM_FAIL_EVERY=50 LD_PRELOAD=./shim.so ./svc slow; echo "exit status $? (the program never noticed)"
echo "--- strace fault injection: the same, without writing any code"
strace -e trace=fsync -e inject=fsync:error=EIO:when=50+50 ./svc slow 2>&1 | grep -E 'INJECTED|exited' | head -5
