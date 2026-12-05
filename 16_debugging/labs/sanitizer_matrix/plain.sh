#!/bin/bash
# plain.sh: the eight bugs in an ordinary build
for b in heap stack global uaf double leak uninit ub; do
  ./bugs $b > /tmp/p.out 2>&1; s=$?
  printf "%-7s exit %-4s %s\n" $b $s "$(tr '\n' ' ' < /tmp/p.out)"
done
