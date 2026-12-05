#!/bin/bash
# vanish.sh: three reasons a bug looks different under a debugger, or at another optimisation level
gcc -g -O0 -o layout layout.c; gcc -O2 -o hashorder hashorder.c
echo "--- layout: two normal runs, then one under gdb"
./layout | head -1; ./layout | head -1
gdb -q -batch -ex run ./layout 2>&1 | grep -E '^stack|^LINES'
echo "--- hashorder: 6 normal runs, then 3 with randomisation off (setarch -R), counted"
for i in 1 2 3 4 5 6; do ./hashorder; done | sort | uniq -c
for i in 1 2 3; do setarch -R ./hashorder; done | sort | uniq -c
echo "--- uninit: the same source at three optimisation levels"
for o in 0 1 2; do gcc -O$o -w -o uninit_O$o uninit.c; echo "-O$o: $(./uninit_O$o)"; done
echo "--- what finds it instead: the compiler warning, and Valgrind"
gcc -O2 -Wall -c -o /dev/null uninit.c 2>&1 | grep -E 'uninitialized' | sed 's/^uninit.c://'
gcc -g -O0 -w -o uninit_g uninit.c && valgrind -q --track-origins=yes ./uninit_g 2>&1 | grep -E 'depends on|created by|at 0x.*count_positive|by 0x.*main' | sed 's/==[0-9]*==/==PID==/' | head -4
