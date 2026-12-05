#!/bin/bash
# optbisect.sh: which optimisation pass changes the answer? Binary search with clang's -opt-bisect-limit
good=$(clang -O0 -o ov overflow.c && ./ov 2147483647)
echo "reference (-O0):     $good"
echo "full -O2:            $(clang -O2 -o ov overflow.c && ./ov 2147483647)"
n=$(clang -O2 -mllvm -opt-bisect-limit=-1 -c -o /dev/null overflow.c 2>&1 | grep -c '^BISECT')
echo "passes that may be skipped: $n"
lo=0; hi=$n; steps=0                       # invariant: limit lo gives the -O0 answer, limit hi does not
while [ $((hi - lo)) -gt 1 ]; do
  mid=$(((lo + hi) / 2)); steps=$((steps + 1))
  out=$(clang -O2 -mllvm -opt-bisect-limit=$mid -o ov overflow.c 2>/dev/null && ./ov 2147483647)
  if [ "$out" = "$good" ]; then lo=$mid; else hi=$mid; fi
done
echo "first pass that changes the output, found in $steps builds:"
clang -O2 -mllvm -opt-bisect-limit=$hi -c -o /dev/null overflow.c 2>&1 | grep "($hi)"
echo "--- is it the compiler's fault? UBSan, and -fwrapv (defined wrap-around)"
clang -O0 -g -fsanitize=undefined -o ov_ub overflow.c && ./ov_ub 2147483647 2>&1 | sed 's/^overflow.c://'
echo "clang -O2 -fwrapv: $(clang -O2 -fwrapv -o ov overflow.c && ./ov 2147483647)"
echo "gcc -O0 (folds it even here): $(gcc -O0 -o ov overflow.c && ./ov 2147483647)"
