# DBG 08: Record and replay, and the hardest bugs

*Part of the [debugging plan](00_plan.md) · You need: [DBG 03](03_gdb_advanced.md) (watchpoints), [DBG 05](05_memory_bugs_sanitizers_and_valgrind.md) (sanitizers), [DBG 06](06_concurrency_bugs.md) (intermittent failures) and [C 01](../02_c_language/01_types_conversions_and_undefined_behavior.md) (undefined behaviour). [C 11](../02_c_language/11_robust_and_secure_c.md) covers fuzzing as a testing practice.*

Some bugs survive the ordinary tools. The crash is far from the cause, and by the time it happens the evidence is overwritten. The bug disappears when you attach a debugger. It appears only at `-O2`, and someone says "compiler bug". It fails once in two hundred CI runs. The input that triggers it is a 2 MB file from a customer. Senior interviews like these bugs because they show method rather than tool knowledge:

- "The crash is in code that is clearly correct. How do you find who corrupted the data?"
- "What is record and replay, and how does `rr` work?"
- "It works under gdb and fails outside it. Why?"
- "It fails only with optimisation on. Is it the compiler?"
- "A test fails one run in a hundred. What do you do?"
- "How do you shrink a 2 MB crashing input?"

A weak answer is "add printfs until it goes away" or "turn off optimisation". A strong answer:

- goes backwards from the effect to the cause with reverse execution or a watchpoint, instead of guessing forwards;
- knows what record and replay needs from the hardware, what it costs, and where it does not work;
- treats "works under the debugger" and "only at `-O2`" as clues that point at layout, environment, uninitialised memory or undefined behaviour;
- proves a compiler bug instead of claiming one, and knows that the first suspect is undefined behaviour in your own code;
- shrinks the problem (input, program, history) mechanically: fuzzers, `cvise`, `git bisect`.

Each section below runs one of these techniques on a small program, with the output it produced. All of it ran on Linux 6.18 with 2 CPUs, `gcc` 13.3, `clang` 18.1, gdb 15.1, glibc 2.39, `cvise` 2.10 and `rr` 5.7. **`rr` itself could not run on this machine**: section 4 shows why, and explains `rr` with gdb's own recorder standing in for it.

**By the end you can:**

- debug backwards with gdb's process record: `record full`, `reverse-continue`, reverse watchpoints;
- explain how `rr` records and replays (one core at a time, system call results recorded, a hardware counter to place signals and switches), what chaos mode adds, and where `rr` cannot run;
- explain why a bug changes under a debugger: address-space randomisation, environment, uninitialised memory, timing;
- decide whether an `-O2`-only failure is undefined behaviour or a compiler bug, and find the optimisation pass involved;
- reduce a failing program with `cvise` without letting the reducer invent a different bug;
- find and minimise a crashing input with libFuzzer;
- find the commit that introduced a regression with `git bisect run`;
- run a process for intermittent CI failures.

---

## 1. Why these bugs are hard

| Bug | Why ordinary debugging fails | Technique in this tutorial |
|---|---|---|
| Effect far from cause (memory corruption) | The crash site shows the victim, not the culprit | Reverse execution, watchpoints (2, 3, 4) |
| Heisenbug: changes under the debugger | Observing changes layout, environment or timing | Remove the difference, or record the failing run (4, 5) |
| Only with optimisation | Different code, often exploiting undefined behaviour | Sanitizers, `-fwrapv` and friends, pass bisection (6) |
| Large or unknown triggering input | Too much to reason about | Fuzzing and minimisation (7, 8) |
| Regression | Too many changes since it worked | `git bisect run` (9) |
| Intermittent in CI | Not reproducible on demand | Rates, recording, chaos (10) |

The common thread is that each technique *shrinks* something: the time between cause and effect, the differences between two runs, the program, the input or the history.

---

## 2. Debugging backwards with gdb's process record

`corrupt.c` builds a two-node list. `set_name` copies a name with no bound, so a long name runs over the end of `name[16]` into the `next` pointer. Nothing goes wrong until later, when `sum` follows the pointer.

/* corrupt.c: a pointer is overwritten long before it is used; the crash site says nothing about the cause */
#include <stdio.h>
struct node { char name[16]; struct node *next; int value; };
static struct node b = { "second", 0, 2 }, a = { "first", &b, 1 };
__attribute__((noinline)) static void set_name(struct node *n, const char *s) {
    int i = 0;
    while (s[i]) { n->name[i] = s[i]; i++; }      /* no bound: a long name runs into 'next' */
    n->name[i] = 0;
}
__attribute__((noinline)) static int sum(struct node *n) { int s = 0; for (; n; n = n->next) s += n->value; return s; }
int main(int argc, char **argv) {
    printf("sum before: %d\n", sum(&a)); fflush(stdout);
    set_name(&a, argc > 1 ? argv[1] : "short");
    for (volatile int k = 0; k < 1000; k++) ;      /* other work between the cause and the effect */
    printf("sum after: %d\n", sum(&a));
    return 0;
}

```text
sum before: 3
sum after: 3
sum before: 3
/bin/bash: line 1: 16626 Segmentation fault      ./corrupt a-name-that-is-far-too-long
exit status 139
```

The crash is in `sum`, a correct function. A core dump would show `n` pointing at garbage and nothing about who wrote it. In a large program "who wrote it" can be millions of instructions back.

gdb's process record (`record full`) logs, for every instruction executed, the registers and memory it changed. With that log gdb can run the program backwards: `reverse-continue`, `reverse-step`, `reverse-next`, `reverse-finish`, all with breakpoints and watchpoints working in reverse.

break set_name
run "a-name-that-is-far-too-long"
record full
continue
echo --- where it crashed\n
bt
print n
print a.next
echo --- watch the overwritten pointer and run backwards\n
watch -l a.next
reverse-continue
bt 2
print i
print n->name
info record

```text
Breakpoint 1 at 0x1169: file corrupt.c, line 7.
sum before: 3
Breakpoint 1, set_name (n=n@entry=0x555555558040 <a>, s=0x7fffffffa2db "a-name-that-is-far-too-long") at corrupt.c:7
7           while (s[i]) { n->name[i] = s[i]; i++; }      /* no bound: a long name runs into 'next' */
Program received signal SIGSEGV, Segmentation fault.
0x00005555555551a2 in sum (n=0x6c2d6f6f742d7261, n@entry=0x555555558040 <a>) at corrupt.c:10
10      __attribute__((noinline)) static int sum(struct node *n) { int s = 0; for (; n; n = n->next) s += n->value; return s; }
--- where it crashed
#0  0x00005555555551a2 in sum (n=0x6c2d6f6f742d7261, n@entry=0x555555558040 <a>) at corrupt.c:10
#1  0x0000555555555245 in main (argc=2, argv=0x7fffffff9938) at corrupt.c:15
$1 = (struct node *) 0x6c2d6f6f742d7261
$2 = (struct node *) 0x6c2d6f6f742d7261
--- watch the overwritten pointer and run backwards
Hardware watchpoint 2: -location a.next
Hardware watchpoint 2: -location a.next
Old value = (struct node *) 0x6c2d6f6f742d7261
New value = (struct node *) 0x2d6f6f742d7261
0x0000555555555175 in set_name (n=n@entry=0x555555558040 <a>, s=0x7fffffffa2db "a-name-that-is-far-too-long") at corrupt.c:7
7           while (s[i]) { n->name[i] = s[i]; i++; }      /* no bound: a long name runs into 'next' */
#0  0x0000555555555175 in set_name (n=n@entry=0x555555558040 <a>, s=0x7fffffffa2db "a-name-that-is-far-too-long") at corrupt.c:7
#1  0x0000555555555210 in main (argc=2, argv=0x7fffffff9938) at corrupt.c:13
$3 = 23
$4 = "a-name-that-is-f"
Active record target: record-full
Replay mode:
Lowest recorded instruction number is 1.
Current instruction number is 142.
Highest recorded instruction number is 6183.
Log contains 6183 instructions.
Max logged instructions is 200000.
```

Read it in order:

1. The program crashed in `sum` with `n = 0x6c2d6f6f742d7261`. Read as little-endian bytes that is `ar-too-l`: part of the name. That alone suggests a string overflow, but not where.
2. `watch -l a.next` watches the pointer's address, and `reverse-continue` runs backwards until the value changes. It stopped in `set_name`, line 7, with `i = 23`: the loop writing byte 23 of a 16-byte array. "Old value" and "New value" are in reverse order of time: going backwards, the last byte written is undone.
3. `info record` shows the log: about 6,000 instructions between `set_name` and the crash.

This is the general method for corruption: crash, watch the corrupted location, run backwards to the write. Without recording, the forward version is a hardware watchpoint set before the corruption (DBG 03), which needs you to know where to stop in advance and to rerun the program.

```mermaid
flowchart LR
    A[Start recording before the suspect code] --> B[Run forward to the failure]
    B --> C[Inspect: which value is wrong?]
    C --> D["watch -l on that location"]
    D --> E[reverse-continue]
    E --> F{Stopped at a write}
    F -->|Write is the bug| G[Fix]
    F -->|Value came from elsewhere| C
```

---

## 3. What gdb's recorder costs, and what it cannot record

`loop.c` runs a known amount of work: 100,000 iterations of a 6-instruction loop.

/* loop.c: a known amount of work, to measure what recording costs; with an argument, also calls strlen */
#include <stdio.h>
#include <string.h>
__attribute__((noinline)) static long work(long n) { volatile long s = 0; for (long i = 0; i < n; i++) s += i; return s; }
int main(int argc, char **argv) {
    long r = work(100000);
    if (argc > 1) r += strlen(argv[1]);
    return (int)(r & 1);
}

#!/bin/bash
# limits.sh: what gdb's software recorder costs, and what it cannot record
t() { local s=$(date +%s.%N); "$@" > /tmp/lim.out 2>&1; echo "$(date +%s.%N) - $s" | bc; }
printf "native run:                         %6.3f s\n" $(t ./loop)
printf "under gdb, not recording:           %6.3f s\n" $(t gdb -q -batch -ex 'break work' -ex run -ex finish ./loop)
printf "under gdb, record full:             %6.3f s\n" $(t gdb -q -batch -ex 'break work' -ex run -ex 'set record full insn-number-max unlimited' -ex 'record full' -ex 'finish' -ex 'info record' ./loop)
grep -E 'Log contains' /tmp/lim.out
echo "--- recording into glibc's strlen"
gdb -q -batch -ex 'break work' -ex 'run hello' -ex 'finish' -ex 'record full' -ex 'next' -ex 'next' -ex 'next' ./loop 2>&1 | grep -iE 'does not support|Process record' | head -3

```text
native run:                          0.003 s
under gdb, not recording:            0.130 s
under gdb, record full:             43.459 s
Log contains 600006 instructions.
--- recording into glibc's strlen
Process record does not support instruction bound.
Process record does not support instruction 0x62 at address 0x7ffff7d9bc46.
Process record: failed to record execution log.
```

- **Cost.** Recording 600,000 instructions took about 40 seconds: roughly 15,000 instructions a second, against billions natively. gdb single-steps the program and decodes every instruction to log what it changes. That is fine for the few thousand instructions between a corrupting write and a crash, and useless for a whole server.
- **Log size.** The default limit is 200,000 instructions (`set record full insn-number-max`); at the limit gdb either stops and asks or discards the oldest entries (`set record full stop-at-limit off`).
- **Unsupported instructions.** Recording into glibc's `strlen` failed: gdb first met the `bnd` prefix (left over from Intel MPX in glibc's branches), then an instruction starting with byte `0x62`, an EVEX-encoded (AVX-512) instruction that glibc chose at run time for this CPU. gdb's decoder does not know every instruction, and modern libc string functions use the newest ones. Workarounds: start recording after such calls, or make glibc pick older versions (the `glibc.cpu.hwcaps` tunable, from memory: check before quoting).
- **Scope.** One process; system calls are recorded only for their effects that gdb models; threads are poorly supported.

`record btrace` is the hardware alternative: Intel Processor Trace or Branch Trace Store records control flow at low cost, so `record function-call-history` and `record instruction-history` work, but it records no data, so reverse execution cannot show variables. This VM exposes no Processor Trace.

---

## 4. `rr`: record once, replay exactly, debug backwards

### 4.1 How it works

`rr` records a whole process tree at a cost usually below 2x for single-threaded work, and replays it deterministically under gdb with full reverse execution. It does not single-step. Its design (O'Callahan et al., "Engineering Record and Replay for Deployability", USENIX ATC 2017):

- **Assume the CPU is deterministic in user space.** Given the same memory and registers, the same instructions produce the same results. So only the inputs from outside need recording.
- **Record the outside.** System call results (data read, time, random bytes), signals, and non-deterministic instructions (`rdtsc`, `rdrand`, `cpuid`) are captured during recording and fed back during replay. Shared memory with other processes is not supported.
- **Run one thread at a time.** Threads are scheduled by `rr` on one core, so data races happen in a recorded order. This removes parallelism, which is the main extra cost for multi-threaded programs.
- **Count progress with a hardware counter.** A context switch or signal happens at some point in the instruction stream; to replay it at the same point, `rr` counts retired conditional branches (RCB) with the CPU's performance-monitoring unit, plus the register state. This is why `rr` needs a hardware counter that counts exactly.
- **Make system calls cheap.** An in-process library buffers common system calls so they do not need a ptrace stop each.

```mermaid
sequenceDiagram
    participant P as Program (one thread at a time)
    participant R as rr
    participant K as Kernel and PMU
    Note over P,K: Recording
    P->>K: system call read()
    K-->>R: result and data
    R->>R: write result to trace
    K-->>R: timer: switch thread after N branches (counter)
    R->>R: write "switch at RCB = N, registers"
    Note over P,K: Replay
    P->>R: system call read()
    R-->>P: result from trace (no real I/O)
    R->>K: program counter to interrupt at RCB = N
    R->>P: switch thread at the same point
```

### 4.2 Using it

```text
rr record ./prog args          # record; trace in ~/.local/share/rr/prog-N
rr record -h ./prog            # chaos mode: randomised scheduling, to provoke rare interleavings
rr replay                      # gdb on the latest trace; the program runs from the trace
(rr) continue                  # to the crash
(rr) watch -l some->field
(rr) reverse-continue          # back to the write, as in section 2, at full speed
(rr) when                      # the event number, to come back to this moment
rr replay -g EVENT             # start the debugger at an event
rr pack                        # make a trace portable, to debug on another machine
```

The typical uses: record a test in a loop until it fails, keep the failing trace and debug it as often as needed, always replaying exactly the same run; and attach the trace to the bug report.

**Chaos mode** (`-h`) addresses the cost of running one thread at a time: a normal `rr` schedule hides some interleavings. Chaos mode gives threads random priorities and random timeslices, so rare orderings happen more often. O'Callahan has reported it reproducing intermittent Firefox failures, and a MongoDB engineer's experiment over 18 intermittent test failures found that chaos mode raised reproduction rates in almost all cases.

### 4.3 Why it did not run here

#!/bin/bash
# rr.sh: why rr cannot run here
rr --version
echo "--- rr record"
rr record ./loop 2>&1 | head -2
echo "--- the PMU devices this VM exposes (a bare-metal x86 machine also lists 'cpu')"
ls /sys/bus/event_source/devices/
echo "--- perf asked for a hardware event"
perf stat -e branches -- ./loop 2>&1 | grep -E 'branches|not supported' | sed 's/^ *//'

```text
rr version 5.7.0
--- rr record
[FATAL ./src/PerfCounters_x86.h:125:compute_cpu_microarch()] Intel CPU type 0xa06d0 unknown
--- the PMU devices this VM exposes (a bare-metal x86 machine also lists 'cpu')
breakpoint
msr
software
tracepoint
uprobe
--- perf asked for a hardware event
<not supported>      branches
```

`rr` stopped at start: it did not recognise the CPU model, and it needs the model to choose the right counter. Even a newer `rr` that knew the model would fail here, because the VM exposes no hardware performance counters at all: there is no `cpu` PMU device, and `perf` reports the `branches` event as not supported. Requirements, as the `rr` documentation and paper describe them (check before quoting):

- Linux on x86-64 (Intel, recent AMD with a workaround) or AArch64 on recent cores; not the ARM cores whose load-linked/store-conditional atomics make replay non-deterministic;
- a performance counter for retired conditional branches, passed through if virtualised (KVM and VMware can, with settings);
- `kernel.perf_event_paranoid` at 1 or lower, or the right capability.

Cloud VMs often lack the counter; bare metal or a VM with PMU passthrough is what to ask for.

---

## 5. Bugs that change under the debugger

/* layout.c: where things are, and what the environment says, for this run */
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    int local; char *heap = malloc(16);
    printf("stack %p  heap %p  main %p\n", (void *)&local, (void *)heap, (void *)main);
    printf("LINES=%s COLUMNS=%s\n", getenv("LINES") ? getenv("LINES") : "(unset)", getenv("COLUMNS") ? getenv("COLUMNS") : "(unset)");
    return 0;
}

/* hashorder.c: output order depends on object addresses, so on address-space layout randomisation */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    const char *names[] = { "alpha", "beta", "gamma", "delta" };
    const char *bucket[8] = { 0 };
    for (int i = 0; i < 4; i++) {
        void *obj = malloc(4096 * (i + 1));                     /* the object's address is its key */
        unsigned h = ((uintptr_t)obj >> 12) % 8;
        while (bucket[h]) h = (h + 1) % 8;                      /* linear probing */
        bucket[h] = names[i];
    }
    for (int h = 0; h < 8; h++) if (bucket[h]) printf("%s ", bucket[h]);
    printf("\n");
    return 0;
}

/* uninit.c: a counter that is never initialised; its starting value is whatever the stack held */
#include <stdio.h>
__attribute__((noinline)) static void busy(void) { volatile int junk[8]; for (int i = 0; i < 8; i++) junk[i] = 1000 + i; }
__attribute__((noinline)) static int count_positive(const int *v, int n) {
    int count;                                                   /* bug: should be = 0 */
    for (int i = 0; i < n; i++) if (v[i] > 0) count++;
    return count;
}
int main(void) {
    int v[] = { 3, -1, 4, -1, 5 };
    busy();
    printf("positives: %d\n", count_positive(v, 5));
    return 0;
}

#!/bin/bash
# vanish.sh: three reasons a bug looks different under a debugger, or at another optimisation level
gcc -g -O0 -o layout layout.c; gcc -O2 -o hashorder hashorder.c
echo "--- layout: two normal runs, then one under gdb"
./layout | head -1; ./layout | head -1
gdb -q -batch -ex run ./layout 2>&1 | grep -E '^stack|^LINES'
echo "--- hashorder: 6 normal runs, then 3 with randomisation off (setarch -R), counted"
for i in 1 2 3 4 5 6; do ./hashorder; done | sort | uniq -c
for i in 1 2 3; do setarch -R ./hashorder; done | sort | uniq -c
echo "--- uninit: the same source at three optimisation levels"
for o in 0 1 2; do gcc -O$o -w -o uninit_O$o uninit.c; echo "-O$o: $(./uninit_O$o)"; done
echo "--- what finds it instead: the compiler warning, and Valgrind"
gcc -O2 -Wall -c -o /dev/null uninit.c 2>&1 | grep -E 'uninitialized' | sed 's/^uninit.c://'
gcc -g -O0 -w -o uninit_g uninit.c && valgrind -q --track-origins=yes ./uninit_g 2>&1 | grep -E 'depends on|created by|at 0x.*count_positive|by 0x.*main' | sed 's/==[0-9]*==/==PID==/' | head -4

```text
--- layout: two normal runs, then one under gdb
stack 0x7ffdde3b1b9c  heap 0x5606278b62a0  main 0x56062421a1a9
stack 0x7ffe4630715c  heap 0x5565e7fcd2a0  main 0x5565e7c171a9
stack 0x7fffffff980c  heap 0x5555555592a0  main 0x5555555551a9
LINES=24 COLUMNS=80
--- hashorder: 6 normal runs, then 3 with randomisation off (setarch -R), counted
      1 alpha beta gamma delta
      1 beta gamma delta alpha
      2 delta alpha beta gamma
      2 gamma delta alpha beta
      3 alpha beta gamma delta
--- uninit: the same source at three optimisation levels
-O0: positives: 549164291
-O1: positives: 3
-O2: positives: 3
--- what finds it instead: the compiler warning, and Valgrind
6:52: warning: ‘count’ may be used uninitialized [-Wmaybe-uninitialized]
==PID== Conditional jump or move depends on uninitialised value(s)
==PID==    by 0x109270: main (uninit.c:12)
==PID==  Uninitialised value was created by a stack allocation
==PID==    at 0x1091C0: count_positive (uninit.c:4)
```

Three different reasons:

1. **Address-space layout.** Normal runs put the stack, heap and code at random addresses (ASLR). Under gdb they are fixed (`0x7fffffff...`, `0x555555...`) because gdb turns randomisation off by default (`set disable-randomization on`). gdb also sets `LINES` and `COLUMNS`, and runs the program by its full path, so the environment and argument strings on the stack differ and the stack starts at a different address.
2. **Code that depends on addresses.** `hashorder` uses object addresses as hash keys, so its output order changed from run to run, and was the same every time with randomisation off (`setarch -R`). A bug that depends on such an order (iteration over a pointer-keyed map, a comparison of pointers to different objects, an uninitialised pointer) can appear only outside gdb, or only inside it. To reproduce, turn randomisation off outside (`setarch -R`) or on inside (`set disable-randomization off`), and make the environment identical (`env -i`, the same path).
3. **Uninitialised memory.** `count` is never set. At `-O0` it started with whatever was on the stack and gave a nonsense number; at `-O1` and `-O2` it happened to start at 0 and the answer was right. The value depends on what ran before, on the optimisation level and on the debugger. Find it with the tools that do not depend on luck: `-Wall` warned, and Valgrind (or MemorySanitizer) reported the uninitialised value and where it was created (DBG 05).

The fourth reason is **timing**: a breakpoint, a single step or even a log line changes thread interleavings (DBG 06). Its remedies are the same as for races: sanitizers, recording, and widening the window on purpose.

---

## 6. "Only at `-O2`": undefined behaviour or a compiler bug?

### 6.1 Find the pass, then ask why

/* overflow.c: "works at -O0, wrong at -O2": a check that relies on signed overflow */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
__attribute__((noinline)) static int will_overflow(int x) { return x + 1 < x; }   /* UB when x == INT_MAX */
int main(int argc, char **argv) {
    int x = argc > 1 ? atoi(argv[1]) : INT_MAX;
    printf("will_overflow(%d) = %d\n", x, will_overflow(x));
    return 0;
}

`clang` and other compilers number their optimisation passes, and `-mllvm -opt-bisect-limit=N` runs only the first N of those that may be skipped. Binary search over N finds the first pass that changes the output.

#!/bin/bash
# optbisect.sh: which optimisation pass changes the answer? Binary search with clang's -opt-bisect-limit
good=$(clang -O0 -o ov overflow.c && ./ov 2147483647)
echo "reference (-O0):     $good"
echo "full -O2:            $(clang -O2 -o ov overflow.c && ./ov 2147483647)"
n=$(clang -O2 -mllvm -opt-bisect-limit=-1 -c -o /dev/null overflow.c 2>&1 | grep -c '^BISECT')
echo "passes that may be skipped: $n"
lo=0; hi=$n; steps=0                       # invariant: limit lo gives the -O0 answer, limit hi does not
while [ $((hi - lo)) -gt 1 ]; do
  mid=$(((lo + hi) / 2)); steps=$((steps + 1))
  out=$(clang -O2 -mllvm -opt-bisect-limit=$mid -o ov overflow.c 2>/dev/null && ./ov 2147483647)
  if [ "$out" = "$good" ]; then lo=$mid; else hi=$mid; fi
done
echo "first pass that changes the output, found in $steps builds:"
clang -O2 -mllvm -opt-bisect-limit=$hi -c -o /dev/null overflow.c 2>&1 | grep "($hi)"
echo "--- is it the compiler's fault? UBSan, and -fwrapv (defined wrap-around)"
clang -O0 -g -fsanitize=undefined -o ov_ub overflow.c && ./ov_ub 2147483647 2>&1 | sed 's/^overflow.c://'
echo "clang -O2 -fwrapv: $(clang -O2 -fwrapv -o ov overflow.c && ./ov 2147483647)"
echo "gcc -O0 (folds it even here): $(gcc -O0 -o ov overflow.c && ./ov 2147483647)"

```text
reference (-O0):     will_overflow(2147483647) = 1
full -O2:            will_overflow(2147483647) = 0
passes that may be skipped: 235
first pass that changes the output, found in 8 builds:
BISECT: running pass (16) EarlyCSEPass on will_overflow
--- is it the compiler's fault? UBSan, and -fwrapv (defined wrap-around)
5:70: runtime error: signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'
SUMMARY: UndefinedBehaviorSanitizer: undefined-behavior overflow.c:5:70
will_overflow(2147483647) = 1
clang -O2 -fwrapv: will_overflow(2147483647) = 1
gcc -O0 (folds it even here): will_overflow(2147483647) = 0
```

- **The search** took 8 builds to find, among 235 skippable passes, that `EarlyCSEPass` on `will_overflow` changes the answer. It simplified `x + 1 < x` to false.
- **That is allowed.** UBSan reports signed integer overflow at exactly that expression: for `x == INT_MAX` the program has undefined behaviour, so any answer is correct. With `-fwrapv` (overflow defined to wrap) the answer is 1 again. gcc folded the comparison even at `-O0`, so "it works at `-O0`" depended on the compiler too.

The pass found by bisection tells you *which transformation* exposes the difference; it does not say who is wrong. In practice the answer is almost always your code.

### 6.2 Proving a compiler bug

Before you report one:

1. **Rule out undefined behaviour.** Build with `-fsanitize=undefined,address` and run; also `-fsanitize=memory` (clang) or Valgrind for uninitialised reads; read warnings at `-Wall -Wextra`. Try `-fwrapv`, `-fno-strict-aliasing` and `-fno-delete-null-pointer-checks`: if one of them "fixes" it, the code relies on behaviour the language does not define.
2. **Compare.** Another compiler, another version (Compiler Explorer runs many), other optimisation levels.
3. **Find the pass.** `-opt-bisect-limit` for LLVM; for gcc, disable `-f` options one by one from the list `gcc -O2 -Q --help=optimizers` prints (from memory: check before quoting).
4. **Reduce** the program to a few lines that still show the difference *and* are free of undefined behaviour (section 7).
5. **Report** the reduced program, the exact compiler version and flags, expected and actual output.

---

## 7. Reducing a program with `cvise`

`cvise` (a successor to `creduce`) repeatedly deletes and simplifies parts of a file, keeping each change only if an *interestingness test* still succeeds. The test is a script you write; everything depends on it.

`stats.c` is a 33-line module with the same overflow buried inside:

/* stats.c: a "statistics module" whose result differs between -O0 and -O2; cvise reduces it */
#include <limits.h>
#include <stdio.h>
#include <string.h>
struct stats { long sum; int count; int min; int max; char label[16]; };
static void stats_init(struct stats *s, const char *label) {
    memset(s, 0, sizeof *s); s->min = INT_MAX; s->max = INT_MIN;
    strncpy(s->label, label, sizeof s->label - 1);
}
static int safe_increment(int v) {
    if (v + 1 < v) return v;                 /* "saturate" on overflow */
    return v + 1;
}
static void stats_add(struct stats *s, int v) {
    s->sum += v; s->count = safe_increment(s->count);
    if (v < s->min) s->min = v;
    if (v > s->max) s->max = v;
}
static double stats_mean(const struct stats *s) { return s->count ? (double)s->sum / s->count : 0.0; }
static void stats_print(const struct stats *s) {
    printf("%s: n=%d min=%d max=%d mean=%.2f\n", s->label, s->count, s->min, s->max, stats_mean(s));
}
static int parse_int(const char *p) { int v = 0, neg = 0; if (*p == '-') { neg = 1; p++; } while (*p >= '0' && *p <= '9') v = v * 10 + (*p++ - '0'); return neg ? -v : v; }
int main(void) {
    const char *input[] = { "12", "-7", "40", "3", "19" };
    struct stats s; stats_init(&s, "latency");
    for (unsigned i = 0; i < sizeof input / sizeof input[0]; i++) stats_add(&s, parse_int(input[i]));
    stats_print(&s);
    struct stats big; stats_init(&big, "saturated");
    big.count = INT_MAX; big.count = safe_increment(big.count);
    printf("%s: count after increment at INT_MAX = %d\n", big.label, big.count);
    return 0;
}

#!/bin/bash
# reduce.sh: shrink stats.c to the smallest program that still differs between -O0 and -O2
# usage: ./reduce.sh interesting.sh   or   ./reduce.sh interesting2.sh
T=${1:-interesting.sh}
rm -rf /tmp/reduce && mkdir /tmp/reduce && cp stats.c $T /tmp/reduce/ && cd /tmp/reduce
echo "test: $T"; echo "before: $(wc -l < stats.c) lines, $(wc -c < stats.c) bytes"
s=$(date +%s); cvise --n 2 --timeout 20 ./$T stats.c > cvise.log 2>&1; e=$(date +%s)
echo "after:  $(wc -l < stats.c) lines, $(wc -c < stats.c) bytes, in $((e - s)) s"
echo "--- the reduced program"
cat stats.c
echo "--- and its two outputs"
clang -O0 -w -o o0 stats.c && echo "-O0: $(./o0)"; clang -O2 -w -o o2 stats.c && echo "-O2: $(./o2)"

### 7.1 A naive test

#!/bin/bash
# interesting.sh: the test cvise keeps true: it compiles, runs, and -O0 and -O2 print different things
clang -O0 -w -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
a=$(timeout 2 ./o0) || exit 1; b=$(timeout 2 ./o2) || exit 1
[ -n "$a" ] && [ "$a" != "$b" ]

```text
test: interesting.sh
before: 33 lines, 1591 bytes
after:  2 lines, 89 bytes, in 82 s
--- the reduced program
#include <stdio.h>
int main() { printf("%s: count after increment at INT_MAX = %d\n"); }
--- and its two outputs
-O0: Ac?U??: count after increment at INT_MAX = 1441151608
-O2: A?os??: count after increment at INT_MAX = 1936690184
```

The reducer kept the test true and removed everything else, including the bug: the result calls `printf` with a format and no arguments, which prints whatever is in the registers, and different garbage at each level. It is a different bug, invented by the reducer.

### 7.2 A guarded test

#!/bin/bash
# interesting2.sh: the same test, guarded: no warnings, the same output on two -O0 runs, and the -O0
# build clean under UBSan except for one signed-overflow report
clang -O0 -Wall -Wextra -Werror -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
a=$(timeout 2 ./o0) || exit 1; a2=$(timeout 2 ./o0); b=$(timeout 2 ./o2) || exit 1
[ -n "$a" ] && [ "$a" = "$a2" ] && [ "$a" != "$b" ] || exit 1
clang -O0 -w -fsanitize=undefined,address -o ou stats.c 2>/dev/null || exit 1
r=$(timeout 5 ./ou 2>&1 >/dev/null)
[ "$(echo "$r" | grep -c 'runtime error')" = 1 ] && echo "$r" | grep -q 'signed integer overflow' && ! echo "$r" | grep -q AddressSanitizer

```text
test: interesting2.sh
before: 33 lines, 1591 bytes
after:  28 lines, 682 bytes, in 405 s
--- the reduced program
#include <limits.h>
#include <stdio.h>
struct stats {
  int count;
  int min;
  int max;
  char label[16];
};
int stats_add_s_2, main___trans_tmp_6, main___trans_tmp_5, main_big_1;
double stats_print___trans_tmp_3;
void stats_print(struct stats *s) {
  printf("%s: n=%d min=%d max=%d mean=%.2f\n", s->label, s->count, s->min,
         s->max, stats_print___trans_tmp_3);
}
int main() {
  int __trans_tmp_2;
  char input_0;
  struct stats s;
  for (unsigned i = 0; i / sizeof input_0; i++) {
    __trans_tmp_2 = main___trans_tmp_5;
    int v = __trans_tmp_2;
    stats_add_s_2 = v;
  }
  stats_print(&s);
  main_big_1 = INT_MAX;
  int v = main_big_1;
  main___trans_tmp_6 = v + 1;
}
--- and its two outputs
-O0: : n=0 min=0 max=0 mean=0.00
-O2: ???`??: n=1622538936 min=940309976 max=0 mean=0.00
```

Warnings as errors stopped the `printf` trick, and the sanitizers had to see exactly one signed overflow. The reducer found another loophole: it printed a struct that is never initialised (`s`), which is undefined behaviour that neither UBSan nor AddressSanitizer reports, and which happened to be zero at `-O0`.

### 7.3 A test that also rejects uninitialised reads

#!/bin/bash
# interesting3.sh: the guarded test: no warnings, the same output on two -O0 runs, and the -O0
# build clean under UBSan except for one signed-overflow report, and clean under MemorySanitizer
clang -O0 -Wall -Wextra -Werror -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
a=$(timeout 2 ./o0) || exit 1; a2=$(timeout 2 ./o0); b=$(timeout 2 ./o2) || exit 1
[ -n "$a" ] && [ "$a" = "$a2" ] && [ "$a" != "$b" ] || exit 1
clang -O0 -w -fsanitize=undefined,address -o ou stats.c 2>/dev/null || exit 1
r=$(timeout 5 ./ou 2>&1 >/dev/null)
[ "$(echo "$r" | grep -c 'runtime error')" = 1 ] && echo "$r" | grep -q 'signed integer overflow' && ! echo "$r" | grep -q AddressSanitizer || exit 1
clang -O0 -w -fsanitize=memory -o om stats.c 2>/dev/null || exit 1
timeout 5 ./om > /dev/null 2>&1

```text
test: interesting3.sh
before: 33 lines, 1591 bytes
after:  23 lines, 538 bytes, in 589 s
--- the reduced program
#include <limits.h>
#include <stdio.h>
#include <string.h>
struct stats {
  long sum;
  int max;
  char label[16];
};
int main___trans_tmp_6, main_big_1 = INT_MAX;
void stats_init(struct stats *s, char *label) { strncpy(s->label, label, 1); }
int main() {
  char *input;
  char input_0;
  struct stats s;
  stats_init(&s, "");
  for (unsigned i = 0; i < sizeof input / sizeof &input_0; i++) {
    int neg = neg, v = v;
  }
  struct stats big;
  int v = main_big_1;
  main___trans_tmp_6 = v + 1;
  printf(big.label, main___trans_tmp_6);
}
--- and its two outputs
-O0: ?
-O2: ??
```

MemorySanitizer closed the uninitialised struct, so the reducer found a third route: it passed an uninitialised array as the *format string* of `printf`, and added `int neg = neg` and `int v = v`, self-initialisations that silence warnings. MSan does not instrument the inside of glibc's `printf`, so the read went unseen. Ten minutes of reduction produced a third invented bug.

### 7.4 A test that requires the same symptom

#!/bin/bash
# interesting4.sh: require the same symptom, not just "a difference": -O0 prints the saturated
# value, -O2 the wrapped one; plus no warnings and exactly one UBSan report, a signed overflow
clang -O0 -Wall -Wextra -Werror -o o0 stats.c 2>/dev/null && clang -O2 -w -o o2 stats.c 2>/dev/null || exit 1
timeout 2 ./o0 | grep -q '= 2147483647$' || exit 1
timeout 2 ./o2 | grep -q '= -2147483648$' || exit 1
clang -O0 -w -fsanitize=undefined -o ou stats.c 2>/dev/null || exit 1
r=$(timeout 5 ./ou 2>&1 >/dev/null)
[ "$(echo "$r" | grep -c 'runtime error')" = 1 ] && echo "$r" | grep -q 'signed integer overflow'

```text
test: interesting4.sh
before: 33 lines, 1591 bytes
after:  17 lines, 342 bytes, in 297 s
--- the reduced program
#include <limits.h>
#include <stdio.h>
struct {
  int max;
  char label[];
} main_big;
int main_big_1 = INT_MAX;
int safe_increment(int v) {
  if (v + 1 < v)
    return v;
  return v + 1;
}
int main() {
  main_big_1 = safe_increment(main_big_1);
  printf("%s: count after increment at INT_MAX = %d\n", main_big.label,
         main_big_1);
}
--- and its two outputs
-O0: : count after increment at INT_MAX = 2147483647
-O2: : count after increment at INT_MAX = -2147483648
```

This time the test asks for the *specific* failure, the saturated value at `-O0` and the wrapped value at `-O2`, not just any difference. The reducer kept exactly the bug: `safe_increment` with its `v + 1 < v` check, and UBSan's single report shows it is undefined behaviour in the program, not a compiler bug.

The lesson is the one compiler developers learned with Csmith and C-Reduce: a reducer is an optimiser for your test, and it exploits every hole. Three tests that only said "the outputs differ" produced three different invented bugs, each sneaking past one more check. What worked was matching the symptom itself. For a crash, that means matching the stack or the assertion text; for a suspected compiler bug, matching the wrong value *and* rejecting every kind of undefined behaviour you can detect (warnings, UBSan, ASan, MSan or Valgrind, sometimes a reference interpreter). Read the result either way.

---

## 8. Finding and minimising inputs with a fuzzer

`record_fuzz.c` parses a record (`'K' 'V' len payload`) into a 16-byte buffer. The length check compares with the input size, not the buffer size.

/* record_fuzz.c: a record parser and its libFuzzer entry point. Record: 'K' 'V' len payload[len] */
#include <stddef.h>
#include <stdint.h>
#include <string.h>
static int parse_record(const uint8_t *d, size_t n, char *out) {
    if (n < 3 || d[0] != 'K' || d[1] != 'V') return -1;
    size_t len = d[2];
    if (len > n - 3) return -1;            /* checks the input is long enough ... */
    memcpy(out, d + 3, len);               /* ... but not that out is: 16 bytes */
    out[len] = 0;
    return (int)len;
}
volatile char sink;
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    char value[16];
    if (parse_record(data, size, value) > 0) sink = value[0];     /* use the result, or the compiler drops it */
    return 0;
}

#!/bin/bash
# fuzz.sh: let libFuzzer find the crash, then minimise the crashing input
clang -g -O1 -fsanitize=fuzzer,address -o record_fuzz record_fuzz.c
D=$(pwd); rm -rf /tmp/fz && mkdir -p /tmp/fz/corpus && cd /tmp/fz
echo "--- fuzzing (stops at the first crash)"
s=$(date +%s.%N); $D/record_fuzz -seed=1 -max_total_time=120 -print_final_stats=1 corpus > run.log 2>&1; e=$(date +%s.%N)
grep -m1 'ERROR: AddressSanitizer' run.log | sed -E 's/ on address.*//'
grep -m1 -A3 'WRITE of size' run.log | sed -E "s/ 0x[0-9a-f]+ in / in /; s#$D/##; s/ \(BuildId: [0-9a-f]+\)//; s/ at 0x[0-9a-f]+//"
printf "time to crash: %.1f s, inputs tried: %s\n" $(echo "$e - $s" | bc) "$(grep -oE 'stat::number_of_executed_units: [0-9]+' run.log | awk '{print $2}')"
c=$(ls crash-* | head -1); echo "crashing input ($(stat -c%s $c) bytes):"; od -An -c $c | head -3
echo "--- minimise it"
$D/record_fuzz -minimize_crash=1 -runs=20000 -seed=1 -exact_artifact_path=min $c > min.log 2>&1
echo "minimal input ($(stat -c%s min) bytes):"; od -An -c min

```text
--- fuzzing (stops at the first crash)
==17734==ERROR: AddressSanitizer: stack-buffer-overflow
WRITE of size 86 thread T0
    #0 in __asan_memcpy (record_fuzz+0xfed17)
    #1 in parse_record record_fuzz.c:9:5
    #2 in LLVMFuzzerTestOneInput record_fuzz.c:16:9
time to crash: 0.1 s, inputs tried: 20589
crashing input (106 bytes):
   K   V   V   V   V   V  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0
  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0  \0
*
--- minimise it
minimal input (19 bytes):
   K   V 020  \0  \0 377 377 377 377 377 377 377   K 377 377 377
   K 377   K
```

- **libFuzzer** generates inputs guided by code coverage and by the values compared in the code (which helps it get past checks such as the `'K'` and `'V'` bytes), so it reached the overflow in a fraction of a second. AddressSanitizer turned the overflow into a crash with a stack.
- **The first crashing input** was 106 bytes with a large length. **`-minimize_crash=1`** kept removing and simplifying bytes while the crash stayed: 19 bytes with length `020` (octal, 16) and 16 payload bytes. The minimal case shows the exact boundary: a 16-byte payload fits, and `out[len] = 0` writes the 17th byte. The fix is `len >= sizeof value`, not just a larger buffer.
- **A first version of this fuzz target found nothing** in two minutes and 200 million runs: the result of `parse_record` was unused, so the compiler deleted the call and the coverage counter stayed at 1. A fuzz target must use what it computes, and a coverage count that never grows is the sign.

The same approach works on a customer's 2 MB input: `-minimize_crash` (libFuzzer), `afl-tmin` (AFL++), or `cvise` with a test that runs the program on the input. C 11 covers writing fuzz targets and running them in CI.

---

## 9. Regressions: let `git bisect` do the search

#!/bin/bash
# bisect.sh: a repository of 40 commits, one of which breaks a test; git bisect run finds it
rm -rf /tmp/bisect && mkdir /tmp/bisect && cd /tmp/bisect && git init -q && git config user.email lab@example.com && git config user.name lab
for i in $(seq 1 40); do
  if [ $i -lt 27 ]; then op='a + b'; else op='a + b - (a > 100)'; fi      # commit 27 adds a "small fix"
  printf 'int add(int a, int b) { return %s; }\n/* revision %d */\n' "$op" $i > add.c
  git add add.c && git commit -q -m "revision $i"
done
cat > ../bisect-test.sh <<'T'
#!/bin/bash
# exit 0: good, 1: bad, 125: cannot test this revision (skip)
printf '#include <stdio.h>\nint add(int, int);\nint main(void) { return add(200, 1) != 201; }\n' > t.c
gcc -o t t.c add.c 2>/dev/null || exit 125
./t
T
chmod +x ../bisect-test.sh            # outside the repository, so checking out old revisions does not remove it
git bisect start HEAD HEAD~39 > /dev/null
git bisect run ../bisect-test.sh > ../run.log 2>&1
grep -E 'is the first bad commit' ../run.log | sed -E 's/[0-9a-f]{40}/<sha>/'
git log -1 --format='%s' refs/bisect/bad
echo "test runs: $(grep -c '^running' ../run.log), for 40 commits"
git bisect reset > /dev/null 2>&1

```text
<sha> is the first bad commit
revision 27
test runs: 5, for 40 commits
```

`git bisect run` checks out the middle commit, runs the test, and halves the range on the result: 40 commits needed 5 test runs (log2 of 40, rounded up, is 6; one was saved by the order). The test script's exit codes carry the protocol: 0 good, 1 to 127 bad, 125 "cannot test this revision" (it did not build), which `bisect` skips. Practical points:

- Keep the test script outside the repository, as here, or old checkouts will not have it.
- Make the test fast and specific to *this* failure; an unrelated failure in old revisions misleads the search.
- For an intermittent failure, make the test run the case many times and fail on any failure, or bisection lands on a random commit.
- Bisection works on anything ordered: compiler versions, dependency versions, configuration options, even lines of a config file.

---

## 10. Intermittent failures in CI

```mermaid
flowchart TD
    A[Test fails sometimes] --> B[Collect: logs, seeds, machine, load, timing of every failure]
    B --> C{Fails locally when repeated?}
    C -->|Yes| D[Measure the rate: N runs]
    C -->|No| E[Match CI: CPU count, load, container, ordering, parallel tests]
    E --> D
    D --> F{Kind}
    F -->|Race or ordering| G[TSan; rr chaos mode; widen the window]
    F -->|Timing or timeout| H[Fake clocks; remove sleeps; fault-inject latency]
    F -->|Test order or shared state| I[Run alone and shuffled; bisect the test list]
    F -->|Environment| J[Diff environment, locale, time zone, files, network]
    G --> K[Fix, then show the rate is 0 over enough runs]
    H --> K
    I --> K
    J --> K
```

The rules that matter most:

- **Measure the rate before and after.** "It passed after the fix" means nothing for a 1 % failure. With a failure rate p, n runs with no failure leave a (1 - p)^n chance the bug is still there: for p = 1 %, 300 clean runs still leave about 5 %.
- **Keep everything about each failure**: seed, test order, machine, logs, a core, and an `rr` trace if the runner supports it. Record the run that failed instead of trying to reproduce it later.
- **Separate test bugs from product bugs.** Sleeps used as synchronisation, shared temporary files, fixed ports, the wall clock and test order dependencies are test bugs; the fix is in the test.
- **Quarantine with a deadline**, not forever: a flaky test that is skipped hides the product bug it might be revealing.

---

## 11. Common mistakes

- **Debugging the crash site instead of the cause.** For corruption, watch the victim and go backwards.
- **Recording too much with gdb's recorder.** It runs about 15,000 instructions a second; start recording close to the failure.
- **Expecting `rr` on any machine.** Cloud VMs often lack the counter it needs; check `perf stat -e branches` first.
- **Turning off optimisation to "fix" a bug.** The undefined behaviour stays and returns with the next compiler.
- **Calling it a compiler bug before running the sanitizers and `-fwrapv`.**
- **Trusting a reducer's output without reading it**, or testing only for "some difference": it invented three different bugs in section 7.
- **A fuzz target that discards its result**, so the compiler deletes the code under test.
- **Bisecting with a flaky test**, or with the test inside the repository.
- **Declaring a flaky test fixed after a few green runs.**
- **Debugging under gdb with randomisation off when the bug needs it on**, or the reverse.

---

## 12. Interview questions

**Q1. A crash is in code that is clearly correct; the data is corrupt. How do you find the culprit?**
Find the corrupt location, then watch it: forward with a hardware watchpoint set before the corruption, or backwards with reverse execution (`watch -l`, `reverse-continue` in `rr` or gdb's process record), which stops at the write. In the lab it stopped in the unbounded copy at byte 23 of a 16-byte array.

**Q2. How does reverse debugging work in gdb without `rr`?**
`record full` single-steps the program and logs the registers and memory each instruction changes; reverse commands undo instructions from the log. It needs no hardware support but runs about 15,000 instructions a second here, has a 200,000-instruction default limit, and cannot record some instructions (an AVX-512 `strlen` failed).

**Q3. How does `rr` work?**
It records the non-deterministic inputs (system call results, signals, `rdtsc` and similar) and relies on the CPU being deterministic otherwise. It runs one thread at a time so the interleaving is recorded, and uses a hardware counter of retired conditional branches to deliver signals and context switches at the same point on replay. Replay runs under gdb with reverse execution.

**Q4. What does `rr` cost and where can't it run?**
Usually under 2x for single-threaded work, more for parallel programs because it serialises threads. It needs an exact branch counter (no counter in many VMs; it failed on this one), an x86-64 or recent AArch64 CPU, and it cannot record shared memory with unrecorded processes.

**Q5. What is `rr`'s chaos mode?**
Randomised thread priorities and timeslices during recording, to provoke rare interleavings that `rr`'s normal one-thread-at-a-time schedule would hide; combined with recording, the failing run is kept and replayable.

**Q6. It works under gdb but crashes outside. Why?**
gdb disables ASLR, sets `LINES` and `COLUMNS`, runs with the full path, and changes timing. So addresses, the stack layout and uninitialised values differ. Reproduce by aligning them (`set disable-randomization off`, `env -i`, `setarch -R`) or use a core dump, and run sanitizers.

**Q7. It works at `-O0` and fails at `-O2`. What do you suspect first?**
Undefined behaviour: signed overflow, strict aliasing, uninitialised variables, out-of-bounds access, data races. Sanitizers, `-Wall`, then `-fwrapv`, `-fno-strict-aliasing` as experiments. In the lab `x + 1 < x` was folded to false.

**Q8. How do you find which optimisation causes the difference?**
For LLVM, binary search with `-mllvm -opt-bisect-limit=N` (8 builds over 235 passes in the lab found `EarlyCSE`). For gcc, compare levels and disable individual `-f` options. The pass shows what transformation exposes it, not who is wrong.

**Q9. How do you prove a compiler bug?**
Show the program is free of undefined behaviour (sanitizers, warnings, ideally a reference interpreter), reproduce on several versions, reduce it to a minimal UB-free program, find the pass, and report with exact versions and flags.

**Q10. What is `cvise`, and what goes wrong with it?**
A test-case reducer that keeps any simplification for which an interestingness script still succeeds. The script decides everything; with scripts that only checked "the outputs differ" it reduced the lab's program to a different undefined-behaviour bug three times. What worked was matching the symptom itself, plus warnings and sanitizers.

**Q11. How do you minimise a crashing input?**
libFuzzer `-minimize_crash=1`, AFL++'s `afl-tmin`, or delta debugging (`cvise` with a test that runs the program on the input). In the lab, 106 bytes became 19, which showed the off-by-one exactly.

**Q12. How does a coverage-guided fuzzer find bugs, and how do you make one effective?**
It mutates inputs and keeps those that reach new code, using comparison values as hints; combine it with ASan and UBSan so bugs crash. Make the target fast, deterministic, and make it use its results; seed it with real inputs; run it in CI.

**Q13. How does `git bisect run` work?**
Binary search between a good and a bad commit: the script's exit status says good (0), bad (1 to 127, except 125) or skip (125). 40 commits took 5 runs here. Keep the script outside the repository.

**Q14. How do you bisect an intermittent failure?**
Make the test repeat the case enough times to detect it reliably at the known rate, and fail on any failure; otherwise bisection follows noise.

**Q15. A test fails 1 % of the time. You changed something and it passed 50 times. Is it fixed?**
No: with a 1 % rate, 50 clean runs happen about 60 % of the time anyway. You need hundreds of runs for confidence, or a change that makes the old code fail reliably and the new code never.

**Q16. Name common causes of flaky tests.**
Races, sleeps used as synchronisation, timeouts too tight for loaded CI, test order and shared state, fixed ports and temporary paths, wall clock and time zones, uninitialised memory, address-dependent ordering, network dependencies.

**Q17. What is a heisenbug?**
A bug whose behaviour changes when you try to observe it, because observation changes timing, layout or environment; recording the failing execution (`rr`) removes the problem of observation.

**Q18. Why can uninitialised variables give the right answer?**
The value is whatever the register or stack slot held; with some code layouts that is 0. In the lab the counter was right at `-O1` and `-O2` and wrong at `-O0`. Warnings, Valgrind and MSan find it regardless.

**Q19. What does `record btrace` give compared with `record full`?**
Hardware branch tracing (Intel PT or BTS): cheap enough for real programs, with function-call and instruction history, but no data, so variables cannot be shown in reverse.

**Q20. What would you put in place so the next hard bug is easier?**
Core dumps with build IDs and a symbol server (DBG 04), sanitizer and fuzzing jobs in CI, `rr` on CI machines with counters for flaky tests, reproducible builds, logs with request IDs, and runbooks that say "capture before restart".

---

## 13. Scenarios and where to practise

All programs and scripts are in [`labs/hard_bugs/`](labs/hard_bugs/README.md).

**S1. "A pointer in a long-lived struct becomes garbage hours into a run."**
*Where to practise:* `corrupt.c` with `reverse.gdb`.
*Approach:* identify the corrupted field; decode the garbage (it was ASCII here); ASan on a test run; hardware watchpoint on the field, or record (with `rr` on a machine with counters) and reverse-continue from the crash; fix the writer and add a bound check.

**S2. "The service crashes in production but never under the debugger."**
*Where to practise:* `layout.c`, `hashorder.c`, `uninit.c`.
*Approach:* core dumps from production; compare environment and ASLR; reproduce with randomisation on in gdb; `-Wall`, Valgrind, MSan; look for address-dependent ordering.

**S3. "The release build gives wrong results, the debug build is fine. The team blames the compiler."**
*Where to practise:* `overflow.c` with `optbisect.sh`.
*Approach:* UBSan and warnings; `-fwrapv` and similar as experiments; another compiler; pass bisection; only then reduce and report.

**S4. "We think we found a gcc bug; the file is 5,000 lines."**
*Where to practise:* `stats.c` with `reduce.sh` and the four interestingness tests.
*Approach:* write a test that matches the exact symptom and rejects undefined behaviour; reduce; read the result; confirm on several versions; report.

**S5. "A customer file crashes our parser; it is 2 MB and confidential."**
*Where to practise:* `record_fuzz.c` with `fuzz.sh`.
*Approach:* minimise the file locally; fix with a test from the minimised case; fuzz the parser in CI so the next one is found first.

**S6. "Performance tests started failing some time in the last 300 commits."**
*Where to practise:* `bisect.sh`.
*Approach:* a fast, specific, repeatable test with a threshold; `git bisect run`; skip unbuildable commits; confirm by reverting the found commit.

**S7. "One integration test fails about once a day in CI."**
*Where to practise:* DBG 06's `lazy.c` and `repeat.sh`, with this tutorial's section 10.
*Approach:* collect failures with all metadata; measure the rate; classify; TSan and `rr -h` where possible; fix; prove the rate is zero with enough runs.

---

## 14. Strong answers (outlines)

**S1.** (1) Which field; (2) decode it; (3) ASan; (4) watch or record and reverse; (5) bound.
**S2.** (1) Core; (2) environment and ASLR; (3) reproduce; (4) uninitialised and address-dependent code.
**S3.** (1) UB first; (2) flags as experiments; (3) other compilers; (4) bisect passes; (5) reduce and report.
**S4.** (1) Symptom-matching test without UB; (2) reduce; (3) read; (4) versions; (5) report.
**S5.** (1) Minimise; (2) regression test; (3) fuzz in CI.
**S6.** (1) Reliable test; (2) bisect run; (3) skips; (4) confirm by revert.
**S7.** (1) Collect; (2) rate; (3) classify; (4) tools; (5) prove by rate.

---

## 15. Cheat sheet

```text
GDB RECORD   break near the bug ; record full ; continue ; watch -l LOC ; reverse-continue
             reverse-step | reverse-next | reverse-finish ; info record ; record stop
             set record full insn-number-max N|unlimited ; ~15k insn/s ; some AVX-512 not recordable
             record btrace (Intel PT/BTS): control flow only ; record function-call-history
RR           rr record [-h chaos] PROG ; rr replay [-g EVENT] ; when ; reverse-* ; rr pack
             needs PMU branch counter (perf stat -e branches works?), perf_event_paranoid <= 1
DEBUGGER DIFF  gdb: ASLR off (set disable-randomization off), LINES/COLUMNS set, full path, timing
             outside: setarch -R PROG ; env -i
-O2 ONLY     -Wall -Wextra ; -fsanitize=undefined,address ; -fsanitize=memory | valgrind
             experiments: -fwrapv -fno-strict-aliasing -fno-delete-null-pointer-checks
             clang -O2 -mllvm -opt-bisect-limit=N (binary search N) ; gcc -O2 -Q --help=optimizers
CVISE        cvise ./test.sh file.c ; test: exit 0 = still interesting ; match the exact symptom ; reject UB
FUZZ         clang -g -O1 -fsanitize=fuzzer,address t.c ; ./a.out corpus/ ; -minimize_crash=1 -runs=N CRASH
             target must use its results ; cov not growing = code removed or unreachable
BISECT       git bisect start BAD GOOD ; git bisect run ../test.sh ; 0 good, 1-127 bad, 125 skip ; git bisect reset
FLAKY        rate before/after ; (1-p)^n chance of missing ; keep seed, order, machine, logs, trace
```

| Situation | First move |
|---|---|
| Corrupted data, crash elsewhere | Watch the location; reverse-continue |
| Fails outside the debugger only | Align ASLR and environment; core dump; sanitizers |
| Fails only optimised | UBSan, warnings, `-fwrapv`; then pass bisection |
| Huge failing input or program | libFuzzer minimise, `cvise` with a guarded test |
| Worked last month | `git bisect run` |
| Fails 1 % in CI | Rate, metadata, TSan, `rr -h` |

---

## 16. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **O'Callahan et al., "Engineering Record and Replay for Deployability" (USENIX ATC 2017) and the earlier "Lightweight User-Space Record and Replay" report**: user-space recording on stock hardware, one thread at a time, hardware counters to place asynchronous events, the ptrace context-switch bottleneck and the in-process system-call buffering, slowdowns under 2x on their workloads, the deterministic counter requirement and why the ARM port failed (load-linked/store-conditional).
- **The ACM Queue / CACM interview "To Catch a Failure"** with O'Callahan and Huey: the deterministic-CPU assumption and dependence on performance counters.
- **The `rr` usage wiki**: single-core execution, `rr replay`, event numbers and `-g`.
- **O'Callahan's blog posts on chaos mode (2016, 2018) and on the MongoDB experiment (2019)**: `rr record -h`, random priorities, improved reproduction of intermittent failures.
- **The gdb manual, "Process Record and Replay"**, and gdb's `record-full.c`: the `full` and `btrace` methods, `insn-number-max` and `stop-at-limit`, the default of 200,000 instructions, btrace recording no data.
- **LLVM's "Using -opt-bisect-limit to debug optimization errors"**: the `-mllvm` prefix for clang, `-1` to list passes, LTO variants.

**Run fresh for this tutorial** on a 2-CPU Linux 6.18 VM with `gcc` 13.3, `clang` 18.1, gdb 15.1, glibc 2.39, `cvise` 2.10, libFuzzer from clang 18 and `rr` 5.7:

- every program and script shown, and every output;
- the reverse-debugging session, the recorder's cost and its failure in `strlen`;
- `rr`'s failure and the missing performance counters;
- the pass bisection, the fuzzing and minimisation, and the `git bisect` run.

The four `cvise` reductions take between one and ten minutes each and are not deterministic, so their outputs were run once and saved, not rerun when the document was assembled. Garbage bytes in their outputs are shown as `?`. Times, addresses, PIDs and fuzzer counts change between runs.

Two programs were changed before their output meant what the text claims, and the text keeps it visible:

- the fuzz target first discarded its result and found nothing (section 8);
- the third interestingness test first called the second one by path, which `cvise` does not copy into its work directories, so it was made self-contained.

**From memory, check before quoting:**

- `rr` details: the AMD workaround, AArch64 support, `rr pack`, `when`, `perf_event_paranoid` level, and that Intel model `0xa06d0` is newer than `rr` 5.7;
- the `glibc.cpu.hwcaps` tunable as a way around unrecordable instructions;
- gdb's handling of threads under `record full`;
- `gcc -O2 -Q --help=optimizers` as the way to list gcc's optimisation options;
- Csmith and C-Reduce history; `afl-tmin`;
- the flaky-test arithmetic is standard probability, computed, not sourced.

**Not run, and why:**

- `rr` record and replay, chaos mode and `rr pack`: no hardware performance counters on this VM;
- `record btrace`: no Intel Processor Trace in the VM;
- a real compiler bug: none known for this toolchain, and section 6 shows the more common outcome;
- AFL++ and `afl-tmin`: installed but not needed after libFuzzer.

Earlier and later: [DBG 07](07_debugging_live_systems.md); DBG 09 (remote, embedded and kernel debugging) is next in the [debugging plan](00_plan.md).
