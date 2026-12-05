# Sanitizer matrix (DBG 05)

The programs and scripts behind [DBG 05, memory bugs: sanitizers and Valgrind](../../05_memory_bugs_sanitizers_and_valgrind.md). Needs `gcc`, `clang` (for MemorySanitizer) and Valgrind with `ms_print`.

Run `./build.sh` first: it builds `bugs.c` five ways (plain, ASan, UBSan, MSan, ASan + UBSan).

| File | Section | What it shows |
|---|---|---|
| `bugs.c`, `plain.sh` | 1 | Eight bugs; seven run silently in a plain build |
| `asm_shadow.sh` | 2.1 | The shadow check ASan compiles before a store |
| `./bugs_asan heap` | 2.2 | A full ASan report with shadow bytes |
| `misses.c` | 2.5 | Three bugs ASan does not report (`gcc -g -O1 -fsanitize=address -o misses_asan misses.c`) |
| `grow.c`, `massif.sh` | 6.2 | Reachable heap growth found by Massif (`gcc -g -O1 -o grow grow.c`) |
| `cache.c`, `cg.sh` | 6.3 | Row against column order under Cachegrind (`gcc -g -O1 -o cache cache.c`) |
| `matrix.sh`, `reports.sh` | 7 | Every bug under every tool; each tool's report |
| `work.c`, `bench.py` | 8 | Time and memory cost of each tool (build commands in the tutorial's run, or see `bench.py`'s list) |

`bench.py` expects `work`, `work_asan`, `work_ubsan`, `work_msan` and `work_asan_ubsan`, built from `work.c` with the same flags as `build.sh`.
