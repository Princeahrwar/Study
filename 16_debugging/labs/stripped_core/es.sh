#!/bin/bash
# es.sh: where the binary was loaded, and eu-stack on the handler's core, without and with debug information
CORE=$(ls /tmp/cores/core.handler.* | head -1)
gdb -q -batch -ex 'info proc mappings' ship/handler $CORE 2>&1 | grep -E 'Start Addr|ship/handler' | head -3
echo "--- eu-stack, stripped binary only"
eu-stack --core $CORE -e ship/handler 2>&1
ID=$(readelf -n ship/handler | awk '/Build ID/ {print $3}')
mkdir -p symstore/.build-id/${ID:0:2} && cp debug/handler.debug symstore/.build-id/${ID:0:2}/${ID:2}.debug
echo "--- eu-stack -s -i, debug file found by build ID"
eu-stack -s -i --core $CORE -e ship/handler --debuginfo-path=$PWD/symstore 2>&1
