#!/bin/bash
# vg.sh: Valgrind's thread checkers on the plain (uninstrumented) binaries
gcc -g -O1 -pthread -o race_o1 race.c
gcc -g -O1 -pthread -o lockorder lockorder.c
F() { sed 's/^==[0-9]*==/==PID==/' | grep -E "$1" ; }
echo "=== Helgrind, lockorder"
valgrind -q --tool=helgrind ./lockorder 2>&1 | F 'lock order|Observed|followed by|Required order|(transfer|report) \(lockorder' | head -9
echo "=== Helgrind, race plain"
valgrind -q --tool=helgrind ./race_o1 plain 2>&1 | F 'Possible data race|work \(race|Location|is global|^plain' | head -6
echo "=== DRD, race plain"
valgrind -q --tool=drd ./race_o1 plain 2>&1 | F 'Conflicting|work \(race|Allocation|^plain' | head -5
