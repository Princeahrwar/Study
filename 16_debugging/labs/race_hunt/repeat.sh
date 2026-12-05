#!/bin/bash
# repeat.sh: how often does the lazy-init race show, under different conditions? 1000 runs each
count() { local n=0; for i in $(seq 1000); do "$@" || n=$((n+1)); done; echo $n; }
printf "%-42s %s\n" "condition" "failures in 1000 runs"
printf "%-42s %s\n" "plain, 2 CPUs"                       "$(count ./lazy)"
printf "%-42s %s\n" "pinned to one CPU (taskset -c 0)"     "$(count taskset -c 0 ./lazy)"
stress-ng --cpu 2 --quiet & S=$!; sleep 0.5
printf "%-42s %s\n" "2 CPUs, under stress-ng --cpu 2"     "$(count ./lazy)"
kill $S; wait $S 2>/dev/null
printf "%-42s %s\n" "WIDEN=100 (usleep inside the window)" "$(WIDEN=100 count ./lazy)"
