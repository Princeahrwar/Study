# DBG 06: Concurrency bugs: deadlocks, races and heisenbugs

*Part of the [debugging plan](00_plan.md) · You need: [DBG 03](03_gdb_advanced.md) (threads, attaching, the `waitgraph` command), [DBG 05](05_memory_bugs_sanitizers_and_valgrind.md) (sanitizers), [OS 05](../05_operating_systems/00_plan.md) (threads and synchronisation) and [CO 20](../04_computer_organization/00_plan.md) (memory ordering)*

Concurrency bugs are the hardest to debug because they depend on timing, and observing timing changes it. The same binary passes a thousand runs on one machine and fails every tenth run on another. Adding a log line makes the failure vanish. A test that never fails in CI deadlocks in production once a week. Interviews for systems roles probe this directly:

- "How do you find a deadlock in a running process?"
- "How does ThreadSanitizer decide something is a race?"
- "Your code uses atomics everywhere; can it still be wrong?"
- "Why would this work on x86 and fail on Arm?"
- "How do you make a race reproducible?"

A weak answer is "add locks and logging". A strong answer:

- separates the bug classes: data races, atomicity violations, ordering bugs, deadlocks, contention, priority inversion;
- names the tool that finds each without needing the failure to happen;
- explains why timing-based reproduction is unreliable and how to tilt it;
- knows what the hardware memory model adds on top of the language one.

Every section below builds one bug or one fix and runs it, with the output it produced:

- a racy counter that loses most of its updates;
- a flag loop the optimiser turned into an infinite loop;
- a lock-order inversion found without deadlocking;
- the store-buffering reordering measured on this x86 machine;
- an "all atomics" program that oversells;
- a lazy-initialisation race measured under different conditions;
- lock contention seen through futex waits;
- priority inversion with and without priority inheritance;
- the cost of ThreadSanitizer, Helgrind and DRD.

All of it ran on Linux 6.18 with 2 CPUs, `gcc` 13.3, glibc 2.39, Valgrind 3.22 and `bpftrace`.

**By the end you can:**

- define a data race precisely, and say why it is undefined behaviour in C and C++, not merely a wrong answer;
- read ThreadSanitizer reports and explain its happens-before algorithm and cost;
- use Helgrind and DRD on binaries you cannot rebuild;
- find a deadlock in a live process, and find lock-order inversions before they deadlock;
- explain why race-free code can still be wrong (atomicity), and fix check-then-act with compare-and-swap;
- explain store buffering on x86 and the weaker ordering of Arm, and what fences and acquire/release do;
- measure lock contention and recognise priority inversion, and fix it with priority inheritance;
- make a rare race repeat, and explain why adding a `printf` hides it.

---

## 1. The bug classes

| Class | What happens | Example in this tutorial | Finds it without the failure |
|---|---|---|---|
| **Data race** | Two threads access the same memory, at least one writes, with no ordering between them | `race.c`, `flag.c`, `lazy.c` | ThreadSanitizer, Helgrind, DRD |
| **Atomicity violation** | Each access is safe, but a sequence that must be indivisible is not | `oversell.c` | Review, stress tests, model checking; not race detectors |
| **Ordering bug** | Memory operations become visible to another thread in an unexpected order | `litmus.c` | Correct use of atomics and fences; litmus testing; TSan for the races underneath |
| **Deadlock** | A cycle of threads each waiting for a lock another holds | `deadlock.c`, `lockorder.c` | TSan and Helgrind lock-order graphs; at run time, stacks and owners |
| **Contention** | Correct but slow: threads queue on a lock | `contend.c` | Futex tracing, `perf lock`, `mutrace` |
| **Priority inversion** | A high-priority thread waits for a low-priority one that cannot run | `inversion.c` | Latency measurement; priority-inheriting locks |
| **Livelock, starvation** | Threads run but make no progress, or one never gets the lock | (not built here) | CPU busy with no progress; per-thread progress counters |

---

## 2. Data races

### 2.1 Lost updates

```c
/* race.c: two threads increment one counter; three versions */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define N 1000000
static long plain;                         /* no protection: a data race */
static long locked;  static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static atomic_long atomic_count;
static const char *mode;
static void *work(void *arg) {
    (void)arg;
    for (int i = 0; i < N; i++) {
        if (!strcmp(mode, "plain"))  plain++;
        if (!strcmp(mode, "mutex"))  { pthread_mutex_lock(&m); locked++; pthread_mutex_unlock(&m); }
        if (!strcmp(mode, "atomic")) atomic_fetch_add_explicit(&atomic_count, 1, memory_order_relaxed);
    }
    return NULL;
}
int main(int argc, char **argv) {
    mode = argc > 1 ? argv[1] : "plain";
    pthread_t a, b;
    pthread_create(&a, NULL, work, NULL); pthread_create(&b, NULL, work, NULL);
    pthread_join(a, NULL); pthread_join(b, NULL);
    long got = !strcmp(mode, "plain") ? plain : !strcmp(mode, "mutex") ? locked : atomic_count;
    printf("%-6s expected %d, got %ld, lost %ld\n", mode, 2 * N, got, 2 * N - got);
    return 0;
}
```

```text
$ ./race plain; ./race plain; ./race plain; ./race mutex; ./race atomic
plain  expected 2000000, got 1020269, lost 979731
plain  expected 2000000, got 1106506, lost 893494
plain  expected 2000000, got 1111159, lost 888841
mutex  expected 2000000, got 2000000, lost 0
atomic expected 2000000, got 2000000, lost 0
```

Two threads each added 1,000,000 to an unprotected counter, and between a quarter and half of the increments vanished, a different number each run. `plain++` is a load, an add and a store. When both threads load the same old value, one increment overwrites the other. The mutex version and the atomic version (`atomic_fetch_add`, a single `lock add` instruction on x86) are exact.

The definition to state in an interview: a **data race** is two accesses to the same memory location from different threads, at least one a write, at least one not atomic, with no **happens-before** relation between them. Synchronisation creates happens-before: an unlock followed by a lock of the same mutex, a release store read by an acquire load, thread create and join. In C11 and C++11, **a program with a data race has undefined behaviour**. The compiler may assume no other thread changes a non-atomic variable it is working on. Section 2.3 shows what that permits.

### 2.2 ThreadSanitizer

ThreadSanitizer (`-fsanitize=thread`, gcc and clang) instruments every memory access and every synchronisation operation:

- **Clocks.** Each thread carries a vector clock, one entry per thread, saying how far it has seen each other thread's history. Synchronisation operations join the clocks (an unlock publishes the releasing thread's clock in the mutex; the next lock takes the maximum).
- **Shadow cells.** For every 8 bytes of memory, the shadow holds up to 4 recent accesses, each a cell of thread ID, that thread's clock value, offset and size within the 8 bytes, and a write bit.
- **The check.** On each access, it compares with the stored cells. If an earlier access by another thread conflicts (one of them a write) and is not covered by the current thread's clock, it is not ordered by happens-before: a race.

```text
$ ./race_tsan plain
==================
WARNING: ThreadSanitizer: data race (pid=PID)
  Read of size 8 at 0x5654ce938090 by thread T2:
    #0 work /home/claude/dbg06/prog/race.c:14 (race_tsan+0x1385)

  Previous write of size 8 at 0x5654ce938090 by thread T1:
    #0 work /home/claude/dbg06/prog/race.c:14 (race_tsan+0x1398)

  Location is global 'plain' of size 8 at 0x5654ce938090 (race_tsan+0x4090)

  Thread T2 (tid=17033, running) created by main thread at:
    #0 pthread_create ../../../../src/libsanitizer/tsan/tsan_interceptors_posix.cpp:1022 (libtsan.so.2+0x5ac1a)
    #1 main /home/claude/dbg06/prog/race.c:23 (race_tsan+0x14be)

  Thread T1 (tid=17032, running) created by main thread at:
    #0 pthread_create ../../../../src/libsanitizer/tsan/tsan_interceptors_posix.cpp:1022 (libtsan.so.2+0x5ac1a)
    #1 main /home/claude/dbg06/prog/race.c:23 (race_tsan+0x14a4)

SUMMARY: ThreadSanitizer: data race /home/claude/dbg06/prog/race.c:14 in work
==================
==================
WARNING: ThreadSanitizer: data race (pid=PID)
  Write of size 8 at 0x5654ce938090 by thread T2:
    #0 work /home/claude/dbg06/prog/race.c:14 (race_tsan+0x1398)

  Previous write of size 8 at 0x5654ce938090 by thread T1:
    #0 work /home/claude/dbg06/prog/race.c:14 (race_tsan+0x1398)

  Location is global 'plain' of size 8 at 0x5654ce938090 (race_tsan+0x4090)

  Thread T2 (tid=17033, running) created by main thread at:
    #0 pthread_create ../../../../src/libsanitizer/tsan/tsan_interceptors_posix.cpp:1022 (libtsan.so.2+0x5ac1a)
    #1 main /home/claude/dbg06/prog/race.c:23 (race_tsan+0x14be)

  Thread T1 (tid=17032, running) created by main thread at:
    #0 pthread_create ../../../../src/libsanitizer/tsan/tsan_interceptors_posix.cpp:1022 (libtsan.so.2+0x5ac1a)
    #1 main /home/claude/dbg06/prog/race.c:23 (race_tsan+0x14a4)

SUMMARY: ThreadSanitizer: data race /home/claude/dbg06/prog/race.c:14 in work
==================
ThreadSanitizer: reported 2 warnings
plain  expected 2000000, got 290193, lost 1709807
```

The report gives:

- the two conflicting accesses, with stacks (here both on line 14, `plain++`);
- what the memory is (`global 'plain' of size 8`);
- where each thread was created.

TSan reports **the race, not the failure**: it does not need an update to be lost. It needs both accesses to happen in the run without synchronisation between them. That is why it finds races that occur once in a million runs: it detects the possibility in the run where the outcome was fine. When it reports anything, the process exits with status 66 (`exitcode` in `TSAN_OPTIONS`), which is what a test harness checks.

```mermaid
sequenceDiagram
  participant T1 as thread T1
  participant M as mutex m
  participant T2 as thread T2
  Note over T1,T2: racy: no edge between the two writes of plain
  T1->>T1: write plain (clock T1:5)
  T2->>T2: write plain: T2's clock has T1:0 < 5, so not ordered: RACE
  Note over T1,T2: locked: unlock then lock creates happens-before
  T1->>M: unlock (m's clock := T1's clock, T1:7)
  M->>T2: lock (T2's clock := max(T2, m), now T1:7)
  T2->>T2: write locked: T1's write at T1:6 <= 7, ordered: no race
```

### 2.3 The flag loop that never ends

```c
/* flag.c: one thread waits for a flag another thread sets; three ways to write the wait */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
static int ready;                 /* plain int: a data race */
static atomic_int ready_a;        /* atomic */
static int data;
static const char *mode;
static void *waiter(void *arg) {
    (void)arg;
    long spins = 0;
    if (!strcmp(mode, "plain"))  while (!ready) spins++;
    if (!strcmp(mode, "printf")) while (!ready) { if (++spins % 100000000 == 0) printf("."); }   /* a call in the loop */
    if (!strcmp(mode, "atomic")) while (!atomic_load_explicit(&ready_a, memory_order_acquire)) spins++;
    printf("%-6s saw the flag after %ld spins, data = %d\n", mode, spins, data);
    return NULL;
}
int main(int argc, char **argv) {
    mode = argc > 1 ? argv[1] : "plain";
    pthread_t t; pthread_create(&t, NULL, waiter, NULL);
    usleep(100000);
    data = 42;
    ready = 1;
    atomic_store_explicit(&ready_a, 1, memory_order_release);
    pthread_join(t, NULL);
    return 0;
}
```

```sh
#!/bin/bash
# flag.sh: the three waits at -O0 and -O2, each given 2 seconds
for opt in -O0 -O2; do
  gcc -g $opt -pthread -o flag flag.c
  for m in plain printf atomic; do
    printf "%s  " $opt; timeout 2 ./flag $m || echo "$m   still spinning after 2 s (killed)"
  done
done
echo "--- the -O2 loop for mode plain"
gdb -q -batch -ex 'disassemble waiter' ./flag | sed -n '/strcmp@plt/,/jmp /p' | head -7
```

```text
$ ./flag.sh
-O0  plain  saw the flag after 367925827 spins, data = 42
-O0  printf saw the flag after 86071619 spins, data = 42
-O0  atomic saw the flag after 125473598 spins, data = 42
-O2  plain   still spinning after 2 s (killed)
-O2  ..printf saw the flag after 251741995 spins, data = 42
-O2  atomic saw the flag after 733000272 spins, data = 42
--- the -O2 loop for mode plain
   0x00000000000012c9 <+25>:    call   0x10d0 <strcmp@plt>
   0x00000000000012ce <+30>:    mov    0x2d54(%rip),%ebx        # 0x4028 <ready>
   0x00000000000012d4 <+36>:    test   %eax,%eax
   0x00000000000012d6 <+38>:    jne    0x12e8 <waiter+56>
   0x00000000000012d8 <+40>:    test   %ebx,%ebx
   0x00000000000012da <+42>:    jne    0x13b0 <waiter+256>
   0x00000000000012e0 <+48>:    jmp    0x12e0 <waiter+48>
```

At `-O0` every version worked. At `-O2` the plain `int` version spun forever. The disassembly shows why:

- `ready` is loaded **once** (`mov ...<ready>,%ebx`);
- the value is tested once;
- if it was 0, the loop is `jmp` to itself.

Because a concurrent write to a non-atomic `ready` would be a data race, and a data race is undefined, the compiler may assume no other thread changes it, so it hoisted the load out of the loop. The atomic version reloads every iteration, because the compiler must treat an atomic load as observing other threads. The acquire/release pair also guarantees that `data = 42`, written before the release store, is visible after the acquire load.

**This is also the shape of "adding a `printf` fixes it".** The `printf` version worked at `-O2` (the dots are its output). The call to an external function means the compiler can no longer prove that `ready` is unchanged, so it reloads `ready` after each call. The bug is still there: removing the log line, or the compiler learning more about `printf`, brings it back. A `printf` also changes timing (a system call, the stdout lock, cache effects). That narrows or widens race windows, which is the other half of why logging hides races. `volatile` would also make this loop terminate, but `volatile` gives no atomicity and no ordering of other memory. The correct tool is an atomic with the right memory order.

### 2.4 Helgrind and DRD: no rebuild

Valgrind's two thread checkers run the unmodified binary:

- **Helgrind** checks happens-before races, lock-order violations and misuse of the pthreads API: unlocking a mutex you do not hold, destroying a locked mutex, and similar.
- **DRD** checks races with a different, segment-based algorithm, and lock contention reporting with options.

```sh
#!/bin/bash
# vg.sh: Valgrind's thread checkers on the plain (uninstrumented) binaries
gcc -g -O1 -pthread -o race_o1 race.c
gcc -g -O1 -pthread -o lockorder lockorder.c
F() { sed 's/^==[0-9]*==/==PID==/' | grep -E "$1" ; }
echo "=== Helgrind, lockorder"
valgrind -q --tool=helgrind ./lockorder 2>&1 | F 'lock order|Observed|followed by|Required order|(transfer|report) \(lockorder' | head -9
echo "=== Helgrind, race plain"
valgrind -q --tool=helgrind ./race_o1 plain 2>&1 | F 'Possible data race|work \(race|Location|is global|^plain' | head -6
echo "=== DRD, race plain"
valgrind -q --tool=drd ./race_o1 plain 2>&1 | F 'Conflicting|work \(race|Allocation|^plain' | head -5
```

```text
$ ./vg.sh
=== Helgrind, lockorder
==PID== Thread #3: lock order "0x10C0A0 before 0x10C060" violated
==PID== Observed (incorrect) order is: acquisition of lock at 0x10C060
==PID==    by 0x109253: report (lockorder.c:11)
==PID==  followed by a later acquisition of lock at 0x10C0A0
==PID==    by 0x109262: report (lockorder.c:11)
==PID== Required order was established by acquisition of lock at 0x10C0A0
==PID==    by 0x109201: transfer (lockorder.c:7)
==PID==  followed by a later acquisition of lock at 0x10C060
==PID==    by 0x109210: transfer (lockorder.c:7)
=== Helgrind, race plain
==PID== Possible data race during read of size 8 at 0x10C090 by thread #3
==PID==    at 0x10927B: work (race.c:14)
==PID==    at 0x10927B: work (race.c:14)
==PID== Possible data race during write of size 8 at 0x10C090 by thread #3
==PID==    at 0x10927B: work (race.c:14)
==PID==    at 0x10927B: work (race.c:14)
=== DRD, race plain
==PID== Conflicting load by thread 3 at 0x0010c090 size 8
==PID==    at 0x10927B: work (race.c:14)
==PID== Allocation context: BSS section of /home/claude/dbg06/prog/race_o1
==PID==    at 0x109277: work (race.c:14)
==PID== Conflicting store by thread 3 at 0x0010c090 size 8
```

Both reported the counter race at `race.c:14` without a rebuild. Helgrind also reported the lock-order violation (section 3.2) with both acquisition orders. Valgrind serialises threads onto one CPU at a time and translates every instruction, so these tools are much slower than TSan (section 9). But they work on binaries you cannot rebuild, and they understand custom synchronisation if you annotate it (`ANNOTATE_HAPPENS_BEFORE` and similar in `helgrind.h`).

---

## 3. Deadlocks

### 3.1 A live deadlock, diagnosed from outside

`deadlock.c` (from [DBG 03](03_gdb_advanced.md)) has two threads taking two mutexes in opposite orders. It hangs every time:

```c
/* deadlock.c: two threads take two locks in opposite orders */
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>
static pthread_mutex_t a = PTHREAD_MUTEX_INITIALIZER, b = PTHREAD_MUTEX_INITIALIZER;
static void *transfer_ab(void *x) { (void)x;
    pthread_mutex_lock(&a); usleep(100000); pthread_mutex_lock(&b);
    pthread_mutex_unlock(&b); pthread_mutex_unlock(&a); return 0; }
static void *transfer_ba(void *x) { (void)x;
    pthread_mutex_lock(&b); usleep(100000); pthread_mutex_lock(&a);
    pthread_mutex_unlock(&a); pthread_mutex_unlock(&b); return 0; }
int main(void) {
    pthread_t t1, t2;
    printf("pid %d\n", getpid()); fflush(stdout);
    pthread_create(&t1, 0, transfer_ab, 0); pthread_create(&t2, 0, transfer_ba, 0);
    pthread_join(t1, 0); pthread_join(t2, 0);
    puts("done");
    return 0;
}
```

```sh
#!/bin/bash
# hang.sh: a hung process, seen from outside without a debugger, then with one gdb command
./deadlock > /dev/null & P=$!; sleep 0.5
echo "--- ps: threads, state and where each sleeps in the kernel"
ps -L -o tid,stat,wchan:22,comm -p $P
echo "--- /proc: CPU time is not moving"
for t in /proc/$P/task/*; do echo "$(basename $t) utime+stime ticks: $(awk '{print $14 + $15}' $t/stat)"; done
echo "--- one gdb command: every thread's stack (frames in main and the workers)"
gdb -q -batch -p $P -ex 'thread apply all bt' 2>/dev/null | grep -E '^Thread|in (main|transfer_ab|transfer_ba) '
kill $P; wait $P 2>/dev/null
true
```

```text
$ ./hang.sh
--- ps: threads, state and where each sleeps in the kernel
  TID STAT WCHAN                  COMMAND
17107 Sl   futex_do_wait          deadlock
17109 Sl   futex_do_wait          deadlock
17110 Sl   futex_do_wait          deadlock
--- /proc: CPU time is not moving
17107 utime+stime ticks: 0
17109 utime+stime ticks: 0
17110 utime+stime ticks: 0
--- one gdb command: every thread's stack (frames in main and the workers)
Thread 3 (Thread 0x7fbfe29ff6c0 (LWP 17109) "deadlock"):
#4  0x000055f3409832a1 in transfer_ab (x=0x0) at deadlock.c:7
Thread 2 (Thread 0x7fbfe21fe6c0 (LWP 17110) "deadlock"):
#4  0x000055f3409832fe in transfer_ba (x=0x0) at deadlock.c:10
Thread 1 (Thread 0x7fbfe2c88740 (LWP 17107) "deadlock"):
#4  0x000055f3409833b3 in main () at deadlock.c:16
```

The order of observation for any hang:

1. **`ps -L`**: every thread is in state `S` (sleeping), waiting in the kernel at `futex_do_wait`. A blocked mutex or condition variable sleeps in a futex. A thread in `R` would mean a spin or livelock. A thread in `D` would mean the kernel, usually I/O (DBG 07).
2. **CPU time is not moving** (`/proc/PID/task/TID/stat` fields 14 and 15, user and system ticks). A deadlock uses no CPU; a livelock uses all of it.
3. **`thread apply all bt`**: `transfer_ab` waits at line 7, `transfer_ba` at line 10.
4. **Mutex owners** close the case. DBG 03 read glibc's `__data.__owner` (the LWP of the holder) and its Python `waitgraph` command printed the cycle: each thread holds the lock the other wants.

On a production service the same steps work through `gdb -p PID -batch -ex "thread apply all bt"` and `gcore`, without restarting it.

### 3.2 Finding the inversion before it deadlocks

The real goal is to find the bug in a run where nothing went wrong. `lockorder.c` takes the same two locks in opposite orders in two code paths that never run at the same time, so it never deadlocks:

```c
/* lockorder.c: two code paths take the same two locks in opposite orders, but never at the same time */
#include <pthread.h>
#include <stdio.h>
static pthread_mutex_t accounts = PTHREAD_MUTEX_INITIALIZER, audit = PTHREAD_MUTEX_INITIALIZER;
static int balance, entries;
static void *transfer(void *x) { (void)x;              /* accounts, then audit */
    pthread_mutex_lock(&accounts); pthread_mutex_lock(&audit);
    balance -= 10; entries++;
    pthread_mutex_unlock(&audit); pthread_mutex_unlock(&accounts); return NULL; }
static void *report(void *x) { (void)x;                /* audit, then accounts: the opposite order */
    pthread_mutex_lock(&audit); pthread_mutex_lock(&accounts);
    printf("balance %d after %d entries\n", balance, entries);
    pthread_mutex_unlock(&accounts); pthread_mutex_unlock(&audit); return NULL; }
int main(void) {
    pthread_t t;
    pthread_create(&t, NULL, transfer, NULL); pthread_join(t, NULL);   /* one after the other: no deadlock today */
    pthread_create(&t, NULL, report, NULL);   pthread_join(t, NULL);
    return 0;
}
```

```text
$ ./lockorder_tsan
==================
WARNING: ThreadSanitizer: lock-order-inversion (potential deadlock) (pid=PID)
  Cycle in lock order graph: M0 (0x55d444b7a0a0) => M1 (0x55d444b7a060) => M0
  Mutex M1 acquired here while holding mutex M0 in thread T1:
    #1 transfer /home/claude/dbg06/prog/lockorder.c:7 (lockorder_tsan+0x12de)
    Hint: use TSAN_OPTIONS=second_deadlock_stack=1 to get more informative warning message
  Mutex M0 acquired here while holding mutex M1 in thread T2:
    #1 report /home/claude/dbg06/prog/lockorder.c:11 (lockorder_tsan+0x137f)
  Thread T1 (tid=17139, finished) created by main thread at:
    #1 main /home/claude/dbg06/prog/lockorder.c:16 (lockorder_tsan+0x141b)
  Thread T2 (tid=17140, running) created by main thread at:
    #1 main /home/claude/dbg06/prog/lockorder.c:17 (lockorder_tsan+0x144a)
SUMMARY: ThreadSanitizer: lock-order-inversion (potential deadlock) /home/claude/dbg06/prog/lockorder.c:7 in transfer
==================
ThreadSanitizer: reported 1 warnings
balance -10 after 1 entries
```

The program finished normally, and TSan still reported a **lock-order inversion (potential deadlock)**. It keeps a graph of "lock B acquired while holding lock A" edges across the whole run, and a cycle in that graph means two threads could, with different timing, each hold one lock and wait for the other. Helgrind gave the same verdict (section 2.4). This is the deadlock equivalent of race detection: the tool finds the possibility, not the occurrence. Run your tests under it and lock-order bugs fail CI instead of production.

The fixes:

- a **global lock order**: document it, and enforce it with a lock hierarchy or level checks in debug builds;
- `std::scoped_lock` or `std::lock` for taking several locks at once without deadlock;
- try-lock with back-off;
- holding fewer locks at a time.

The Linux kernel's **lockdep** applies the same graph idea to every kernel lock and reports a possible deadlock the first time an inversion is seen (K 08).

```mermaid
flowchart LR
  A["mutex accounts"] -- "transfer(): audit taken while holding accounts" --> B["mutex audit"]
  B -- "report(): accounts taken while holding audit" --> A
```

---

## 4. Atomic is not the same as correct

```c
/* oversell.c: every access is atomic, so there is no data race, and the program is still wrong */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define SEATS 100000
static atomic_int sold;
static int use_cas;
static void *agent(void *a) {
    (void)a;
    for (;;) {
        if (!use_cas) {
            if (atomic_load(&sold) >= SEATS) break;          /* check ... */
            atomic_fetch_add(&sold, 1);                       /* ... then act: another thread may sell in between */
        } else {
            int s = atomic_load(&sold);
            do { if (s >= SEATS) return NULL; }               /* the check and the update as one atomic step */
            while (!atomic_compare_exchange_weak(&sold, &s, s + 1));
        }
    }
    return NULL;
}
int main(int argc, char **argv) {
    use_cas = argc > 1 && !strcmp(argv[1], "cas");
    pthread_t t[4];
    for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, agent, NULL);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    printf("%-5s seats %d, sold %d\n", use_cas ? "cas" : "check", SEATS, atomic_load(&sold));
    return 0;
}
```

```text
$ ./oversell; ./oversell; ./oversell; ./oversell cas; ./oversell_tsan
check seats 100000, sold 100001
check seats 100000, sold 100000
check seats 100000, sold 100002
cas   seats 100000, sold 100000
check seats 100000, sold 100001
ThreadSanitizer build: exit status 0, no report
```

Every access to `sold` is atomic, so there is **no data race**, and TSan reported nothing. The program still sold one or two more seats than it had in three of the four runs. The check (`sold < SEATS`) and the update (`fetch_add`) are each atomic, but the pair is not. Between them another agent can sell the last seat. This is an **atomicity violation**, and no race detector finds it, because nothing it checks for happened.

The fix makes the check and the update one indivisible step: a compare-and-swap loop that only increments if the value is still the one checked. A mutex around both works too.

Other common atomics misuses:

- reading two related atomics separately (a pointer and a length, a head and a count) and assuming they are consistent;
- using `memory_order_relaxed` for a flag that publishes other data (section 5);
- ABA problems in lock-free stacks;
- `std::shared_ptr` copies being atomic while the object they point to is not.

---

## 5. Memory ordering: what the hardware adds

### 5.1 Store buffering on x86

Even with no data race in the C sense (every access atomic), **relaxed** atomics allow the hardware and compiler to reorder operations to different addresses. The classic tests:

- **SB, store buffering**: T0 does `x = 1; r0 = y`, T1 does `y = 1; r1 = x`. Can both read 0?
- **MP, message passing**: T0 writes data, then flag; T1 reads flag, then data. Can T1 see the flag but not the data?

```c
/* litmus.c: two memory-ordering tests, run many times on two CPUs
 *   SB (store buffering):  T0: x = 1; r0 = y          T1: y = 1; r1 = x         can r0 == 0 and r1 == 0?
 *   MP (message passing):  T0: x = 1 (data); y = 1 (flag)   T1: r0 = y; r1 = x  can r0 == 1 and r1 == 0?
 * The accesses are relaxed atomics: no data race, so the compiler keeps them as plain loads and stores.
 * "fenced" puts a sequentially consistent fence between each thread's two accesses. */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define ROUNDS 1000000
#define R memory_order_relaxed
static atomic_int x, y, r0, r1, ready1, start, done1;
static int fenced, mp;
static long weird;
static void pin(int cpu) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu, &s); pthread_setaffinity_np(pthread_self(), sizeof s, &s); }
static void *thread1(void *a) {
    (void)a; pin(1);
    for (int i = 1; i <= ROUNDS; i++) {
        atomic_store(&ready1, i);
        while (atomic_load(&start) != i) ;
        if (mp) { int f = atomic_load_explicit(&y, R); if (fenced) atomic_thread_fence(memory_order_seq_cst);
                  atomic_store_explicit(&r0, f, R); atomic_store_explicit(&r1, atomic_load_explicit(&x, R), R); }
        else    { atomic_store_explicit(&y, 1, R); if (fenced) atomic_thread_fence(memory_order_seq_cst);
                  atomic_store_explicit(&r1, atomic_load_explicit(&x, R), R); }
        atomic_store(&done1, i);
    }
    return NULL;
}
int main(int argc, char **argv) {
    mp = argc > 1 && !strcmp(argv[1], "mp");
    fenced = argc > 2 && !strcmp(argv[2], "fenced");
    pthread_t t; pthread_create(&t, NULL, thread1, NULL);
    pin(0);
    for (int i = 1; i <= ROUNDS; i++) {
        while (atomic_load(&ready1) != i) ;
        atomic_store(&x, 0); atomic_store(&y, 0); atomic_store(&r0, -1); atomic_store(&r1, -1);
        atomic_store(&start, i);                                   /* both threads go */
        atomic_store_explicit(&x, 1, R);                           /* SB: x = 1 / MP: data = 1 */
        if (fenced) atomic_thread_fence(memory_order_seq_cst);
        if (mp) atomic_store_explicit(&y, 1, R);                   /* MP: flag = 1 */
        else    atomic_store_explicit(&r0, atomic_load_explicit(&y, R), R);   /* SB: r0 = y */
        while (atomic_load(&done1) != i) ;
        if (!mp && atomic_load(&r0) == 0 && atomic_load(&r1) == 0) weird++;
        if (mp && atomic_load(&r0) == 1 && atomic_load(&r1) == 0) weird++;
    }
    pthread_join(t, NULL);
    printf("%s %-7s  %7ld of %d rounds showed the reordered outcome\n", mp ? "MP" : "SB", fenced ? "fenced" : "relaxed", weird, ROUNDS);
    return 0;
}
```

```text
$ ./litmus.sh
SB relaxed    69769 of 1000000 rounds showed the reordered outcome
SB fenced         0 of 1000000 rounds showed the reordered outcome
MP relaxed        0 of 1000000 rounds showed the reordered outcome
MP fenced         0 of 1000000 rounds showed the reordered outcome
--- what 'fenced' compiles to on x86
    1338:       lock orq $0x0,(%rsp)
    15a8:       lock orq $0x0,(%rsp)
```

On this x86 machine, **SB showed both loads reading 0 in a few percent of rounds** with relaxed accesses (between 2% and 7% across runs; 7% in the run shown), and never with a fence between the store and the load. x86 has a **store buffer**: each CPU's stores wait in a FIFO buffer before reaching the cache, and a later load to another address can complete first. So each thread's load can run before its own store is visible to the other. This is the one reordering x86's TSO (total store order) model allows. The `seq_cst` fence compiled to `lock orq $0x0,(%rsp)`, a locked instruction that drains the store buffer, which is what forbids it.

**MP showed nothing on x86, with or without fences.** TSO keeps stores in order and loads in order, so if T1 sees the flag it sees the data. **This is exactly the code that breaks on Arm**: the Arm architecture allows MP's reordering with plain loads and stores, and the Cambridge litmus results record it being observed on real Arm hardware. The C11 relaxed code was always wrong. x86 hid it, and porting to an Arm SoC exposed it. The fix in the language is release on the flag store and acquire on the flag load. On Arm these compile to `stlr` and `ldar` (or barriers); on x86 they compile to plain `mov`s, because TSO already gives those guarantees. That is also why such bugs survive x86 testing ([CO 20](../04_computer_organization/00_plan.md) covers the models in depth; this VM has no Arm CPU to show the failing case).

### 5.2 What to use

| Need | Use |
|---|---|
| A counter, no other data depends on it | `fetch_add` with `memory_order_relaxed` |
| Publish data through a flag or pointer | Release store, acquire load |
| A store then a load of another variable must not reorder (Dekker, SB) | `seq_cst` on both, or a `seq_cst` fence |
| Anything more subtle | A mutex; or a reviewed lock-free library, tested under TSan and on the weakest target architecture |

TSan understands C11 atomics and their memory orders, so it catches the race underneath a wrong ordering when non-atomic data is published through a relaxed flag. It does not simulate weak hardware: run the tests on Arm hardware too.

---

## 6. Making a race repeat

`lazy.c` initialises a shared object on first use without a lock. If both threads see `cfg == NULL`, both initialise:

```c
/* lazy.c: lazy initialisation without a lock; rarely, two threads both initialise */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
struct config { int version; };
static struct config *cfg;
static int inits;
static int widen;                                        /* microseconds to sleep inside the race window */
static struct config *get_config(void) {
    if (cfg == NULL) {                                   /* check ... */
        if (widen) usleep(widen);                        /* debugging aid: make the window wider */
        struct config *c = malloc(sizeof *c); c->version = 1;
        cfg = c; inits++;                                /* ... then act */
    }
    return cfg;
}
static void *worker(void *a) {
    (void)a;
    free(malloc(16));                                    /* warm this thread's allocator outside the window */
    get_config();
    return NULL;
}
int main(void) {
    widen = getenv("WIDEN") ? atoi(getenv("WIDEN")) : 0;
    pthread_t a, b; pthread_create(&a, NULL, worker, NULL); pthread_create(&b, NULL, worker, NULL);
    pthread_join(a, NULL); pthread_join(b, NULL);
    return inits == 1 ? 0 : 1;                           /* exit 1: initialised twice */
}
```

```sh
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
```

```text
$ ./repeat.sh
condition                                  failures in 1000 runs
plain, 2 CPUs                              754
pinned to one CPU (taskset -c 0)           1
2 CPUs, under stress-ng --cpu 2            11
WIDEN=100 (usleep inside the window)       999
```

The same binary failed in most runs on two idle CPUs, almost never when pinned to one CPU, and rarely on two busy CPUs. Each thread's first `malloc` sets up its allocator at about the same moment, which lines the two threads up on an idle two-CPU machine. On one CPU the first thread usually finishes the whole function before it is preempted. Under load the threads start at unrelated times. A CI container with one CPU would never see this bug; a developer laptop sees it constantly. **The failure rate of a race is a property of the environment, not of the code.** Measure it under each condition before concluding a fix worked.

Ways to tilt the odds:

- **Widen the window** with an injected delay at the suspected spot (`WIDEN=100` made it fail 998 to 1000 times in 1000). Inject at the point you suspect, then remove it once you have proven the bug; this is the most reliable technique, and tools like `rr` chaos mode and fault-injection frameworks automate the idea.
- **Vary CPUs and load**: `taskset` to fewer or more CPUs, `stress-ng` to steal time, different machines and core counts.
- **Repeat**: thousands of runs in a loop, recording the failure rate. A fix is proven when the rate goes from N to 0 under the conditions that produced N.
- **Record and replay**: `rr record --chaos` randomises scheduling and records the failing run, which you then replay deterministically and debug backwards (DBG 08). `rr` needs hardware performance counters; this VM's CPU is not supported by the installed `rr` ("Intel CPU type unknown"), so it was not run.
- **Do not depend on reproducing at all**: run TSan.

```text
$ taskset -c 0 ./lazy_tsan          # pinned to one CPU, where the bug almost never shows
WARNING: ThreadSanitizer: data race (pid=PID)
  Read of size 8 at 0x55b4e523e020 by thread T2:
    #0 get_config /home/claude/dbg06/prog/lazy.c:11 (lazy_tsan+0x1308)
    #1 worker /home/claude/dbg06/prog/lazy.c:21 (lazy_tsan+0x1308)
  Previous write of size 8 at 0x55b4e523e020 by thread T1:
    #0 get_config /home/claude/dbg06/prog/lazy.c:14 (lazy_tsan+0x1360)
    #1 worker /home/claude/dbg06/prog/lazy.c:21 (lazy_tsan+0x1360)
exit status 66
```

On one CPU, where the plain build failed about once in a thousand runs, a single TSan run reported the race on `cfg` between the read at line 11 and the write at line 14. TSan checks happens-before, not timing, so it does not need the bad interleaving to occur. Its exit status (66) fails the test. The fixes: `pthread_once`, a C++ function-local `static` (whose initialisation is thread-safe), or `std::call_once`.

---

## 7. Contention: correct but slow

```c
/* contend.c: four threads update shared statistics, under one global lock or under per-thread locks */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static long OPS = 2000000;
static pthread_mutex_t global = PTHREAD_MUTEX_INITIALIZER;
static struct { pthread_mutex_t m; long hits; char pad[64]; } shard[4];   /* pad: one cache line or more each */
static long total_hits;
static int sharded;
static void *worker(void *arg) {
    long id = (long)arg;
    for (int i = 0; i < OPS; i++) {
        if (sharded) { pthread_mutex_lock(&shard[id].m); shard[id].hits++; pthread_mutex_unlock(&shard[id].m); }
        else         { pthread_mutex_lock(&global); total_hits++; pthread_mutex_unlock(&global); }
    }
    return NULL;
}
int main(int argc, char **argv) {
    sharded = argc > 1 && !strcmp(argv[1], "sharded");
    if (argc > 2) OPS = atol(argv[2]);
    for (int i = 0; i < 4; i++) pthread_mutex_init(&shard[i].m, NULL);
    struct timespec a, b; clock_gettime(CLOCK_MONOTONIC, &a);
    pthread_t t[4];
    for (long i = 0; i < 4; i++) pthread_create(&t[i], NULL, worker, (void *)i);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    clock_gettime(CLOCK_MONOTONIC, &b);
    long sum = total_hits; for (int i = 0; i < 4; i++) sum += shard[i].hits;
    printf("%-7s %ld updates in %.2f s\n", sharded ? "sharded" : "global", sum, (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9);
    return 0;
}
```

A glibc mutex is a futex: an uncontended lock and unlock are atomic instructions in user space, and only a thread that finds the lock held enters the kernel with `futex(FUTEX_WAIT)`. So counting and timing futex waits measures contention with low overhead:

```text
// lockwait.bt: the contended path of a mutex enters the kernel (futex wait); count those waits and time them
tracepoint:syscalls:sys_enter_futex /comm == "contend" && (args.op & 127) == 0/ { @start[tid] = nsecs; @futex_waits = count(); }
tracepoint:syscalls:sys_exit_futex /@start[tid]/ {
    @wait_us = hist((nsecs - @start[tid]) / 1000); @total_wait_ms = sum((nsecs - @start[tid]) / 1000000); delete(@start[tid]);
}
END { clear(@start); }
```

```text
$ ./contention.sh
=== global
global  8000000 updates in 0.58 s
@futex_waits: 518755
@total_wait_ms: 194
@wait_us:
[0]               516282 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
[1]                  399 |                                                    |
[2, 4)                47 |                                                    |
[4, 8)                77 |                                                    |
[8, 16)              228 |                                                    |
[16, 32)             838 |                                                    |
[32, 64)             384 |                                                    |
[64, 128)            101 |                                                    |
[128, 256)           119 |                                                    |
[256, 512)            95 |                                                    |
[512, 1K)             73 |                                                    |
[1K, 2K)              71 |                                                    |
[2K, 4K)              34 |                                                    |
[4K, 8K)               7 |                                                    |
=== sharded
sharded 8000000 updates in 0.17 s
@futex_waits: 0
```

With one global lock, four threads entered the kernel to wait over half a million times. Per-thread locks (one per shard, each padded so shards do not share a cache line) produced **no** futex waits and finished faster. Most waits returned in under a microsecond: the lock was released before the waiter slept, which is wasted system calls rather than long queues. A long tail of waits from tens of microseconds to milliseconds is the real latency cost. Tracing every futex call slowed the global case itself. Run the trace briefly, and compare the untraced timings.

Other tools for the same question:

- **`perf lock contention`** (with BPF support built in, `-b`) reports contended locks with call stacks;
- **`perf trace -s`** gives system call summaries;
- **`mutrace`** (an `LD_PRELOAD` library) counts per-mutex contention;
- **`strace -c -f -e futex`** gives a quick count.

The fixes go in this order:

1. shorter critical sections;
2. sharding (per-CPU or per-thread data, merged on read);
3. reader-writer locks when reads dominate;
4. lock-free structures where measured necessary;
5. removing false sharing (two hot variables in one cache line).

---

## 8. Priority inversion

With real-time scheduling, a high-priority thread that needs a lock held by a low-priority thread can be delayed by an unrelated **medium**-priority thread. The medium thread preempts the low one, so the lock is never released. This is the bug that reset the Mars Pathfinder lander in 1997, diagnosed on Earth from a recorded trace and fixed by enabling priority inheritance on the mutex. The three real-time threads here run on one CPU:

```c
/* inversion.c: low-priority thread holds a lock, a medium-priority thread hogs the CPU, a high-priority thread waits
 * All three real-time (SCHED_FIFO) threads run on CPU 0. Run as root. Argument "pi" makes the mutex priority-inheriting. */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
static pthread_mutex_t bus;
static volatile int held, trying;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void spin(double s) { double end = now() + s; while (now() < end) ; }
static void *low(void *a) { (void)a;
    pthread_mutex_lock(&bus); held = 1; spin(0.05); pthread_mutex_unlock(&bus); return NULL; }  /* needs 50 ms of CPU with the lock */
static void *medium(void *a) { (void)a; spin(0.5); return NULL; }                    /* 500 ms of unrelated work */
static void *high(void *a) { (void)a;
    trying = 1; double t0 = now(); pthread_mutex_lock(&bus); double waited = now() - t0; pthread_mutex_unlock(&bus);
    printf("high-priority thread waited %.0f ms for the lock\n", waited * 1000); return NULL; }
static pthread_t start(void *(*f)(void *), int prio) {
    pthread_attr_t at; pthread_attr_init(&at);
    pthread_attr_setinheritsched(&at, PTHREAD_EXPLICIT_SCHED);
    pthread_attr_setschedpolicy(&at, SCHED_FIFO);
    struct sched_param p = { .sched_priority = prio }; pthread_attr_setschedparam(&at, &p);
    cpu_set_t c; CPU_ZERO(&c); CPU_SET(0, &c); pthread_attr_setaffinity_np(&at, sizeof c, &c);
    pthread_t t; if (pthread_create(&t, &at, f, NULL)) { perror("pthread_create (need root)"); _exit(1); }
    return t;
}
int main(int argc, char **argv) {
    cpu_set_t c1; CPU_ZERO(&c1); CPU_SET(1, &c1); sched_setaffinity(0, sizeof c1, &c1);   /* main stays off CPU 0 */
    pthread_mutexattr_t ma; pthread_mutexattr_init(&ma);
    int pi = argc > 1 && !strcmp(argv[1], "pi");
    if (pi) pthread_mutexattr_setprotocol(&ma, PTHREAD_PRIO_INHERIT);
    pthread_mutex_init(&bus, &ma);
    printf("%s mutex: ", pi ? "priority-inheritance" : "ordinary");
    fflush(stdout);
    pthread_t l = start(low, 10);  while (!held) usleep(100);                  /* low holds the lock, 50 ms of work to do */
    pthread_t h = start(high, 30); while (!trying) usleep(100); usleep(1000);  /* high blocks on the lock */
    pthread_t m = start(medium, 20);                /* medium preempts low, which still holds the lock */
    pthread_join(h, NULL); pthread_join(m, NULL); pthread_join(l, NULL);
    return 0;
}
```

```text
$ ./inversion; ./inversion pi
ordinary mutex: high-priority thread waited 501 ms for the lock
priority-inheritance mutex: high-priority thread waited 50 ms for the lock
```

With an ordinary mutex the high-priority thread waited about 500 ms, the whole of the medium thread's unrelated work, for a lock the low thread needed only 50 ms more to release. With **`PTHREAD_PRIO_INHERIT`** the low thread inherited the high thread's priority while holding the lock. The medium thread could not preempt it, so the high thread waited only the 50 ms the low thread needed. On Linux, priority-inheriting mutexes are implemented with PI futexes in the kernel. The symptom to recognise is a high-priority thread with sporadic latency spikes that match the run time of some unrelated, lower-priority work. Measure wake-up latency (`cyclictest` from rt-tests for the system as a whole) and look for locks shared across priority levels.

---

## 9. What the tools cost, and what to run

```sh
#!/bin/bash
# tcost.sh: time of the race-free mutex version of race.c (2 x 1,000,000 locked increments) under each thread checker
gcc -g -O1 -pthread -o race_o1 race.c
gcc -g -O1 -pthread -fsanitize=thread -o race_tsan race.c
t() { local s=$(date +%s.%N); "$@" > /dev/null 2>&1; echo "$(date +%s.%N) - $s" | bc; }
base=$(t ./race_o1 mutex)
printf "%-22s %6.2f s\n" "native" $base
for name in "ThreadSanitizer" "Helgrind" "DRD"; do
  case $name in
    ThreadSanitizer) d=$(t ./race_tsan mutex) ;;
    Helgrind) d=$(t valgrind --tool=helgrind ./race_o1 mutex) ;;
    DRD) d=$(t valgrind --tool=drd ./race_o1 mutex) ;;
  esac
  printf "%-22s %6.2f s  %5.0fx\n" "$name" $d $(echo "$d / $base" | bc -l)
done
```

```text
$ ./tcost.sh
native                   0.12 s
ThreadSanitizer          2.87 s     24x
Helgrind                13.85 s    116x
DRD                     18.43 s    154x
```

On this lock-heavy loop TSan cost about 20 to 25 times native, above its documented typical 5 to 15x because nearly every operation was a synchronisation call. Helgrind and DRD cost over 100 times. TSan also uses several times more memory, 5x plus about 1 MB per thread by its documentation.

| Tool | Rebuild | Finds | Cost here |
|---|---|---|---|
| ThreadSanitizer | Yes (not with ASan or MSan) | Races (happens-before), lock-order inversions, some API misuse; understands C11/C++11 atomics | ~20x |
| Helgrind | No | Races, lock-order violations, pthreads API misuse | ~100x+ |
| DRD | No | Races, some API misuse, lock hold times | ~150x |
| `gdb` stacks + owners | No | A deadlock that is happening now | Freezes the process briefly |
| Futex tracing, `perf lock`, `mutrace` | No | Contention | Low to moderate |
| Stress, injected delays, `rr --chaos` | No | Rare interleavings, so the failure happens | Varies |

For a CI pipeline: a TSan build of all tests that use threads, with `halt_on_error=1` and suppressions only for vetted third-party code; stress tests that run the concurrent paths thousands of times on several CPU counts; and, for code that ships on Arm, the same tests on Arm hardware.

```mermaid
flowchart TD
  S["concurrency symptom"] --> H{"process stuck?"}
  H -- "yes, no CPU used" --> D["deadlock or lost wake-up:<br/>ps -L, thread apply all bt, mutex owners, gcore"]
  H -- "yes, CPU busy" --> L["livelock or spin:<br/>sample stacks repeatedly, progress counters"]
  H -- no --> W{"wrong results?"}
  W -- yes --> T["TSan build of the tests (or Helgrind):<br/>data races; then atomicity review (check-then-act)"]
  T --> A{"only on Arm or another CPU?"}
  A -- yes --> O["memory ordering: relaxed where acquire/release needed"]
  W -- no --> P{"slow or latency spikes?"}
  P -- yes --> C["contention: futex waits, perf lock;<br/>RT latency: priority inversion, PI mutexes"]
```

---

## 10. Common mistakes

- **"It passed a thousand runs"** as proof of correctness: the race in section 6 passed 999 of 1000 runs on one CPU and failed most runs on two.
- **Fixing a race with `volatile` or a `printf`**: the flag loop works by accident and breaks with the next compiler or log cleanup.
- **Treating atomics as a correctness guarantee**: check-then-act on atomics oversold seats with no race report.
- **Using relaxed atomics to publish data** and testing only on x86.
- **Running TSan only on some tests**, or ignoring its exit status.
- **Combining TSan with ASan** in one build.
- **Restarting a hung process before taking stacks and a core.**
- **Locks taken in different orders** in different code paths, "because they never run together".
- **One global lock on a hot path**, then adding threads and getting slower.
- **Sharing a lock between real-time priorities** without priority inheritance.
- **Measuring contention with a tracer that dominates the run** (per-call uprobes slowed every lock call by tens of microseconds in an early attempt here); trace the contended path only.

---

## 11. Interview questions

**Q1. Define a data race. Why is it undefined behaviour rather than just a wrong value?**
Two accesses to the same location from different threads, at least one a write, at least one non-atomic, not ordered by happens-before. C11 and C++11 make it undefined so compilers can optimise single-threaded code freely; in the lab that let gcc load a flag once and spin forever at `-O2`.

**Q2. How does ThreadSanitizer detect a race?**
Each thread has a vector clock; synchronisation joins clocks (unlock publishes, lock acquires). Each 8 bytes of memory has shadow cells recording recent accesses (thread, clock, position, write). An access that conflicts with one not covered by the current clock is a race. It needs both accesses to occur, not the bad interleaving.

**Q3. What does TSan cost and what can't it be combined with?**
Typically 5 to 15x CPU and 5 to 10x memory; about 20x on the lab's lock-heavy loop. Not with ASan or MSan.

**Q4. Why can adding a `printf` make a race disappear?**
It changes timing (system call, stdout lock, cache), and as a call to an external function it forces the compiler to reload shared variables it might otherwise have hoisted; the flag loop terminated with a `printf` inside it and spun forever without.

**Q5. Is `volatile` enough for a flag shared between threads?**
No: it forces the access to happen but gives no atomicity and no ordering of other memory; use an atomic with release on the store and acquire on the load.

**Q6. How do you find a deadlock in a running process?**
`ps -L` (threads asleep in `futex_wait`, no CPU used), `gdb -p PID -batch -ex "thread apply all bt"`, read each blocked thread's mutex and its owner, find the cycle; take `gcore` before restarting.

**Q7. How do you find a deadlock before it happens?**
Lock-order graphs: TSan and Helgrind record "B taken while holding A" and report a cycle even in runs that did not deadlock, as in the lab; the kernel's lockdep does the same.

**Q8. How do you prevent deadlocks by design?**
A global lock order (with debug checks), taking multiple locks with `std::scoped_lock`, try-lock with back-off, fewer nested locks, no calls to unknown code while holding a lock.

**Q9. Your code is all atomics and TSan is clean. Can it be wrong?**
Yes: atomicity violations. In the lab check-then-act on an atomic counter oversold by one or two; the fix is a compare-and-swap loop or a lock around the pair.

**Q10. What reordering does x86 allow?**
A later load can complete before an earlier store to another address becomes visible (store buffering): the SB test showed both loads reading 0 in 2 to 7% of rounds; a `seq_cst` fence (`lock or` or `mfence`) prevents it. Loads are not reordered with loads, nor stores with stores.

**Q11. Why does code work on x86 and fail on Arm?**
Arm also reorders stores with stores and loads with loads, so message passing with plain or relaxed accesses can see the flag before the data; x86 hides it. Use release/acquire, which costs nothing extra on x86 and emits `stlr`/`ldar` on Arm.

**Q12. What are acquire and release?**
A release store makes all earlier memory operations of that thread visible to a thread whose acquire load reads the stored value; it creates the happens-before edge that makes publishing data safe.

**Q13. How do you make a rare race reproducible?**
Widen the window with an injected delay, vary CPU count and load (`taskset`, `stress-ng`), repeat and record the failure rate, use `rr --chaos` to record a failing run; or skip reproduction and run TSan, which reported the lab's race on the first run on one CPU.

**Q14. A race fails 1 in 1000 runs. How do you know your fix worked?**
Measure the failure rate under the conditions that produced it, before and after, with enough runs; better, widen the window so the old code fails almost always and show the fixed code never fails, and have TSan report nothing.

**Q15. How do you measure lock contention on Linux?**
Contended glibc mutexes call `futex(FUTEX_WAIT)`; count and time those (bpftrace on the futex tracepoints, `strace -c -f -e futex`), or `perf lock contention`, or `mutrace`; then shorten critical sections or shard.

**Q16. What is false sharing and how does it look?**
Independent variables in one cache line written by different CPUs; the line bounces between caches. Correct but slow; looks like poor scaling with no lock contention. Fix by padding or separating the data.

**Q17. What is priority inversion and how do you fix it?**
A high-priority thread waits for a lock held by a low-priority thread that a medium-priority thread preempts; in the lab the wait was 500 ms instead of 50. Priority inheritance (`PTHREAD_PRIO_INHERIT`, PI futexes) or priority ceiling, or not sharing locks across priority levels.

**Q18. Deadlock against livelock against starvation?**
Deadlock: threads blocked, no CPU. Livelock: threads busy reacting to each other, no progress. Starvation: some thread never gets the resource while others progress. Distinguish with CPU time and per-thread progress.

**Q19. What do Helgrind and DRD give you that TSan does not?**
No rebuild: they run any binary; Helgrind also reports pthreads API misuse in detail. The price is speed (over 100x in the lab) and serialised threads.

**Q20. How would you set up concurrency testing in CI?**
A TSan build of threaded tests with failure on any report, stress jobs that repeat concurrent tests many times at several CPU counts and under load, lock-order checking, and runs on the weakest memory model you ship on (Arm).

---

## 12. Scenarios and where to practise

All programs and scripts are in [`labs/race_hunt/`](labs/race_hunt/README.md). `inversion.c` and `contention.sh` need root.

**S1. "The service hangs about once a week."**
*Where to practise:* `deadlock.c` with `hang.sh`, DBG 03's `waitgraph.py`.
*Approach:* do not restart first; `ps -L` and CPU time to separate deadlock from livelock; all stacks and `gcore`; mutex owners and the cycle; then lock-order checking in CI with TSan so the inversion fails a test.

**S2. "A counter in our metrics is sometimes lower than the number of requests."**
*Where to practise:* `race.c`.
*Approach:* TSan on the tests; atomic increment or per-thread counters merged on read; explain why lost updates happen; check the reader side too.

**S3. "Works on our x86 servers, corrupts data on the new Arm boards."**
*Where to practise:* `litmus.c` and `flag.c`.
*Approach:* look for relaxed or plain flags publishing data, double-checked locking, hand-rolled lock-free code; acquire/release; TSan for the races underneath; test on Arm hardware; review `volatile` used as a synchronisation primitive.

**S4. "A test fails once in a thousand CI runs."**
*Where to practise:* `lazy.c` with `repeat.sh`.
*Approach:* run TSan first; otherwise reproduce by widening the window, varying CPUs and load, recording rates; `rr --chaos` where available; prove the fix by rate before and after.

**S5. "Adding threads made it slower."**
*Where to practise:* `contend.c` with `contention.sh`.
*Approach:* futex waits or `perf lock`; critical section size; sharding; false sharing; reader-writer locks; measure scaling at 1, 2, 4 and more threads.

**S6. "Our control loop misses its deadline when the logger is busy."**
*Where to practise:* `inversion.c`.
*Approach:* find locks shared between priorities (often a logging or allocator lock); priority inheritance; keep real-time threads off shared locks (lock-free queues to a lower-priority logger); measure latency with `cyclictest`.

**S7. "All our shared state is atomic, but bookings occasionally exceed capacity."**
*Where to practise:* `oversell.c`.
*Approach:* look for check-then-act and multi-variable invariants; compare-and-swap or a lock around the invariant; stress tests that assert the invariant, since race detectors are silent.

---

## 13. Strong answers (outlines)

**S1.** (1) Stacks and core before restart; (2) deadlock or livelock; (3) owners and cycle; (4) lock order and CI checking.
**S2.** (1) TSan; (2) atomic or sharded counters; (3) lost-update mechanics.
**S3.** (1) Relaxed or plain publication; (2) acquire/release; (3) TSan; (4) Arm tests; (5) `volatile` misuse.
**S4.** (1) TSan; (2) widen and vary; (3) rates; (4) `rr`; (5) proof by rate.
**S5.** (1) Measure waits; (2) critical sections; (3) sharding; (4) false sharing; (5) scaling curve.
**S6.** (1) Shared locks across priorities; (2) PI; (3) decouple; (4) measure latency.
**S7.** (1) Check-then-act; (2) CAS or lock; (3) invariant stress tests.

---

## 14. Cheat sheet

```text
DEFINITION  race = same location, different threads, >= 1 write, >= 1 non-atomic, no happens-before  => UB in C/C++
TSAN        -fsanitize=thread -g -O1 ; TSAN_OPTIONS=halt_on_error=1:second_deadlock_stack=1 ; exit status 66 on report
            5-15x CPU, 5-10x memory ; not with ASan or MSan ; finds races and lock-order inversions without the failure
VALGRIND    valgrind --tool=helgrind PROG | --tool=drd PROG   (no rebuild, 100x+ here)
HANG        ps -L -o tid,stat,wchan ; /proc/PID/task/*/stat fields 14,15 ; gdb -p PID -batch -ex "thread apply all bt"
            mutex owner: p m.__data.__owner (glibc) ; gcore PID before restart
ORDERING    x86 TSO: only store->load reordering (SB) ; Arm: also store->store, load->load (MP)
            publish: store(release) / load(acquire) ; SB: seq_cst or fence (x86: lock or / mfence ; Arm: dmb)
ATOMICITY   check-then-act on atomics is still a race of logic: CAS loop or lock around the pair
REPEAT      inject delay in the window ; taskset -c 0 / more CPUs ; stress-ng ; loop and count ; rr record --chaos
CONTENTION  futex(FUTEX_WAIT) = contended path ; bpftrace on syscalls:sys_enter_futex ; perf lock contention ; mutrace
            fix: shorter sections, shard per CPU/thread, RW locks, pad against false sharing
INVERSION   PTHREAD_PRIO_INHERIT (PI futex) ; or priority ceiling ; no locks shared across RT priorities ; cyclictest
```

| Symptom | First tool |
|---|---|
| Hung, no CPU | Stacks, owners, `gcore` |
| Hung, 100% CPU | Repeated stack samples (livelock, spin) |
| Wrong totals or corrupt state | TSan, then atomicity review |
| Only on Arm | Memory orders: acquire/release |
| Rare failure | TSan; widen the window; rates |
| Slower with more threads | Futex waits, `perf lock`, false sharing |
| RT deadline misses | Locks across priorities, PI |

---

## 15. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **Serebryany's TSan and MSan slides (LLVM developer meeting 2012)**: shadow cells of thread ID, epoch, position and write bit, 4 cells per 8 application bytes, happens-before.
- **The Go race detector talk** (TSan underneath, vector clocks updated at synchronisation).
- **The original ThreadSanitizer paper** (a Valgrind tool with a hybrid lockset and happens-before algorithm, later rewritten).
- **Clang's ThreadSanitizer documentation**: typical slowdown 5x to 15x, memory 5x to 10x, 5x plus about 1 MB per thread.
- **Valgrind's Helgrind manual**: pthreads API misuse, inconsistent lock orderings, data races, `ANNOTATE_*` macros.
- **Sewell et al.'s x86-TSO paper and Cambridge multicore notes and slides**: the SB test allowed on x86 as a consequence of store buffering, MP allowed and observed on Arm.
- **The TSO model description** (FIFO store buffer, store-load reordering only).
- **Glenn Reeves' account of the Mars Pathfinder priority inversion**, and a model-checking paper describing the same scenario.

**Run fresh for this tutorial** on a 2-CPU Linux 6.18 VM with `gcc` 13.3, glibc 2.39, Valgrind 3.22, `bpftrace` and `stress-ng`:

- every program and script shown;
- the TSan, Helgrind and DRD reports;
- the litmus tests;
- the failure-rate table;
- futex tracing;
- the priority inversion (as root, with `SCHED_FIFO`);
- the costs.

Rates, counts and timings change from run to run; the patterns did not across repeated runs.

Some outputs needed adjustments to the programs before they meant what they claim, and the text keeps those changes visible:

- the priority inversion program waits for each thread to be in position, because an early version sometimes measured nothing;
- the contention trace counts only futex waits, because per-call uprobes distorted every lock call.

**From memory, check before quoting:**

- that unlock and lock and thread create and join create happens-before edges in TSan's model;
- TSan's exit code 66;
- `exitcode` and `second_deadlock_stack` options;
- that `perf lock contention -b` needs BPF skeletons (this `perf` said so);
- `mutrace`;
- PI futexes;
- `cyclictest`;
- Arm `stlr`/`ldar` and `dmb`;
- that `std::scoped_lock` avoids deadlock;
- lockdep;
- the year of the Pathfinder event.

**Not run, and why:**

- `rr` and its chaos mode: the installed `rr` does not support this CPU model and the VM exposes no hardware counters;
- the Arm side of the litmus test: no Arm CPU here;
- `perf lock contention`: no BPF support built in;
- livelock: described, not built.

Earlier and later: [DBG 05](05_memory_bugs_sanitizers_and_valgrind.md); DBG 07 (debugging a live process without stopping it) is next in the [debugging plan](00_plan.md).
