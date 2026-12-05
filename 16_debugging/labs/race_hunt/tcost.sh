#!/bin/bash
# tcost.sh: time of the race-free mutex version of race.c (2 x 1,000,000 locked increments) under each thread checker
gcc -g -O1 -pthread -o race_o1 race.c
gcc -g -O1 -pthread -fsanitize=thread -o race_tsan race.c
t() { local s=$(date +%s.%N); "$@" > /dev/null 2>&1; echo "$(date +%s.%N) - $s" | bc; }
base=$(t ./race_o1 mutex)
printf "%-22s %6.2f s\n" "native" $base
for name in "ThreadSanitizer" "Helgrind" "DRD"; do
  case $name in
    ThreadSanitizer) d=$(t ./race_tsan mutex) ;;
    Helgrind) d=$(t valgrind --tool=helgrind ./race_o1 mutex) ;;
    DRD) d=$(t valgrind --tool=drd ./race_o1 mutex) ;;
  esac
  printf "%-22s %6.2f s  %5.0fx\n" "$name" $d $(echo "$d / $base" | bc -l)
done
