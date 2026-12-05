# gdb drills (DBG 03)

The programs and gdb scripts behind [DBG 03, gdb in depth](../../03_gdb_advanced.md). Each script reproduces one session from the tutorial.

Build everything:

```sh
for f in corrupt hits procs calc spin many; do gcc -g -O0 -Wall -o $f $f.c; done
gcc -g -O0 -Wall -pthread -o deadlock deadlock.c
gcc -g -O0 -Wall -pthread -o sched sched.c
g++ -g -O0 -Wall -o stl stl.cpp
```

| Script | Program | Section |
|---|---|---|
| `w1.gdb`, `w2.gdb`, `w3.gdb` | `./corrupt` | 2.1 to 2.3: watchpoints, a conditional watchpoint, `rwatch` and `awatch` |
| `timewatch.sh`, `w4.gdb`, `w5.gdb`, `sc.gdb` | `./spin`, `./many`, `./calc 50` | 2.4: hardware against software, limits, scope |
| `b1.gdb`, `costhit.sh` | `./hits 20000` | 3: `commands`, `dprintf`, cost per hit |
| `k1.gdb`, `k2.gdb` | `./procs` | 4 and 5: catchpoints, signals, fork and exec |
| `d1.gdb`, `waitgraph.py` | `./deadlock` (attach with `-p`) | 6.1 and 10.1: attach, threads, deadlock |
| `s1.gdb`, `s2.gdb` | `./sched` | 6.2 and 6.3: scheduler locking, non-stop |
| `c1.gdb`, `c2.gdb`, `ck.gdb` | `./calc` | 7: call, set, return, jump, checkpoint |
| `a1.gdb` | `./calc 7` | 8: instruction level |
| `p1.gdb` | `./stl` | 9: C++ |
| `rarebp.py` | `./hits 20000` | 10.2: a Python breakpoint |

Run a script with `gdb -q -batch -x SCRIPT ./PROGRAM` (add `--args` for arguments). For the deadlock: `./deadlock & gdb -q -batch -p $! -x d1.gdb`, then `kill %1`.
