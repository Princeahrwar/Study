#!/bin/bash
# strip.sh: ship a stripped binary, keep its debug information apart, find it again by build ID
set -e
mkdir -p ship debug && rm -f ship/orders debug/orders.debug
gcc -g -O2 -Wall -o orders.full orders.c
objcopy --only-keep-debug orders.full debug/orders.debug     # everything gdb needs, nothing that runs
objcopy --strip-all orders.full ship/orders                  # what goes to the device or the container
objcopy --add-gnu-debuglink=debug/orders.debug ship/orders   # a name and a CRC, as a hint
ls -l orders.full ship/orders debug/orders.debug | awk '{print $5, $9}'
echo "--- build IDs"
readelf -n orders.full        | awk '/Build ID/ {print "orders.full        ", $3}'
readelf -n ship/orders        | awk '/Build ID/ {print "ship/orders        ", $3}'
readelf -n debug/orders.debug 2>/dev/null | awk '/Build ID/ {print "debug/orders.debug ", $3}'
echo "--- sections left in the shipped binary"
readelf -S -W ship/orders | grep -o ' \.[a-zA-Z_.-]*[a-zA-Z]' | tr -d '\n'; echo
echo "--- symbols"
nm ship/orders 2>&1 | head -1
nm debug/orders.debug | grep -E ' (price|find_customer|main)' 
