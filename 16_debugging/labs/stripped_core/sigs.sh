#!/bin/sh
# sigs.sh: run each crash under gdb and print the signal, its si_code and the faulting address
for m in segv wild ro stack bus abrt fpe ill; do
  gdb -q -batch -ex run -ex 'printf "%-6s %-8s si_code=%d si_addr=%p  pc: ", "'$m'", $_siginfo.si_signo == 11 ? "SIGSEGV" : $_siginfo.si_signo == 7 ? "SIGBUS" : $_siginfo.si_signo == 6 ? "SIGABRT" : $_siginfo.si_signo == 8 ? "SIGFPE" : "SIGILL", $_siginfo.si_code, $_siginfo._sifields._sigfault.si_addr' -ex 'x/i $pc' --args ./crashes $m 2>&1 | grep -E '^(segv|wild|ro|stack|bus|abrt|fpe|ill) '
done
