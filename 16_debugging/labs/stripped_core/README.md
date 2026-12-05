# Stripped binaries, cores and crash handlers (DBG 04)

The programs and scripts behind [DBG 04, crashes, core dumps and symbols](../../04_crashes_core_dumps_and_symbols.md). Several scripts change `/proc/sys/kernel/core_pattern` (system-wide) and need root: run them in a VM. They write cores to `/tmp/cores` and assume `gdb`, binutils, elfutils (`eu-stack`) and `debuginfod` are installed.

Start with `./build.sh`, which builds every program and creates `ship/` (stripped binaries) and `debug/` (their debug files). Then `echo '/tmp/cores/core.%e.%p.%s' > /proc/sys/kernel/core_pattern`.

| Script | Section | What it shows |
|---|---|---|
| `sigs.sh` | 1 | Each crash signal with `si_code` and `si_addr` (`crashes.c`) |
| `core1.sh` | 2.1 | A core with the soft limit raised, none without |
| `pipe.sh`, `collect.sh` | 2.2 | A pipe `core_pattern` and a minimal collector |
| `gc.sh` | 2.3 | `gcore` on a running process |
| `pm.gdb` | 3 | Post-mortem session on `orders`' core (run `core1.sh` first) |
| `strip.sh` | 4.1 | Split, strip, link; build IDs |
| `core2.sh`, `sym.sh` | 4.2 | The stripped binary's core, without and with the debug file found by build ID |
| `dif.sh` | 4.3 | A local `debuginfod` server and gdb fetching from it |
| `h1.sh`, `es.sh` | 5 | A crash handler's log decoded with `addr2line`; load base and `eu-stack` |
| `unwind.sh` | 6.1 | Frame pointers and `.eh_frame`, four builds (`deep.c`) |
| `sm.sh`, `sm.gdb`, `smash2.sh` | 6.2 | A smashed stack, without and with the stack protector |
| `h2.sh` | 7 | Stack overflow with and without `sigaltstack` (`handler.c`) |
