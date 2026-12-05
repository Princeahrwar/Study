#!/bin/bash
# matrix.sh: every bug under every tool; prints what each tool reported, or "-" for nothing
DBG=/lib/x86_64-linux-gnu/libc_malloc_debug.so.0
run() { timeout 60 "$@" > /tmp/m.out 2>&1; echo $?; } 2>/dev/null
printf "%-7s %-11s %-24s %-22s %-27s %-18s %-13s\n" bug plain ASan+LSan UBSan MSan Valgrind MALLOC_CHECK_
for b in heap stack global uaf double leak uninit ub; do
  s=$(run ./bugs $b); plain=$([ $s -ne 0 ] && echo "dies ($s)" || echo "-")
  run ./bugs_asan $b > /dev/null
  asan=$(grep -oE '(AddressSanitizer|LeakSanitizer): [a-z-]+( double-free)?' /tmp/m.out | head -1 | sed 's/.*: //;s/detected/leak/'); asan=${asan:--}
  run ./bugs_ubsan $b > /dev/null
  ubsan=$(grep -o 'runtime error: .*' /tmp/m.out | sed -E 's/.*out of bounds.*/bounds/; s/.*insufficient space.*/object-size/; s/.*signed integer overflow.*/signed-overflow/; s/.*shift exponent.*/shift/' | sort -u | tr '\n' ',' | sed 's/,$//'); ubsan=${ubsan:--}
  run ./bugs_msan $b > /dev/null
  msan=$(grep -oE 'MemorySanitizer: [a-z-]+' /tmp/m.out | head -1 | sed 's/.*: //'); msan=${msan:--}
  run valgrind -q --leak-check=full --errors-for-leak-kinds=definite --error-exitcode=99 ./bugs $b > /dev/null
  vg=$(grep -oE '(Invalid (read|write|free)|Conditional jump|definitely lost)' /tmp/m.out | head -1); vg=${vg:--}
  s=$(LD_PRELOAD=$DBG MALLOC_CHECK_=3 run ./bugs $b); mc=$([ $s -ne 0 ] && echo "aborts ($s)" || echo "-")
  printf "%-7s %-11s %-24s %-22s %-27s %-18s %-13s\n" $b "$plain" "$asan" "$ubsan" "$msan" "$vg" "$mc"
done
