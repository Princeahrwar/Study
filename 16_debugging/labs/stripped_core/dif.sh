#!/bin/bash
# dif.sh: serve the debug files from a local debuginfod, and let gdb fetch them by build ID
CORE=$(ls /tmp/cores/core.orders.* | head -1)
ID=$(readelf -n ship/orders | awk '/Build ID/ {print $3}')
rm -rf /tmp/dicache /tmp/di.sqlite
debuginfod -d /tmp/di.sqlite -p 8002 -F debug > /tmp/debuginfod.log 2>&1 &
SERVER=$!
for i in $(seq 1 50); do curl -s localhost:8002/metrics | grep -q 'scanned_files_total.*[1-9]' && break; sleep 0.2; done
export DEBUGINFOD_URLS=http://localhost:8002 DEBUGINFOD_CACHE_PATH=/tmp/dicache
echo "=== debuginfod-find debuginfo $ID"
debuginfod-find debuginfo $ID
echo "=== gdb with an empty cache: only the server can help"
rm -rf /tmp/dicache
gdb -q -batch -iex 'set debuginfod enabled on' -ex bt ship/orders $CORE 2>&1 | grep -v libthread_db
kill $SERVER
