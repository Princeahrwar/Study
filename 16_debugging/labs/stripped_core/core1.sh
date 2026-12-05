#!/bin/bash
# core1.sh: let the program dump core, then debug the core
rm -f /tmp/cores/core.orders.*
echo "core_pattern: $(cat /proc/sys/kernel/core_pattern)"
ulimit -S -c 0;        ./orders; echo "exit status $? (ulimit -c 0)"; ls /tmp/cores | grep -c orders
ulimit -S -c unlimited; ./orders; echo "exit status $? (ulimit -c unlimited)"
ls -l /tmp/cores/ | awk '/orders/ {print $5, $9}'
