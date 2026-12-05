#!/bin/bash
# smash2.sh: read both smashed-stack cores
gdb -q -batch -x sm.gdb ./smash $(ls /tmp/cores/core.smash.*.11) 2>&1 | grep -v libthread_db | sed 1,3d
echo "=== the build with the stack protector"
gdb -q -batch -ex bt ./smash_ssp $(ls /tmp/cores/core.smash_ssp.*) 2>&1 | grep '^#' | awk '!seen[$1]++'
