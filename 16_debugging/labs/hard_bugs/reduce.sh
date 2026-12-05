#!/bin/bash
# reduce.sh: shrink stats.c to the smallest program that still differs between -O0 and -O2
# usage: ./reduce.sh interesting.sh   or   ./reduce.sh interesting2.sh
T=${1:-interesting.sh}
rm -rf /tmp/reduce && mkdir /tmp/reduce && cp stats.c $T /tmp/reduce/ && cd /tmp/reduce
echo "test: $T"; echo "before: $(wc -l < stats.c) lines, $(wc -c < stats.c) bytes"
s=$(date +%s); cvise --n 2 --timeout 20 ./$T stats.c > cvise.log 2>&1; e=$(date +%s)
echo "after:  $(wc -l < stats.c) lines, $(wc -c < stats.c) bytes, in $((e - s)) s"
echo "--- the reduced program"
cat stats.c
echo "--- and its two outputs"
clang -O0 -w -o o0 stats.c && echo "-O0: $(./o0)"; clang -O2 -w -o o2 stats.c && echo "-O2: $(./o2)"
