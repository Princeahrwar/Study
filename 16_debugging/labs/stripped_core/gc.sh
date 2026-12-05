#!/bin/bash
# gc.sh: take a core of a running process without stopping it for long
sleep 30 & P=$!
sleep 0.2
gcore -o /tmp/cores/live $P 2>&1 | tail -1
ls -l /tmp/cores/live.$P | awk '{print $5, $9}'
ps -o pid,stat,comm -p $P
kill $P
