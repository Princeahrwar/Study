#!/bin/bash
# h2.sh: a stack overflow, with and without an alternate signal stack
cd ship
echo "--- with sigaltstack"
./handler stack 2> /tmp/h2.log; echo "exit status $?, handler wrote $(wc -l < /tmp/h2.log) lines:"; head -4 /tmp/h2.log
echo "--- without"
./handler stack noalt 2> /tmp/h2.log; echo "exit status $?, handler wrote $(wc -l < /tmp/h2.log) lines"
