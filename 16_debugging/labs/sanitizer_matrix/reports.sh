#!/bin/bash
# reports.sh: what each tool's report looks like for a use-after-free, a leak and an uninitialised read
echo "=== ASan, use after free (the three stacks: the bad access, the free, the allocation)"
./bugs_asan uaf 2>&1 | grep -E 'ERROR|^READ|^WRITE|freed by|allocated by|previously|located|#[01] .*bugs.c' | sed 's/ (BuildId.*//; s/^==[0-9]*==/==PID==/'
echo "=== LSan (part of ASan), leak"
./bugs_asan leak 2>&1 | grep -E 'leak of|#1 .*bugs.c|SUMMARY' | sed 's/^==[0-9]*==/==PID==/'
echo "=== MSan with origins, uninitialised read"
./bugs_msan uninit 2>&1 | grep -E 'WARNING|#0 .*bugs.c|was created by|#[01] .*(malloc|bugs.c)' | sed 's/ (\/home.*//; s/^==[0-9]*==/==PID==/'
echo "=== Valgrind Memcheck, use after free"
valgrind -q ./bugs uaf 2>&1 | sed 's/^==[0-9]*==/==PID==/' | grep -v '^==PID== *$' | head -14
