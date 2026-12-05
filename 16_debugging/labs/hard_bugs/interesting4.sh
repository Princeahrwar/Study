#!/bin/bash
# interesting4.sh: require the same symptom, not just "a difference": -O0 prints the saturated
# value, -O2 the wrapped one; plus no warnings and exactly one UBSan report, a signed overflow
clang -O0 -Wall -Wextra -Werror -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
timeout 2 ./o0 | grep -q '= 2147483647$' || exit 1
timeout 2 ./o2 | grep -q '= -2147483648$' || exit 1
clang -O0 -w -fsanitize=undefined -o ou stats.c 2>/dev/null || exit 1
r=$(timeout 5 ./ou 2>&1 >/dev/null)
[ "$(echo "$r" | grep -c 'runtime error')" = 1 ] && echo "$r" | grep -q 'signed integer overflow'
