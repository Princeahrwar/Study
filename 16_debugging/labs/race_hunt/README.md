# Race hunt (DBG 06)

The programs and scripts behind [DBG 06, concurrency bugs](../../06_concurrency_bugs.md). Needs `gcc` with ThreadSanitizer, Valgrind, `stress-ng`, `bpftrace` (for `contention.sh`, as root) and root for `inversion.c` (real-time scheduling). Most programs assume at least 2 CPUs.

| File | Section | Build and run |
|---|---|---|
| `race.c` | 2.1, 2.2 | `gcc -g -O2 -pthread -o race race.c && ./race plain`; TSan: `gcc -g -O1 -pthread -fsanitize=thread -o race_tsan race.c` |
| `flag.c`, `flag.sh` | 2.3 | `./flag.sh` (builds at -O0 and -O2) |
| `vg.sh` | 2.4 | Helgrind and DRD on `race.c` and `lockorder.c` |
| `deadlock.c`, `hang.sh` | 3.1 | `gcc -g -O0 -pthread -o deadlock deadlock.c && ./hang.sh` |
| `lockorder.c` | 3.2 | TSan build, as for `race.c` |
| `oversell.c` | 4 | `gcc -O2 -pthread -o oversell oversell.c && ./oversell; ./oversell cas` |
| `litmus.c`, `litmus.sh` | 5 | `./litmus.sh` (pins threads to CPUs 0 and 1) |
| `lazy.c`, `repeat.sh` | 6 | `gcc -O2 -pthread -o lazy lazy.c && ./repeat.sh` |
| `contend.c`, `lockwait.bt`, `contention.sh` | 7 | `./contention.sh` as root |
| `inversion.c` | 8 | `gcc -O2 -pthread -o inversion inversion.c && sudo ./inversion && sudo ./inversion pi` |
| `tcost.sh` | 9 | Cost of TSan, Helgrind and DRD |
