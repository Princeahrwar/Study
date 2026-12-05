#!/bin/bash
# interesting.sh: the test cvise keeps true: it compiles, runs, and -O0 and -O2 print different things
clang -O0 -w -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
a=$(timeout 2 ./o0) || exit 1; b=$(timeout 2 ./o2) || exit 1
[ -n "$a" ] && [ "$a" != "$b" ]
