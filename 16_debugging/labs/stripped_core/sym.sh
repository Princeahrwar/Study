#!/bin/bash
# sym.sh: the same core, read with no debug information, then found by build ID, then from a debuginfod server
CORE=$(ls /tmp/cores/core.orders.* | head -1)
G="gdb -q -batch -iex 'set debuginfod enabled off'"
echo "=== 1. stripped binary, debug file not where gdb looks"
eval $G -ex bt ship/orders $CORE 2>&1 | grep -v libthread_db
echo "=== 2. debug file installed under .build-id/xx/rest.debug"
ID=$(readelf -n ship/orders | awk '/Build ID/ {print $3}')
mkdir -p symstore/.build-id/${ID:0:2}
cp debug/orders.debug symstore/.build-id/${ID:0:2}/${ID:2}.debug
find symstore -type f
eval $G -iex "'set debug-file-directory $PWD/symstore'" -ex bt -ex "'info symbol \$pc'" ship/orders $CORE 2>&1 | grep -v libthread_db
