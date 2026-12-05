#!/bin/bash
# pipe.sh: hand cores to a program instead of writing a file
rm -rf /tmp/crashes
old=$(cat /proc/sys/kernel/core_pattern)
echo "|$PWD/collect.sh %P %e %s %t" > /proc/sys/kernel/core_pattern
cat /proc/sys/kernel/core_pattern
ulimit -S -c 0                                # note: no core size limit needed in pipe mode
./orders > /dev/null; echo "exit status $?"
sleep 0.5
echo "$old" > /proc/sys/kernel/core_pattern
find /tmp/crashes -type f | sort | xargs ls -l | awk '{print $5, $9}'
cat /tmp/crashes/*/cmdline; echo; cat /tmp/crashes/*/info
gunzip -c /tmp/crashes/*/core.gz > /tmp/crashes/core
gdb -q -batch -ex bt ./orders /tmp/crashes/core 2>&1 | grep '^#'
