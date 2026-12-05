# bench.py: wall time (best of 5; Valgrind best of 2) and peak memory of the same workload under each tool
import os, resource, subprocess, time
N = "400000"
DBG = "/lib/x86_64-linux-gnu/libc_malloc_debug.so.0"
runs = [
    ("native", ["./work", N], {}),
    ("MALLOC_CHECK_=3", ["./work", N], {"LD_PRELOAD": DBG, "MALLOC_CHECK_": "3"}),
    ("UBSan", ["./work_ubsan", N], {}),
    ("ASan (+LSan)", ["./work_asan", N], {}),
    ("ASan, malloc_context=2", ["./work_asan", N], {"ASAN_OPTIONS": "malloc_context_size=2"}),
    ("ASan + UBSan", ["./work_asan_ubsan", N], {}),
    ("MSan", ["./work_msan", N], {}),
    ("Valgrind Memcheck", ["valgrind", "-q", "--leak-check=full", "./work", N], {}),
]
base_t = base_m = None
print("%-23s %8s %9s %10s %9s" % ("tool", "time s", "slowdown", "peak MB", "memory x"))
for name, cmd, env in runs:
    best = None
    for _ in range(5 if name != "Valgrind Memcheck" else 2):
        r0 = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        t0 = time.time(); out = subprocess.run(cmd, env={**os.environ, **env}, capture_output=True, text=True); t = time.time() - t0
        best = t if best is None else min(best, t)
    # ru_maxrss of children is the maximum over all children so far, so measure each tool in a fresh process tree
    m = int(subprocess.run(["python3", "-c", "import resource,subprocess,os,sys; subprocess.run(sys.argv[1:], env={**os.environ, **%r}, capture_output=True); print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)" % env] + cmd, capture_output=True, text=True).stdout) / 1024
    if base_t is None: base_t, base_m = best, m
    assert out.stdout.strip() == "total 999216600385191", out.stdout + out.stderr[:300]
    print("%-23s %8.2f %8.1fx %10.0f %8.1fx" % (name, best, best / base_t, m, m / base_m))
