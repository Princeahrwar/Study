#!/bin/bash
# rr.sh: why rr cannot run here
rr --version
echo "--- rr record"
rr record ./loop 2>&1 | head -2
echo "--- the PMU devices this VM exposes (a bare-metal x86 machine also lists 'cpu')"
ls /sys/bus/event_source/devices/
echo "--- perf asked for a hardware event"
perf stat -e branches -- ./loop 2>&1 | grep -E 'branches|not supported' | sed 's/^ *//'
