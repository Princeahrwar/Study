#!/bin/bash
# sm.sh: what a smashed stack looks like to the debugger, and with the stack protector
ulimit -S -c unlimited; rm -f /tmp/cores/core.smash*
LONG=AAAAAAAABBBBBBBBCCCCCCCCDDDDDDDDEEEEEEEE
./smash "$LONG" > /dev/null; echo "smash: exit status $?"
./smash_ssp "$LONG" > /dev/null; echo "smash_ssp: exit status $?"
ls /tmp/cores | grep smash
