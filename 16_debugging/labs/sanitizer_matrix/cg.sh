#!/bin/bash
# cg.sh: Cachegrind's simulated data-cache misses for row-order against column-order traversal
for order in row col; do
  valgrind --tool=cachegrind --cache-sim=yes --cachegrind-out-file=/tmp/cg.$order ./cache $order 2>&1 | grep -E 'D +refs|D1 +misses|LLd +misses' | sed "s/^==[0-9]*==/$order:/"
done
