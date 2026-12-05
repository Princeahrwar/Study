# Hard bugs lab (DBG 08)

Programs and scripts for [DBG 08: Record and replay, and the hardest bugs](../../08_record_replay_and_hard_bugs.md). Needs `gcc`, `clang` (with libFuzzer and the sanitizers), gdb, Valgrind, `cvise` and `git`. `rr` needs a machine with hardware performance counters; `rr.sh` shows how to check.

## Files

| File | What it is | Section |
|---|---|---|
| `corrupt.c`, `reverse.gdb` | A pointer overwritten by an unbounded copy; found by running backwards: `gcc -g -O1 -o corrupt corrupt.c && gdb -q -batch -x reverse.gdb ./corrupt` | 2 |
| `loop.c`, `limits.sh` | What `record full` costs, and an instruction it cannot record (`gcc -g -O1 -o loop loop.c` first; about 40 s) | 3 |
| `rr.sh` | Whether `rr` and the PMU work on this machine | 4 |
| `layout.c`, `hashorder.c`, `uninit.c`, `vanish.sh` | ASLR, environment and uninitialised memory under and outside gdb | 5 |
| `overflow.c`, `optbisect.sh` | An `-O2`-only result, the pass found with `-opt-bisect-limit`, and UBSan's verdict | 6 |
| `stats.c`, `interesting*.sh`, `reduce.sh` | `cvise` with four interestingness tests: `./reduce.sh interesting4.sh` (1 to 10 minutes each) | 7 |
| `record_fuzz.c`, `fuzz.sh` | libFuzzer finds an off-by-one overflow and minimises the input | 8 |
| `bisect.sh` | A 40-commit repository and `git bisect run` | 9 |

## Notes

- The first three interestingness tests are deliberately incomplete: the reducer finds a different bug with each. Read section 7 before reusing them.
- `fuzz.sh` and `reduce.sh` work in `/tmp/fz` and `/tmp/reduce`; `bisect.sh` in `/tmp/bisect`.
