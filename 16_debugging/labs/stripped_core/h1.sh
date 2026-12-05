#!/bin/bash
# h1.sh: the crash handler's output from a stripped binary, turned back into source lines
ulimit -S -c unlimited; rm -f /tmp/cores/core.handler.*
cd ship
./handler null 2> ../crash.log; echo "exit status $?"
cd ..
cat crash.log; ls /tmp/cores | grep handler
echo "--- offsets in the log, through addr2line on the debug file"
grep -o 'handler(+0x[0-9a-f]*)' crash.log | grep -o '0x[0-9a-f]*' | xargs addr2line -e debug/handler.debug -f -i -p
echo "--- the same, with 1 subtracted from return addresses (every frame after the faulting one)"
grep -o 'handler(+0x[0-9a-f]*)' crash.log | grep -o '0x[0-9a-f]*' | awk 'NR <= 2 {print; next} {printf "0x%x\n", strtonum($1) - 1}' | xargs addr2line -e debug/handler.debug -f -i -p
