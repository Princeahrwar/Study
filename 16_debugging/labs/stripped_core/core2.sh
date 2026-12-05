#!/bin/bash
# core2.sh: crash the stripped binary and write a core
rm -f /tmp/cores/core.orders.*
ulimit -S -c unlimited
./ship/orders > /dev/null
ls /tmp/cores | grep orders
