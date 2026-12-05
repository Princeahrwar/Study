#!/bin/bash
# interesting2.sh: the same test, guarded: no warnings, the same output on two -O0 runs, and the -O0
# build clean under UBSan except for one signed-overflow report
clang -O0 -Wall -Wextra -Werror -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
a=$(timeout 2 ./o0) || exit 1; a2=$(timeout 2 ./o0); b=$(timeout 2 ./o2) || exit 1
[ -n "$a" ] && [ "$a" = "$a2" ] && [ "$a" != "$b" ] || exit 1
clang -O0 -w -fsanitize=undefined,address -o ou stats.c 2>/dev/null || exit 1
r=$(timeout 5 ./ou 2>&1 >/dev/null)
[ "$(echo "$r" | grep -c 'runtime error')" = 1 ] && echo "$r" | grep -q 'signed integer overflow' && ! echo "$r" | grep -q AddressSanitizer
