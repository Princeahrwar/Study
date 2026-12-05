# Live triage lab (DBG 07)

Programs and scripts for [DBG 07: Debugging live systems without stopping them](../../07_debugging_live_systems.md). Each script starts a misbehaving process, examines it from outside, and kills it. Most need root (`/proc/PID/stack`, `perf`, `bpftrace`).

## Build

```bash
gcc -g -O1 -Wall -Wno-unused-result -o svc svc.c
gcc -g -O1 -o dstate dstate.c
gcc -O2 -Wall -o sysloop sysloop.c
gcc -o sysloop_none none.c
mkdir -p lib && gcc -shared -fPIC -o lib/libgreet.so greet.c && gcc -o hello hello.c -Llib -lgreet
```

`inject.sh` builds `shim.so` itself.

## Files

| File | What it is | Section |
|---|---|---|
| `svc.c` | The "service": modes `slow`, `hang`, `spin`, `fdleak`, `grow` | All |
| `dstate.c`, `dstate.sh` | A `vfork` parent in state `D`, and a signal that ends it | 2 |
| `hang.sh` | A blocked read, diagnosed with `ps`, `/proc`, `strace -p`, `ss` | 3 |
| `strace.sh` | `strace -c`, `-c -w`, `-tt -T`, `-k`, `-f` on the slow service | 4 |
| `sysloop.c`, `none.c`, `overhead.sh` | What `strace`, `--seccomp-bpf` and `bpftrace` cost | 5 |
| `spin.sh` | 100 % CPU: `pidstat`, gdb stack samples, `perf record` | 6 |
| `fdleak.sh` | A descriptor leak to `EMFILE`: `limits`, `/proc/PID/fd`, `lsof` | 7.1 |
| `grow.sh` | A memory leak: `status`, `pmap -x`, `malloc_stats()` via gdb | 7.2 |
| `greet.c`, `hello.c`, `ld.sh` | A missing library: `ldd`, `LD_DEBUG=libs`, `bindings` | 8 |
| `shim.c`, `inject.sh` | An `LD_PRELOAD` wrapper for `fsync`, and `strace -e inject` | 9 |
| `ebpf.sh` | `perf trace -s` and `bpftrace` one-liners | 10 |

## Notes

- The journal is `/var/tmp/svc.journal`. Put it on a real disk: on tmpfs `fsync` returns at once.
- `perf record` uses `-e cpu-clock` because the VM it was written on exposes no hardware counters; on real hardware leave `-e` out.
- `fdleak.sh` sets `ulimit -n 256` in its own shell only.
