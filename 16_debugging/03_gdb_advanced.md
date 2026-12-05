# DBG 03: gdb in depth: watchpoints, breakpoints that act, catchpoints, processes, threads, changing state, assembly and Python

*Part of the [debugging plan](00_plan.md) · You need: [DBG 02](02_gdb_fundamentals.md) (breakpoints, stepping, `print`, `x`, frames), [OS 03](../05_operating_systems/00_plan.md) (processes, `fork` and `exec`, signals) and [CO 07](../04_computer_organization/00_plan.md) (registers and the stack)*

DBG 02 covered the commands of an ordinary session: stop, step, look. This tutorial covers what you need when the ordinary session is not enough. The crash is a long way from the cause. The program forks, or runs eight threads. It is already running in production and must not be restarted. A breakpoint would fire a million times. Interviewers probe exactly this. "Memory is corrupted somewhere; how do you find who writes it?" "A service is hung; what do you type?" "Your breakpoint condition makes the program crawl; why?"

A weak answer names commands. A strong answer says what the debugger does underneath and what it costs:

- a watchpoint uses one of four debug registers and stops the CPU right after the write, free until it fires;
- a software watchpoint single-steps every instruction and is hundreds of times slower;
- a conditional breakpoint still traps on every hit, so each hit costs a few hundred microseconds;
- attaching uses `ptrace` and freezes every thread until you detach;
- in a deadlock, `thread apply all bt` plus each mutex's owner field gives you the cycle.

Each section here runs one feature on a small program written for it, and shows the output it produced. The programs are in section 1. The sessions were run as gdb scripts (`gdb -q -batch -x FILE`) so they can be repeated exactly. Two kinds of line were removed from the output: gdb's `libthread_db` start-up message, and warnings that glibc's own source files are not installed.

**By the end you can:**

- choose between hardware and software watchpoints, watch a heap address that outlives its pointer, filter a watchpoint with a condition, and use `rwatch` and `awatch`;
- say how many hardware watchpoints x86-64 has, what sizes they watch, and what happens when you ask for more;
- make breakpoints act without stopping (`commands`, `dprintf`) and know what each hit costs;
- stop on system calls, signals, `fork`, `exec` and C++ `throw`, and decide which signals stop the program with `handle`;
- follow a child process, keep both sides of a `fork` under control, and switch between inferiors;
- attach to a running process, read every thread's stack, find a deadlock from mutex owners, and control which threads run while you step;
- call functions, change variables, force a return, jump over code and roll back with `checkpoint`, knowing the side effects of each;
- work at instruction level with `disassemble`, `stepi`, `x/i $pc` and registers;
- print C++ containers through pretty printers, and see the raw structure when you need it;
- extend gdb in Python: a command that finds a deadlock cycle, and a breakpoint that decides in Python whether to stop.

---

## 1. The programs, and what gdb does underneath

| Program | What it does | Used in |
|---|---|---|
| `corrupt.c` | A `strcpy` overflows an 8-byte name into the next field of a heap object | Watchpoints (section 2) |
| `spin.c`, `many.c` | A loop that never touches a watched variable; five variables and a 64-byte array | Watchpoint cost and limits (section 2) |
| `hits.c` | A function called 20,000 times | Breakpoint commands, `dprintf`, cost per hit, Python breakpoint (sections 3 and 10) |
| `procs.c` | Opens a file, forks, the child runs `/bin/echo`, the parent raises `SIGUSR1` | Catchpoints, signals, processes (sections 4 and 5) |
| `deadlock.c` | Two threads take two mutexes in opposite orders | Attach, threads, Python command (sections 6 and 10) |
| `sched.c` | Two threads counting | Scheduler locking and non-stop mode (section 6) |
| `calc.c` | A validation function and a scale function | Calling, changing, returning, jumping, checkpoints, assembly (sections 7 and 8) |
| `stl.cpp` | A `std::vector`, a `std::map` and an exception | C++ (section 9) |

The two that carry the main stories:

```c
/* corrupt.c: a heap buffer overflow damages a neighbouring object; the crash comes much later */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct account { char owner[8]; long balance; };

static void set_owner(struct account *a, const char *name) {
    strcpy(a->owner, name);                 /* no length check: the bug */
}
static void deposit(struct account *a, long amount) { a->balance += amount; }

int main(void) {
    struct account *acct = malloc(sizeof *acct);
    acct->balance = 100;
    for (int day = 1; day <= 5; day++) {
        deposit(acct, 10);
        if (day == 3) set_owner(acct, "Bartholomew");   /* 12 bytes into an 8-byte field */
    }
    printf("owner %s balance %ld\n", acct->owner, acct->balance);
    free(acct);
    return 0;
}
```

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

All are built with `gcc -g -O0` (and `-pthread` or `g++` where needed), with `gcc` 13.3 and `gdb` 15.1 on Linux 6.18.

Everything below is built on one kernel interface. gdb controls the program (the **inferior**) through `ptrace`:

- it starts the program with tracing enabled, or **attaches** to one already running;
- the kernel stops the inferior and tells gdb whenever a signal arrives, a trap fires, a traced event happens (`fork`, `exec`, a system call), or a thread is created;
- while stopped, gdb reads and writes memory and registers, then resumes the threads it chooses.

Breakpoints are trap instructions written into the code. Hardware breakpoints and watchpoints are addresses loaded into the CPU's **debug registers**. A catchpoint is a `ptrace` event or a breakpoint in a runtime function (`__cxa_throw` for C++ exceptions).

```mermaid
flowchart LR
  gdb["gdb"] -- "ptrace: attach, read/write memory and registers,<br/>set debug registers, resume, single-step" --> k["Linux kernel"]
  k -- "stop notifications: SIGTRAP from int3,<br/>debug exception, signals, fork/exec/syscall events" --> gdb
  k <--> p["inferior process<br/>(all its threads)"]
```

---

## 2. Watchpoints: who changed this memory?

### 2.1 The bug: a crash far from its cause

`corrupt` prints a nonsense balance. Five deposits of 10 to a balance of 100 should give 150; it printed `owner Bartholo?ew balance 7824769`. The print statement is where the symptom shows. The write that caused it happened earlier, somewhere else. A **watchpoint** stops the program when the value at an address changes, at the instruction that changed it.

The first try: stop after the allocation, take the address of the field, and watch it with `watch -l` (`-location`). Without `-l`, gdb watches the **expression** `acct->balance`, which it re-evaluates in the scope where it was set. With `-l` it watches the **address** the expression has now. That is what you want for heap memory: the pointer can go out of scope and the memory still gets watched.

```text
set pagination off
set confirm off
break 15
run
print acct
print &acct->balance
watch -l acct->balance
info watchpoints
continue
continue
bt
continue
bt
info watchpoints
delete
continue
```

```text
$ gdb -q -batch -x w1.gdb ./corrupt
Breakpoint 1 at 0x1217: file corrupt.c, line 15.

Breakpoint 1, main () at corrupt.c:15
15          acct->balance = 100;
$1 = (struct account *) 0x5555555592a0
$2 = (long *) 0x5555555592a8
Hardware watchpoint 2: -location acct->balance
Num     Type           Disp Enb Address            What
2       hw watchpoint  keep y                      -location acct->balance

Hardware watchpoint 2: -location acct->balance

Old value = 0
New value = 100
main () at corrupt.c:16
16          for (int day = 1; day <= 5; day++) {

Hardware watchpoint 2: -location acct->balance

Old value = 100
New value = 110
deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
11      static void deposit(struct account *a, long amount) { a->balance += amount; }
#0  deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
#1  0x000055555555523d in main () at corrupt.c:17

Hardware watchpoint 2: -location acct->balance

Old value = 110
New value = 120
deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
11      static void deposit(struct account *a, long amount) { a->balance += amount; }
#0  deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
#1  0x000055555555523d in main () at corrupt.c:17
Num     Type           Disp Enb Address            What
2       hw watchpoint  keep y                      -location acct->balance
        breakpoint already hit 3 times
[Inferior 1 (process 2228) exited normally]
grep: (standard input): binary file matches
```

It works but it is noisy. Every legitimate write stops the program: the initial assignment and then each deposit. After three such stops the script gave up, deleted the watchpoint and let the program finish, without ever reaching the culprit. Real code writes a balance thousands of times.

### 2.2 A watchpoint that ignores the expected writers

A watchpoint takes a condition like a breakpoint. Here the condition says "do not stop when the writer is `deposit`". It uses gdb's convenience function `$_any_caller_matches(regex, frames)`, which tests the function names from frame 0 up to the given depth.

```text
set pagination off
set confirm off
break 15
run
watch -l acct->balance
condition 2 !$_any_caller_matches("^deposit$", 0)
continue
continue
bt
frame 2
print/x acct->balance
x/16xb acct
print acct->owner
```

```text
$ gdb -q -batch -x w2.gdb ./corrupt
Breakpoint 1 at 0x1217: file corrupt.c, line 15.

Breakpoint 1, main () at corrupt.c:15
15          acct->balance = 100;
Hardware watchpoint 2: -location acct->balance

Hardware watchpoint 2: -location acct->balance

Old value = 0
New value = 100
main () at corrupt.c:16
16          for (int day = 1; day <= 5; day++) {

Hardware watchpoint 2: -location acct->balance

Old value = 130
New value = 7824749
__strcpy_evex () at ../sysdeps/x86_64/multiarch/strcpy-evex.S:225
#0  __strcpy_evex () at ../sysdeps/x86_64/multiarch/strcpy-evex.S:225
#1  0x00005555555551d0 in set_owner (a=0x5555555592a0, name=0x555555556004 "Bartholomew") at corrupt.c:9
#2  0x0000555555555259 in main () at corrupt.c:18
#2  0x0000555555555259 in main () at corrupt.c:18
18              if (day == 3) set_owner(acct, "Bartholomew");   /* 12 bytes into an 8-byte field */
$1 = 0x77656d
0x5555555592a0: 0x42    0x61    0x72    0x74    0x68    0x6f    0x6c    0x6f
0x5555555592a8: 0x6d    0x65    0x77    0x00    0x00    0x00    0x00    0x00
$2 = "Bartholo"
```

Now the second stop is the bug:

- **The writer was `strcpy`**, called from `set_owner` at line 9, called from `main` at line 18 (the stop is inside glibc's `strcpy-evex.S`, the AVX-512 variant chosen at run time). The `bt` points straight at the line with the unchecked copy.
- **The new value explains the symptom.** 7824749 is `0x77656d`, the bytes `m`, `e`, `w`: "Bartholomew" is 11 characters plus a terminator, so 4 bytes ran past the 8-byte `owner` field into `balance`. The `x/16xb` dump shows them. The later deposits added 20, which is why the final balance was 7824769.
- **The watchpoint stopped after the write**, on the instruction after the store. Data watchpoints on x86 are traps, not faults: the old value is already gone, which is why gdb keeps its own copy to print `Old value`.

This is the standard method for memory corruption: find a value that ends up wrong, watch its address from a point where it is still right, and filter out the legitimate writers. AddressSanitizer would have caught this overflow at the `strcpy` directly ([DBG 05](00_plan.md)). The watchpoint is what you use when you cannot rebuild, or when the bad write is a logic error rather than an out-of-bounds one.

### 2.3 Reads and all accesses: `rwatch` and `awatch`

`rwatch` stops when the location is **read**, and `awatch` on any **access**, read or write. They exist only as hardware watchpoints, since software cannot see a read. Here the address is kept in a convenience variable, so the watchpoints can be set again from any frame:

```text
set pagination off
set confirm off
break 15
run
set $bal = &acct->balance
rwatch *$bal
continue
delete
awatch *$bal
continue
continue
info watchpoints
```

```text
$ gdb -q -batch -x w3.gdb ./corrupt
Breakpoint 1 at 0x1217: file corrupt.c, line 15.

Breakpoint 1, main () at corrupt.c:15
15          acct->balance = 100;
Hardware read watchpoint 2: *$bal

Hardware read watchpoint 2: *$bal

Value = 100
deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
11      static void deposit(struct account *a, long amount) { a->balance += amount; }
Hardware access (read/write) watchpoint 3: *$bal

Hardware access (read/write) watchpoint 3: *$bal

Old value = 100
New value = 110
deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
11      static void deposit(struct account *a, long amount) { a->balance += amount; }

Hardware access (read/write) watchpoint 3: *$bal

Value = 110
deposit (a=0x5555555592a0, amount=10) at corrupt.c:11
11      static void deposit(struct account *a, long amount) { a->balance += amount; }
Num     Type           Disp Enb Address            What
3       acc watchpoint keep y                      *$bal
        breakpoint already hit 2 times
```

`a->balance += amount` reads and then writes, so the access watchpoint stopped twice for one statement: `Old value`/`New value` for the write, `Value` for the next read. The read watchpoint is how you answer "who still uses this field I want to remove?" or "who reads this freed buffer?".

### 2.4 Hardware against software, and the limits

On x86-64 the CPU has four **debug address registers**, DR0 to DR3. A control register, DR7, enables each one and sets what it watches and how long it is. Each can watch 1, 2, 4 or 8 bytes, aligned to their size, for write, read-or-write, or execution. When an access matches, the CPU raises a debug exception after the instruction completes, the kernel turns it into `SIGTRAP`, and gdb reads DR6 to see which register fired. The process runs at full speed until then. The same four registers are shared with `hbreak` hardware breakpoints.

When gdb cannot use hardware (the region is too big, the target has no support, or you turn it off with `set can-use-hw-watchpoints 0`), it falls back to a **software watchpoint**. It single-steps the program, one instruction at a time, and compares the value after each. The script runs `spin` with a watchpoint on a variable it never writes:

```sh
#!/bin/sh
# timewatch.sh: run spin under gdb with a watchpoint on a variable it never writes, hardware against software
for n in 2000 20000; do
  for hw in 1 0; do
    t0=$(date +%s.%N)
    gdb -q -batch -ex "set can-use-hw-watchpoints $hw" -ex 'break main' -ex run -ex 'watch flag' -ex continue \
        --args ./spin $n > /tmp/o_$hw 2>&1
    t1=$(date +%s.%N)
    printf "%6d iterations  %-22s %6.2f s\n" $n "$(grep -o '^[A-Za-z]* *[Ww]atchpoint 2' /tmp/o_$hw | head -1)" $(echo "$t1 - $t0" | bc)
  done
done
t0=$(date +%s.%N); ./spin 20000 >/dev/null; t1=$(date +%s.%N)
printf "%6d iterations  %-22s %6.3f s\n" 20000 "no debugger" $(echo "$t1 - $t0" | bc)
```

```text
$ ./timewatch.sh
  2000 iterations  Hardware watchpoint 2    0.14 s
  2000 iterations  Watchpoint 2             1.86 s
 20000 iterations  Hardware watchpoint 2    0.16 s
 20000 iterations  Watchpoint 2            12.86 s
 20000 iterations  no debugger             0.003 s
```

With hardware the time stayed about 0.15 s whatever the loop length: that is gdb's start-up. With software it grew with the work done: 11 to 13 s over several runs, for a loop that runs in 2 ms without a debugger. That is a slowdown of several thousand times. gdb prints `Hardware watchpoint` or `Watchpoint`; **read which one you got**.

The limits, run:

```text
$ gdb -q -batch -x w4.gdb ./many         # five 8-byte variables
Breakpoint 1 at 0x1131: file many.c, line 4.

Breakpoint 1, main () at many.c:4
4       int main(void) { v1 = 1; v2 = 2; v3 = 3; v4 = 4; v5 = 5; big[40] = 1; return 0; }
Hardware watchpoint 2: v1
Hardware watchpoint 3: v2
Hardware watchpoint 4: v3
Hardware watchpoint 5: v4
Hardware watchpoint 6: v5
Warning:
Could not insert hardware watchpoint 6.
Could not insert hardware breakpoints:
You may have requested too many hardware breakpoints/watchpoints.

w4.gdb:9: Error in sourced command file:
Command aborted.
```

```text
$ gdb -q -batch -x w5.gdb ./many         # a 64-byte array, and one byte of it
Breakpoint 1 at 0x1131: file many.c, line 4.

Breakpoint 1, main () at many.c:4
4       int main(void) { v1 = 1; v2 = 2; v3 = 3; v4 = 4; v5 = 5; big[40] = 1; return 0; }
Watchpoint 2: big
Hardware watchpoint 3: big[40]
Num     Type           Disp Enb Address            What
2       watchpoint     keep y                      big
3       hw watchpoint  keep y                      big[40]
```

- **Four at a time.** The fifth watchpoint was accepted when it was set, but inserting it failed when the program resumed. gdb only loads debug registers on resume, so the error comes at `continue`, not at `watch`.
- **Size decides the kind.** A 64-byte array cannot fit in four 8-byte registers, so gdb silently made a software watchpoint. Watching one element is a hardware watchpoint. Watch the smallest thing that will change.
- **Scope.** A watchpoint on a local without `-l` ends with the function:

```text
$ gdb -q -batch -x sc.gdb --args ./calc 50
Breakpoint 1 at 0x11a8: file calc.c, line 6.

Breakpoint 1, scale (x=50) at calc.c:6
6       static int scale(int x) { int r = x * 3; return r + 1; }
Hardware watchpoint 2: r

Hardware watchpoint 2: r

Old value = 50
New value = 150
scale (x=50) at calc.c:6
6       static int scale(int x) { int r = x * 3; return r + 1; }

Watchpoint 2 deleted because the program has left the block in
which its expression is valid.
0x0000555555555231 in main (argc=2, argv=0x7fffffff9958) at calc.c:10
10          printf("scaled %d, checks %d\n", scale(input), checks);
```

The `Old value = 50` is whatever was on the stack before `r` was assigned, not a meaningful value. When `scale` returned, gdb deleted the watchpoint, because the expression `r` no longer means anything.

```mermaid
flowchart TD
  A["watch EXPR"] --> B{"fits in a free debug register?<br/>(1, 2, 4, 8 bytes, aligned; 4 registers)"}
  B -- yes --> C["hardware watchpoint:<br/>program runs at full speed,<br/>CPU traps after the access"]
  B -- "no, or can-use-hw-watchpoints 0" --> D["software watchpoint:<br/>gdb single-steps every instruction<br/>and compares the value"]
  C --> E{"-l / -location?"}
  D --> E
  E -- yes --> F["watches the address:<br/>survives leaving the scope"]
  E -- no --> G["watches the expression:<br/>deleted when its scope ends"]
```

---

## 3. Breakpoints that act instead of stopping

### 3.1 `commands` and `dprintf`

A breakpoint can carry a list of commands to run when it is hit. With `silent` first and `continue` last, the breakpoint becomes a **probe**: it logs and the program goes on. `dprintf` is the same thing packaged as one command: a breakpoint whose action is a formatted print. Both accept conditions.

```text
set pagination off
break score if id % 5000 == 0
commands
  silent
  printf "score(id=%d, weight=%d)\n", id, weight
  bt 2
  continue
end
dprintf score,"last call: id=%d weight=%d\n", id, weight
condition 2 id == 19999
run
info breakpoints
```

```text
$ gdb -q -batch -x b1.gdb --args ./hits 20000
Breakpoint 1 at 0x1177: file hits.c, line 4.
Dprintf 2 at 0x1177: file hits.c, line 4.
score(id=0, weight=0)
#0  score (id=0, weight=0) at hits.c:4
#1  0x000055555555522b in main (argc=2, argv=0x7fffffff9958) at hits.c:8
score(id=5000, weight=2)
#0  score (id=5000, weight=2) at hits.c:4
#1  0x000055555555522b in main (argc=2, argv=0x7fffffff9958) at hits.c:8
score(id=10000, weight=1)
#0  score (id=10000, weight=1) at hits.c:4
#1  0x000055555555522b in main (argc=2, argv=0x7fffffff9958) at hits.c:8
score(id=15000, weight=0)
#0  score (id=15000, weight=0) at hits.c:4
#1  0x000055555555522b in main (argc=2, argv=0x7fffffff9958) at hits.c:8
last call: id=19999 weight=1
total 119996
[Inferior 1 (process 2350) exited normally]
Num     Type           Disp Enb Address            What
1       breakpoint     keep y   0x0000555555555177 in score at hits.c:4
        stop only if id % 5000 == 0
        breakpoint already hit 4 times
        silent
        printf "score(id=%d, weight=%d)\n", id, weight
        bt 2
        continue
2       dprintf        keep y   0x0000555555555177 in score at hits.c:4
        stop only if id == 19999
        breakpoint already hit 1 time
        printf "last call: id=%d weight=%d\n", id, weight
```

Two details matter. `info breakpoints` shows the hit count as **4**: the count is of hits whose condition was true, not of traps taken. And a `dprintf` placed on a `for` line can surprise you. The address gdb picks for a line is the first instruction of that line, which for a `for` statement may be the initialisation that runs once. An earlier version of this script put the `dprintf` on line 8 and it never printed. Put probes on function entries, or check the address with `info line`.

### 3.2 What each hit costs

A conditional breakpoint looks free when the condition is almost never true. It is not:

```sh
#!/bin/sh
# costhit.sh: what a conditional breakpoint costs when its condition is almost always false
n=20000
t0=$(date +%s.%N); ./hits $n >/dev/null; t1=$(date +%s.%N)
printf "no debugger                          %6.3f s\n" $(echo "$t1 - $t0" | bc)
t0=$(date +%s.%N); gdb -q -batch -ex run --args ./hits $n >/dev/null 2>&1; t1=$(date +%s.%N)
printf "under gdb, no breakpoint             %6.3f s\n" $(echo "$t1 - $t0" | bc)
t0=$(date +%s.%N); gdb -q -batch -ex 'break score if id == -1' -ex run --args ./hits $n >/dev/null 2>&1; t1=$(date +%s.%N)
d=$(echo "$t1 - $t0" | bc)
printf "break score if id == -1 (%d hits)  %6.3f s, about %.0f us per hit\n" $n $d $(echo "$d * 1000000 / $n" | bc -l)
```

```text
$ ./costhit.sh
no debugger                           0.003 s
under gdb, no breakpoint              0.153 s
break score if id == -1 (20000 hits)   4.046 s, about 202 us per hit
```

Every call to `score` still executed the trap instruction. Each one meant a switch into the kernel, a stop, a notification to gdb, evaluation of the condition in gdb, a step over the original instruction and a resume. About 180 to 200 µs per hit on this VM, depending on the run. That cost is why the earlier attempt to run 1,000,000 calls with a conditional breakpoint was abandoned after two minutes.

The ways out:

- `ignore N COUNT`, which gdb also counts per trap, so it does not help much;
- move the breakpoint to a place that runs less often;
- put the check in the code temporarily: `if (id == 19999) raise(SIGTRAP);`;
- for production-like rates, use a tracing tool that runs the check in the kernel: uprobes with `perf` or `bpftrace` ([DBG 07](00_plan.md), [LX 05](../06_linux/00_plan.md)).

gdb can also run `dprintf` through the inferior's own `printf` (`set dprintf-style call`), which avoids gdb formatting but not the trap.

---

## 4. Catchpoints and signals

A **catchpoint** stops on an event rather than at an address. The program stops at a `main` breakpoint first, so the dynamic loader's own `openat` calls (it opens `ld.so.cache` and `libc.so.6` before `main`) do not fill the log:

```text
set pagination off
break main
run
catch syscall openat
catch signal SIGUSR1
catch fork
catch exec
continue
print (char *)$rsi
continue
print $rax
continue
continue
continue
info inferiors
```

```text
$ gdb -q -batch -x k1.gdb ./procs
Breakpoint 1 at 0x12cd: file procs.c, line 9.

Breakpoint 1, main () at procs.c:9
9       int main(void) {
Catchpoint 2 (syscall 'openat' [257])
Catchpoint 3 (signal SIGUSR1)
Catchpoint 4 (fork)
Catchpoint 5 (exec)

Catchpoint 2 (call to syscall openat), 0x00007ffff7d1b445 in __libc_open64 (file=0x555555556008 "/etc/hostname", oflag=0) at ../sysdeps/unix/sysv/linux/open64.c:41
$1 = 0x555555556008 "/etc/hostname"

Catchpoint 2 (returned from syscall openat), 0x00007ffff7d1b445 in __libc_open64 (file=0x555555556008 "/etc/hostname", oflag=0) at ../sysdeps/unix/sysv/linux/open64.c:41
41      in ../sysdeps/unix/sysv/linux/open64.c
$2 = 3
read 3 bytes

Catchpoint 4 (forked process 2398), arch_fork (ctid=0x7ffff7fa7a10) at ../sysdeps/unix/sysv/linux/arch-fork.h:50
[Detaching after fork from child process 2398]

Catchpoint 3 (signal SIGUSR1), __pthread_kill_implementation (no_tid=0, signo=10, threadid=<optimized out>) at ./nptl/pthread_kill.c:44
child says hi
parent: got=1, child exit 0
[Inferior 1 (process 2395) exited normally]
  Num  Description       Connection           Executable
* 1    <null>                                 /home/claude/dbg03/prog/procs
```

- **`catch syscall NAME`** stops twice per call: on entry, where the arguments are in the registers (on x86-64 `openat` has the path in `rsi`), and on return, where `rax` holds the result (file descriptor 3). Note the names: the C library's `open` uses the `openat` system call, so `catch syscall open` would catch nothing. Use `strace` to learn the real names first ([DBG 07](00_plan.md)).
- **`catch fork`** stopped in the parent inside `arch_fork`. With the default settings gdb then **detached the child**, which is why `catch exec` never fired: the `exec` happened in a process gdb no longer traced.
- **`catch signal SIGUSR1`** stopped where the signal was generated, here inside `raise` (`pthread_kill`). `catch signal` and `handle SIGNAL stop` differ: a catchpoint is a numbered stop you can give conditions and commands to.

Other catchpoints: `catch throw`, `catch catch` and `catch rethrow` for C++ exceptions (section 9), `catch load` and `catch unload` for shared libraries, and `catch syscall` with a group such as `group:network`.

**Signals.** When the inferior receives a signal, gdb decides, per signal, whether to stop, whether to print, and whether to pass the signal on to the program (`info signals`, `handle`). The defaults are sensible for crashes: `SIGSEGV` stops. They are a nuisance for programs that use signals for normal work. A garbage collector uses `SIGSEGV` or `SIGUSR1`, a runtime uses `SIGPIPE`, a timer uses `SIGALRM`, and stopping on each makes the program impossible to debug. `handle SIGUSR1 nostop noprint pass` lets the signal through untouched (section 5 uses it). `handle SIGINT nopass` keeps Ctrl-C for gdb. Remember that a signal gdb stops on is still delivered when you continue, unless you `signal 0` or set `nopass`.

---

## 5. Several processes: `fork`, `exec` and inferiors

By default gdb follows the parent after a `fork` and detaches the child, which runs freely. Two settings change that:

- `set follow-fork-mode child` follows the child instead;
- `set detach-on-fork off` keeps **both** under control: the one not followed is held stopped.

Each process is an **inferior** with its own number. `info inferiors` lists them and `inferior N` switches.

```text
set pagination off
info signals SIGUSR1
handle SIGUSR1 nostop noprint pass
set detach-on-fork off
set follow-fork-mode child
catch exec
run
info inferiors
bt 1
continue
info inferiors
inferior 1
bt 3
continue
```

```text
$ gdb -q -batch -x k2.gdb ./procs
Signal        Stop      Print   Pass to program Description
SIGUSR1       Yes       Yes     Yes             User defined signal 1
Catchpoint 1 (exec)
read 3 bytes
[Attaching after Thread 0x7ffff7fa7740 (LWP 2405) fork to child process 2408]
[New inferior 2 (process 2408)]
process 2408 is executing new program: /usr/bin/echo
[Switching to process 2408]

Thread 2.1 "echo" hit Catchpoint 1 (exec'd /usr/bin/echo), 0x00007ffff7fe4540 in _start () from /lib64/ld-linux-x86-64.so.2
  Num  Description       Connection           Executable
  1    process 2405      1 (native)           /home/claude/dbg03/prog/procs
* 2    process 2408      1 (native)           /usr/bin/echo
#0  0x00007ffff7fe4540 in _start () from /lib64/ld-linux-x86-64.so.2
child says hi
[Inferior 2 (process 2408) exited normally]
  Num  Description       Connection           Executable
  1    process 2405      1 (native)           /home/claude/dbg03/prog/procs
* 2    <null>                                 /usr/bin/echo
[Switching to inferior 1 [process 2405] (/home/claude/dbg03/prog/procs)]
[Switching to thread 1.1 (Thread 0x7ffff7fa7740 (LWP 2405))]
#0  arch_fork (ctid=0x7ffff7fa7a10) at ../sysdeps/unix/sysv/linux/arch-fork.h:50
#0  arch_fork (ctid=0x7ffff7fa7a10) at ../sysdeps/unix/sysv/linux/arch-fork.h:50
#1  __GI__Fork () at ../sysdeps/nptl/_Fork.c:25
#2  0x00007ffff7cf40b2 in __libc_fork () at ./posix/fork.c:74
parent: got=1, child exit 0
[Inferior 1 (process 2405) exited normally]
```

What the run shows:

- **`handle SIGUSR1 nostop noprint pass`**: the parent's `raise(SIGUSR1)` went to its handler without a stop (it printed `got=1`).
- **gdb followed the child** (process 2 in gdb's numbering) and stopped at its `exec`, in the dynamic loader's `_start` of `/usr/bin/echo`. Breakpoints on the new program can now be set. `set follow-exec-mode new` would keep the old program as a separate inferior.
- **The parent stayed stopped inside `fork`** until we switched to inferior 1 and continued it. With `detach-on-fork off` the process you are not looking at waits for you. That is useful, and it is also how a debugging session deadlocks a pipeline, because the parent never reads its child's output.

For a server that forks a worker per request, the usual recipe is `set follow-fork-mode child`, `set detach-on-fork on`, and a breakpoint in the worker's code. Or attach to the worker after it starts (section 6).

```mermaid
flowchart TD
  F["inferior calls fork()"] --> M{"follow-fork-mode"}
  M -- "parent (default)" --> P["gdb stays with the parent"]
  M -- child --> C["gdb follows the child"]
  P --> D{"detach-on-fork"}
  C --> D
  D -- "on (default)" --> X["the other process is detached<br/>and runs freely"]
  D -- off --> Y["the other process is kept,<br/>held stopped as another inferior<br/>(info inferiors, inferior N)"]
```

---

## 6. Running processes and threads

### 6.1 Attach, look, detach

`gdb -p PID` attaches to a running process with `ptrace(PTRACE_ATTACH)` (or `PTRACE_SEIZE`), which **stops every thread**. When you are done, `detach` lets it run on. Quitting gdb also detaches. Attaching needs permission:

- the same user, and on distributions with the Yama module, `/proc/sys/kernel/yama/ptrace_scope` set to 0, or root, or `CAP_SYS_PTRACE`;
- in containers, the capability and a seccomp profile that allows `ptrace`;
- the process must not already be traced by another debugger or by `strace`.

This VM's kernel has no Yama, so a plain attach worked.

`deadlock` printed its PID and hung. Attaching:

```text
set pagination off
info threads
thread apply all bt
thread 2
frame 3
print a
print a.__data.__owner
print b.__data.__owner
detach
```

```text
$ ./deadlock & gdb -q -batch -p $! -x d1.gdb
0x00007f2e50698e51 in __futex_abstimed_wait_common64 (private=128, cancel=true, abstime=0x0, op=265, expected=2412, futex_word=0x7f2e505ff990) at ./nptl/futex-internal.c:57

  Id   Target Id                                   Frame
* 1    Thread 0x7f2e508b0740 (LWP 2410) "deadlock" 0x00007f2e50698e51 in __futex_abstimed_wait_common64 (private=128, cancel=true, abstime=0x0, op=265, expected=2412, futex_word=0x7f2e505ff990) at ./nptl/futex-internal.c:57
  2    Thread 0x7f2e4fdfe6c0 (LWP 2413) "deadlock" futex_wait (private=0, expected=2, futex_word=0x563220f16040 <a>) at ../sysdeps/nptl/futex-internal.h:146
  3    Thread 0x7f2e505ff6c0 (LWP 2412) "deadlock" futex_wait (private=0, expected=2, futex_word=0x563220f16080 <b>) at ../sysdeps/nptl/futex-internal.h:146

Thread 3 (Thread 0x7f2e505ff6c0 (LWP 2412) "deadlock"):
#0  futex_wait (private=0, expected=2, futex_word=0x563220f16080 <b>) at ../sysdeps/nptl/futex-internal.h:146
#1  __GI___lll_lock_wait (futex=futex@entry=0x563220f16080 <b>, private=0) at ./nptl/lowlevellock.c:49
#2  0x00007f2e506a01e1 in lll_mutex_lock_optimized (mutex=0x563220f16080 <b>) at ./nptl/pthread_mutex_lock.c:48
#3  ___pthread_mutex_lock (mutex=0x563220f16080 <b>) at ./nptl/pthread_mutex_lock.c:93
#4  0x0000563220f132a1 in transfer_ab (x=0x0) at deadlock.c:7
#5  0x00007f2e5069cb84 in start_thread (arg=<optimized out>) at ./nptl/pthread_create.c:447
#6  0x00007f2e50729ecc in clone3 () at ../sysdeps/unix/sysv/linux/x86_64/clone3.S:78

Thread 2 (Thread 0x7f2e4fdfe6c0 (LWP 2413) "deadlock"):
#0  futex_wait (private=0, expected=2, futex_word=0x563220f16040 <a>) at ../sysdeps/nptl/futex-internal.h:146
#1  __GI___lll_lock_wait (futex=futex@entry=0x563220f16040 <a>, private=0) at ./nptl/lowlevellock.c:49
#2  0x00007f2e506a01e1 in lll_mutex_lock_optimized (mutex=0x563220f16040 <a>) at ./nptl/pthread_mutex_lock.c:48
#3  ___pthread_mutex_lock (mutex=0x563220f16040 <a>) at ./nptl/pthread_mutex_lock.c:93
#4  0x0000563220f132fe in transfer_ba (x=0x0) at deadlock.c:10
#5  0x00007f2e5069cb84 in start_thread (arg=<optimized out>) at ./nptl/pthread_create.c:447
#6  0x00007f2e50729ecc in clone3 () at ../sysdeps/unix/sysv/linux/x86_64/clone3.S:78

Thread 1 (Thread 0x7f2e508b0740 (LWP 2410) "deadlock"):
#0  0x00007f2e50698e51 in __futex_abstimed_wait_common64 (private=128, cancel=true, abstime=0x0, op=265, expected=2412, futex_word=0x7f2e505ff990) at ./nptl/futex-internal.c:57
#1  __futex_abstimed_wait_common (cancel=true, private=128, abstime=0x0, clockid=0, expected=2412, futex_word=0x7f2e505ff990) at ./nptl/futex-internal.c:87
#2  __GI___futex_abstimed_wait_cancelable64 (futex_word=futex_word@entry=0x7f2e505ff990, expected=2412, clockid=clockid@entry=0, abstime=abstime@entry=0x0, private=private@entry=128) at ./nptl/futex-internal.c:139
#3  0x00007f2e5069e883 in __pthread_clockjoin_ex (threadid=139836893689536, thread_return=0x0, clockid=0, abstime=0x0, block=<optimized out>) at ./nptl/pthread_join_common.c:102
#4  0x0000563220f133b3 in main () at deadlock.c:16
[Switching to thread 2 (Thread 0x7f2e4fdfe6c0 (LWP 2413))]
#0  futex_wait (private=0, expected=2, futex_word=0x563220f16040 <a>) at ../sysdeps/nptl/futex-internal.h:146
#3  ___pthread_mutex_lock (mutex=0x563220f16040 <a>) at ./nptl/pthread_mutex_lock.c:93
$1 = {__data = {__lock = 2, __count = 0, __owner = 2412, __nusers = 1, __kind = 0, __spins = 0, __elision = 0, __list = {__prev = 0x0, __next = 0x0}}, __size = "\002\000\000\000\000\000\000\000l\t\000\000\001", '\000' <repeats 26 times>, __align = 2}
$2 = 2412
$3 = 2413
[Inferior 1 (process 2410) detached]
```

How to read a hang:

1. **`info threads`**: three threads. The main thread is in `pthread_join`; threads 2 and 3 are both in `futex_wait`, which is where a thread blocked on a contended mutex sleeps. The `futex_word` argument already names the mutexes: `<a>` and `<b>`.
2. **`thread apply all bt`** (the one command to remember for a hang): thread 3 is in `transfer_ab` at line 7, waiting for `b`; thread 2 is in `transfer_ba` at line 10, waiting for `a`.
3. **The owner field** of glibc's mutex (`__data.__owner`, the LWP id of the holder, an internal field from memory, so it can change between glibc versions): `a` is held by the LWP that thread 3 runs on, and `b` by thread 2's. Each waits for a lock the other holds: a **cycle** in the wait-for graph, which is a deadlock.
4. **`detach`**: the process was left as it was (`ps` would show it still in state `Sl`), still deadlocked, for someone else to look at, or for a core dump with `gcore`.

```mermaid
flowchart LR
  T3["thread LWP x<br/>transfer_ab, line 7"] -- "holds" --> A["mutex a"]
  T3 -- "waits for" --> B["mutex b"]
  T2["thread LWP y<br/>transfer_ba, line 10"] -- "holds" --> B
  T2 -- "waits for" --> A
```

The fix is a lock order (always `a` before `b`) or a try-lock with back-off; [DBG 06](00_plan.md) covers deadlocks and ThreadSanitizer in depth. Section 10 turns steps 2 and 3 into a gdb command.

### 6.2 Who runs while you step? Scheduler locking

In gdb's default **all-stop mode**, when the program stops, every thread stops, and when you resume, every thread resumes, **including when you `next` one thread**. So other threads run, and can change shared data or hit breakpoints, while you step. `set scheduler-locking` controls this:

- `off`: any thread may run;
- `on`: only the current thread runs;
- `step`: the current thread alone while stepping, all threads on `continue`;
- `replay`: like `off` normally and like `on` when replaying a recording. This is the default in gdb 15.

`sched` has two threads counting. Thread 0 waits until thread 1 has counted to a million, so both are running when thread 0 stops:

```text
set pagination off
break 8 if id == 0
run
delete
print count
set $c1 = count[1]
set scheduler-locking off
next
next
next
next
printf "scheduler-locking off: thread 1 advanced by %ld during four next commands\n", count[1] - $c1
set $c1 = count[1]
set scheduler-locking on
next
next
next
next
printf "scheduler-locking on:  thread 1 advanced by %ld during four next commands\n", count[1] - $c1
info threads
kill
```

```text
$ gdb -q -batch -x s1.gdb ./sched
Breakpoint 1 at 0x11d4: file sched.c, line 8.
[Switching to Thread 0x7ffff7bff6c0 (LWP 2431)]

Thread 2 "sched" hit Breakpoint 1, work (arg=0x0) at sched.c:8
8           for (long i = 0; i < 300000000; i++)
$1 = {0, 1198042}
9               count[id]++;
8           for (long i = 0; i < 300000000; i++)
9               count[id]++;
8           for (long i = 0; i < 300000000; i++)
scheduler-locking off: thread 1 advanced by 4026765 during four next commands
9               count[id]++;
8           for (long i = 0; i < 300000000; i++)
9               count[id]++;
8           for (long i = 0; i < 300000000; i++)
scheduler-locking on:  thread 1 advanced by 0 during four next commands
  Id   Target Id                                Frame
  1    Thread 0x7ffff7fa7740 (LWP 2428) "sched" 0x00007ffff7c98e51 in __futex_abstimed_wait_common64 (private=128, cancel=true, abstime=0x0, op=265, expected=2431, futex_word=0x7ffff7bff990) at ./nptl/futex-internal.c:57
* 2    Thread 0x7ffff7bff6c0 (LWP 2431) "sched" work (arg=0x0) at sched.c:8
  3    Thread 0x7ffff73fe6c0 (LWP 2432) "sched" work (arg=0x1) at sched.c:9
Kill the program being debugged? (y or n) [answered Y; input not from terminal]
[Inferior 1 (process 2428) killed]
```

With locking off, thread 1 counted on by millions during four one-line steps of thread 0 (between about 0.9 and 4 million across runs; this run is shown). With locking on, it did not move. Use `on` or `step` to reason about one thread without interference. Do not leave it `on` while continuing a program whose other threads must make progress, or a thread that waits for another will hang.

### 6.3 Non-stop mode

**Non-stop mode** goes the other way. When one thread stops, the others keep running, which suits servers where stopping everything would trip timeouts or watchdogs. It must be set before the program starts:

```text
set pagination off
set non-stop on
break 8 if id == 0
run
info threads
print count[1]
shell sleep 0.2
print count[1]
kill
```

```text
$ gdb -q -batch -x s2.gdb ./sched
Breakpoint 1 at 0x11d4: file sched.c, line 8.

Thread 2 "sched" hit Breakpoint 1, work (arg=0x0) at sched.c:8
8           for (long i = 0; i < 300000000; i++)
  Id   Target Id                                Frame
* 1    Thread 0x7ffff7fa7740 (LWP 2440) "sched" (running)
  2    Thread 0x7ffff7bff6c0 (LWP 2443) "sched" work (arg=0x0) at sched.c:8
  3    Thread 0x7ffff73fe6c0 (LWP 2444) "sched" (running)
$1 = 1022171
$2 = 102777447
Kill the program being debugged? (y or n) [answered Y; input not from terminal]
[Inferior 1 (process 2440) killed]
```

`info threads` showed thread 2 stopped at the breakpoint and threads 1 and 3 `(running)`. Thread 1's counter kept rising while we looked: by roughly a hundred million in the 0.2 s between the two prints. In non-stop mode you act on one thread at a time: `continue` resumes the current thread only, `continue -a` resumes all, and `interrupt` stops the current one.

---

## 7. Changing the program: call, set, return, jump, checkpoint

gdb can run code in the inferior and change its state. This is how you test a hypothesis without rebuilding: "if this value were in range, would the rest work?".

```text
set pagination off
set confirm off
break main
run
print validate(150)
print validate(42)
print checks
call scale(7)
break validate
continue
finish
```

```text
$ gdb -q -batch -x c1.gdb ./calc
Breakpoint 1 at 0x11d0: file calc.c, line 8.

Breakpoint 1, main (argc=1, argv=0x7fffffff9958) at calc.c:8
8           int input = argc > 1 ? atoi(argv[1]) : 150;
$1 = 0
$2 = 1
$3 = 2
$4 = 22
Breakpoint 2 at 0x555555555174: file calc.c, line 5.

Breakpoint 2, validate (x=150) at calc.c:5
5       static int validate(int x) { checks++; return x >= 0 && x < 100; }
0x00005555555551fd in main (argc=1, argv=0x7fffffff9958) at calc.c:9
9           if (!validate(input)) { printf("rejected %d\n", input); return 1; }
Value returned is $5 = 0
```

`print validate(150)` and `call scale(7)` ran the functions in the inferior. gdb sets up a call frame on the inferior's stack, points the program counter at the function, and puts a breakpoint where it returns.

**Calls have side effects.** `checks` was 2 before the program had run a single line of `main`, because the two `print validate(...)` calls incremented it. A function that takes a lock, allocates, or writes a file does so when you `print` it. In C++, `print v.size()` is harmless, but a call to `std::map::operator[]` that runs in the inferior inserts the key it looks up.

`finish` from inside `validate` showed the value returned (0, rejected).

Three ways to force a different outcome, each in a fresh run:

```text
set pagination off
set confirm off
echo --- 1. change a variable\n
break 9
run
set var input = 42
continue
echo --- 2. force a return value\n
delete
break validate
run
return 1
continue
echo --- 3. jump over the check\n
delete
break 9
run
jump 10
```

```text
$ gdb -q -batch -x c2.gdb ./calc
--- 1. change a variable
Breakpoint 1 at 0x11f3: file calc.c, line 9.

Breakpoint 1, main (argc=1, argv=0x7fffffff9958) at calc.c:9
9           if (!validate(input)) { printf("rejected %d\n", input); return 1; }
scaled 127, checks 1
[Inferior 1 (process 2461) exited normally]
--- 2. force a return value
Breakpoint 2 at 0x555555555174: file calc.c, line 5.

Breakpoint 2, validate (x=150) at calc.c:5
5       static int validate(int x) { checks++; return x >= 0 && x < 100; }
scaled 451, checks 0
[Inferior 1 (process 2464) exited normally]
--- 3. jump over the check
Breakpoint 3 at 0x5555555551f3: file calc.c, line 9.

Breakpoint 3, main (argc=1, argv=0x7fffffff9958) at calc.c:9
9           if (!validate(input)) { printf("rejected %d\n", input); return 1; }
scaled 451, checks 0
[Inferior 1 (process 2465) exited normally]
```

| Command | What it did here | What it skips, and the risk |
|---|---|---|
| `set var input = 42` | The input became valid; `validate` ran normally (`checks 1`) | Nothing skipped; the cleanest way to test "what if this value were different" |
| `return 1` (inside `validate`) | Popped `validate`'s frame and returned 1 to `main` | The function body never ran: `checks` stayed 0. Destructors, unlocks and frees in the function are skipped too |
| `jump 10` | Moved the program counter to line 10, past the check | Everything between is skipped; jumping into another function, or past a variable's initialisation, gives undefined behaviour. Only jump within the current function |

**`checkpoint`** saves the whole process by forking it, so you can go back:

```text
set pagination off
break 9
run
checkpoint
next
print checks
info checkpoints
restart 1
print checks
set var input = 42
continue
```

```text
$ gdb -q -batch -x ck.gdb ./calc
Breakpoint 1 at 0x11f3: file calc.c, line 9.

Breakpoint 1, main (argc=1, argv=0x7fffffff9958) at calc.c:9
9           if (!validate(input)) { printf("rejected %d\n", input); return 1; }
12      }
$1 = 1
* 0 Thread 0x7ffff7fa7740 (LWP 2472) (main process) at 0x55555555524e, file calc.c, line 12
  1 process 2475 at 0x5555555551f3, file calc.c, line 9
Switching to Thread 0x7ffff7fa7740 (LWP 2475)
#0  main (argc=1, argv=0x7fffffff9958) at calc.c:9
9           if (!validate(input)) { printf("rejected %d\n", input); return 1; }
$2 = 0
scaled 127, checks 1
[Inferior 1 (process 2475) exited normally]
[Switching to Thread 0x7ffff7fa7740 (LWP 2472)]
```

The checkpoint is a forked copy held at line 9 (`info checkpoints` lists it as process 1). After `next` had already run the check (`checks` was 1), `restart 1` switched to the copy, where `checks` was still 0. Then a different choice (`input = 42`) took the other path.

A checkpoint is a process fork, so it shares the outside world. Files written, packets sent and the terminal are not rolled back. The `rejected 150` the first branch printed is missing from the output: it was still in that process's stdio buffer when gdb switched away. Checkpoints do not work with threads. For real going backwards, use `rr` or gdb's `record` ([DBG 08](00_plan.md)).

---

## 8. Instruction level

When the source view is not enough (optimised code, no debug information, a crash in a library, a compiler question), work with instructions:

```text
set pagination off
break scale
run 7
disassemble
x/3i $pc
info registers rdi rip
stepi
stepi
x/i $pc
print $eax
nexti
nexti
info registers eax
print/x $eflags
```

```text
$ gdb -q -batch -x a1.gdb --args ./calc 7
Breakpoint 1 at 0x11a8: file calc.c, line 6.

Breakpoint 1, scale (x=7) at calc.c:6
6       static int scale(int x) { int r = x * 3; return r + 1; }
Dump of assembler code for function scale:
   0x000055555555519d <+0>:     endbr64
   0x00005555555551a1 <+4>:     push   %rbp
   0x00005555555551a2 <+5>:     mov    %rsp,%rbp
   0x00005555555551a5 <+8>:     mov    %edi,-0x14(%rbp)
=> 0x00005555555551a8 <+11>:    mov    -0x14(%rbp),%edx
   0x00005555555551ab <+14>:    mov    %edx,%eax
   0x00005555555551ad <+16>:    add    %eax,%eax
   0x00005555555551af <+18>:    add    %edx,%eax
   0x00005555555551b1 <+20>:    mov    %eax,-0x4(%rbp)
   0x00005555555551b4 <+23>:    mov    -0x4(%rbp),%eax
   0x00005555555551b7 <+26>:    add    $0x1,%eax
   0x00005555555551ba <+29>:    pop    %rbp
   0x00005555555551bb <+30>:    ret
End of assembler dump.
=> 0x5555555551a8 <scale+11>:   mov    -0x14(%rbp),%edx
   0x5555555551ab <scale+14>:   mov    %edx,%eax
   0x5555555551ad <scale+16>:   add    %eax,%eax
rdi            0x7                 7
rip            0x5555555551a8      0x5555555551a8 <scale+11>
0x00005555555551ab      6       static int scale(int x) { int r = x * 3; return r + 1; }
0x00005555555551ad      6       static int scale(int x) { int r = x * 3; return r + 1; }
=> 0x5555555551ad <scale+16>:   add    %eax,%eax
$1 = 7
0x00005555555551af      6       static int scale(int x) { int r = x * 3; return r + 1; }
0x00005555555551b1      6       static int scale(int x) { int r = x * 3; return r + 1; }
eax            0x15                21
$2 = 0x212
```

- **`disassemble`** shows the current function with `=>` at the program counter. The breakpoint on `scale` was placed at `+11`, **after the prologue** (`push %rbp`, `mov %rsp,%rbp`, storing the argument). gdb skips the prologue so arguments are readable. `break *scale` would stop on the first instruction.
- **`x/3i $pc`** shows the next instructions; `x/i $pc` after each step is the instruction-level `display` (`display/i $pc` keeps it on screen).
- **`stepi` and `nexti`** move one instruction; `nexti` steps over a `call`. The source line stayed 6 through all of them: one line is many instructions.
- **Registers.** `info registers rdi rip` shows the argument (`x` = 7, in `rdi` by the System V ABI) and the program counter. `print $eax` reads the low half of `rax`. After `x * 3` was computed as `x + x + x` (two `add`s, the compiler's choice at `-O0`), `eax` held 21. `$eflags` shows the flags. The ABI facts (arguments in `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`; the return value in `rax`) are what let you read arguments in code without debug information.
- **The TUI**: `layout asm` shows the disassembly in a window that follows execution, `layout split` shows source and assembly together, and `layout regs` adds registers. These need a terminal, so they were not run in this batch session ([DBG 02](02_gdb_fundamentals.md) section 7.2).

---

## 9. C++: pretty printers and exceptions

```text
set pagination off
catch throw
run
bt 3
frame 1
print k
print m.size()
frame 2
print v
print port
print v[2]
print/r v
info pretty-printer
```

```text
$ gdb -q -batch -x p1.gdb ./stl
Catchpoint 1 (throw)

Catchpoint 1 (exception thrown), 0x00007ffff7cbb35a in __cxa_throw () from /lib/x86_64-linux-gnu/libstdc++.so.6
#0  0x00007ffff7cbb35a in __cxa_throw () from /lib/x86_64-linux-gnu/libstdc++.so.6
#1  0x00005555555566df in lookup (m=std::map with 3 elements = {...}, k="dns") at stl.cpp:9
#2  0x00005555555569de in main () at stl.cpp:15
#1  0x00005555555566df in lookup (m=std::map with 3 elements = {...}, k="dns") at stl.cpp:9
9           if (it == m.end()) throw std::out_of_range("no key " + k);
$1 = "dns"
$2 = 3
#2  0x00005555555569de in main () at stl.cpp:15
15          try { std::printf("%d\n", lookup(port, "http")); std::printf("%d\n", lookup(port, "dns")); }
$3 = std::vector of length 5, capacity 5 = {3, 1, 4, 1, 5}
$4 = std::map with 3 elements = {["http"] = 80, ["https"] = 443, ["ssh"] = 22}
$5 = 4
$6 = {<std::_Vector_base<int, std::allocator<int> >> = {_M_impl = {<std::allocator<int>> = {<std::__new_allocator<int>> = {<No data fields>}, <No data fields>}, <std::_Vector_base<int, std::allocator<int> >::_Vector_impl_data> = {_M_start = 0x5555555702b0, _M_finish = 0x5555555702c4, _M_end_of_storage = 0x5555555702c4}, <No data fields>}}, <No data fields>}
global pretty-printers:
  builtin
    mpx_bound128
objfile /lib/x86_64-linux-gnu/libstdc++.so.6 pretty-printers:
  libstdc++-v6
```

- **`catch throw`** stopped inside `__cxa_throw`, the C++ runtime's throw function, so frame 1 is the code that threw: `lookup` at line 9, with `k="dns"`. Catching at the throw is far better than at the `catch` block, where the stack has already been unwound and the reason lost. `catch throw std::out_of_range` (a regular expression on the type) narrows it.
- **Pretty printers** made `print v` show `std::vector of length 5, capacity 5 = {3, 1, 4, 1, 5}` and the map as key-value pairs. They are Python code shipped with libstdc++ and loaded automatically for `libstdc++.so.6` (`info pretty-printer` shows them registered for that object file). `print v[2]` and `m.size()` worked through **xmethods**, Python reimplementations of the operators, so gdb does not need the inlined C++ function to exist in the binary.
- **`print/r`** (raw) bypasses printers and shows the real structure: three pointers, `_M_start`, `_M_finish` and `_M_end_of_storage`. The size is `(finish - start) / sizeof(int)` = 0x14 / 4 = 5, and the capacity comes from `end_of_storage`. Use it when you suspect the container itself is corrupt, because a printer will happily print garbage from a damaged object, or loop on a broken list.

If printers are missing (a static build, a sysroot for another machine, or a vendor toolchain), gdb shows raw structures for everything. Check `info pretty-printer`, then the auto-load path (`info auto-load`, `set auto-load safe-path`).

---

## 10. Extending gdb in Python

gdb embeds Python with an API to frames, values, types, breakpoints and events. Two uses come up in practice: **commands** that automate an analysis, and **breakpoints that decide in Python** whether to stop.

### 10.1 A command: find the deadlock cycle

Section 6.1 found the deadlock by reading stacks and mutex owners by hand. The same steps as a command:

```python
# waitgraph.py: a gdb command that builds the lock wait-for graph of a stuck process and reports a cycle
import gdb

class WaitGraph(gdb.Command):
    """waitgraph: for every thread blocked in pthread_mutex_lock, show which thread owns that mutex."""
    def __init__(self):
        super().__init__("waitgraph", gdb.COMMAND_USER)

    def invoke(self, arg, from_tty):
        waits = {}                                     # LWP of waiter -> (mutex name, LWP of owner, where)
        original = gdb.selected_thread()
        for thread in gdb.selected_inferior().threads():
            thread.switch()
            frame, caller = gdb.newest_frame(), None
            while frame is not None:
                if frame.name() in ("___pthread_mutex_lock", "__pthread_mutex_lock", "pthread_mutex_lock"):
                    mutex = frame.read_var("mutex")
                    caller = frame.older()
                    break
                frame = frame.older()
            if caller is None:
                continue
            owner = int(mutex.dereference()["__data"]["__owner"])
            sal = caller.find_sal()
            name = gdb.execute("info symbol %d" % int(mutex), to_string=True).split()[0]
            waits[thread.ptid[1]] = (name, owner, "%s:%d" % (sal.symtab.filename, sal.line))
        original.switch()
        for lwp, (name, owner, where) in sorted(waits.items()):
            print("LWP %d waits for %s (held by LWP %d) at %s" % (lwp, name, owner, where))
        for start in waits:                            # follow waiter -> owner edges looking for a cycle
            seen, lwp = [], start
            while lwp in waits and lwp not in seen:
                seen.append(lwp); lwp = waits[lwp][1]
            if lwp == start:
                print("DEADLOCK: cycle " + " -> ".join(str(x) for x in seen + [start]))
                return
        print("no cycle among %d blocked threads" % len(waits))

WaitGraph()
```

```text
$ ./deadlock & gdb -q -batch -p $! -ex 'source waitgraph.py' -ex waitgraph -ex detach

LWP 2497 waits for b (held by LWP 2498) at deadlock.c:7
LWP 2498 waits for a (held by LWP 2497) at deadlock.c:10
DEADLOCK: cycle 2497 -> 2498 -> 2497
[Inferior 1 (process 2495) detached]
```

What the API calls do: `gdb.selected_inferior().threads()` lists threads; `thread.switch()` selects one; `gdb.newest_frame()` and `frame.older()` walk its stack; `frame.read_var("mutex")` reads a variable as a `gdb.Value`; `value.dereference()["__data"]["__owner"]` navigates the structure by field name; `gdb.execute(..., to_string=True)` runs a gdb command and captures its output. The command restores the originally selected thread at the end, so it leaves the session as it found it.

A tool like this is what a team puts in a shared `.gdbinit` or a `-gdb.py` file loaded next to its libraries. It works the same on a live process and on a core dump ([DBG 04](00_plan.md)).

### 10.2 A breakpoint that decides

Subclass `gdb.Breakpoint` and define `stop()`: return `True` to stop, `False` to continue. Unlike a condition string, the method can keep state across hits, look at several frames, and use any Python logic:

```python
# rarebp.py: a breakpoint that decides in Python whether to stop, and counts what it saw
import gdb

class RareScore(gdb.Breakpoint):
    """Stop in score() only for the first call where id is a multiple of 7919 and weight is 2."""
    def __init__(self):
        super().__init__("score")
        self.seen = 0
    def stop(self):
        self.seen += 1
        frame = gdb.selected_frame()
        id_, weight = int(frame.read_var("id")), int(frame.read_var("weight"))
        return id_ > 0 and id_ % 7919 == 0 and weight == 2   # True stops the program, False continues

bp = RareScore()
```

```text
$ gdb -q -batch -ex 'source rarebp.py' -ex run -ex 'python print("stop() ran", bp.seen, "times")' --args ./hits 20000
Breakpoint 1 at 0x1177: file hits.c, line 4.

Breakpoint 1, score (id=7919, weight=2) at hits.c:4
4       static int score(int id, int weight) { return id * 7 % 11 + weight; }
stop() ran 7920 times
#0  score (id=7919, weight=2) at hits.c:4
#1  0x000055555555522b in main (argc=2, argv=0x7fffffff9958) at hits.c:8
Kill the program being debugged? (y or n) [answered Y; input not from terminal]
[Inferior 1 (process 2513) killed]
```

The method ran 7,920 times and stopped once, on the first call that matched. It costs the same per hit as a conditional breakpoint (section 3.2), since the trap still happens every time; Python decides afterwards. The manual's rule for `stop()`: do not resume or step the inferior from inside it. Only inspect and return a decision.

The same API registers pretty printers for your own types (`gdb.printing.RegexpCollectionPrettyPrinter`), adds convenience functions (`gdb.Function`), and listens to events (`gdb.events.stop.connect`), which is how logging tools record every stop.

---

## 11. Common mistakes

- **Watching an expression instead of an address**, so the watchpoint disappears when the function returns. Use `watch -l`.
- **Watching a whole buffer or struct** and getting a software watchpoint without noticing. Read the message; watch the field that goes wrong.
- **Setting a fifth hardware watchpoint**, or using all four for `hbreak`s too, and getting an error only at `continue`.
- **Expecting a watchpoint to stop before the write.** It stops after; the old value is gdb's copy.
- **A conditional breakpoint on a hot path**, then concluding the program "hangs under gdb". Each hit costs hundreds of microseconds.
- **`catch syscall open`** on a modern glibc, which uses `openat`.
- **Leaving `SIGUSR1`, `SIGPIPE` or `SIGALRM` set to stop** in a program that uses them, or forgetting that a signal gdb stopped on will still be delivered.
- **Debugging the parent after a `fork`** when the bug is in the child, or keeping both with `detach-on-fork off` and forgetting the held one.
- **Stepping one thread and being surprised** that shared data changed: other threads run unless scheduler locking is on.
- **Leaving scheduler locking on** and hanging a thread that waits for another.
- **`print` or `call` of a function with side effects** (counters, locks, `std::map::operator[]`).
- **`return` or `jump`** past cleanup code, then trusting what happens next.
- **Trusting a pretty printer on a corrupt container**; use `print/r`.
- **Attaching to a production process for a long session**: every thread is frozen while you think. Take `thread apply all bt` and `gcore`, then detach.

---

## 12. Interview questions

**Q1. How does a hardware watchpoint work on x86-64, and how many can you have?**
Four debug address registers (DR0 to DR3) hold addresses; DR7 sets for each the access type (write, read-or-write, execute) and the length (1, 2, 4 or 8 bytes, aligned). On a matching access the CPU raises a debug exception after the instruction, the kernel stops the process with `SIGTRAP`, and gdb reads DR6 to see which fired. So at most four, shared with hardware breakpoints, and up to 32 bytes in total.

**Q2. What is a software watchpoint and why is it slow?**
gdb single-steps every instruction and compares the value after each. In the lab a loop that runs in 2 ms took 11 to 13 s: thousands of times slower. gdb uses one when the region is too big or no register is free.

**Q3. Memory gets corrupted somewhere. How do you find the writer?**
Find a value that ends up wrong. Stop where it is still right and `watch -l` its address. Add a condition to skip legitimate writers (in the lab, `!$_any_caller_matches("^deposit$", 0)`). The stop is at the writing instruction, and `bt` shows who. Also run AddressSanitizer if you can rebuild.

**Q4. `watch` against `watch -l`?**
`watch EXPR` re-evaluates the expression in its scope and is deleted when the scope ends. `watch -l EXPR` takes the address now and watches that memory, which is what you want for heap objects.

**Q5. What are `rwatch` and `awatch` for?**
Stopping on reads (who still reads this field? who reads freed memory?) and on any access. Hardware only.

**Q6. What do breakpoint `commands` and `dprintf` give you?**
Breakpoints that log and continue: `silent`, print, `continue`, or `dprintf LOCATION,"format",args`. Tracing without editing or rebuilding the program.

**Q7. Why can a conditional breakpoint make a program crawl?**
The trap happens on every hit and gdb evaluates the condition after a full stop and resume: about 180 to 200 µs per hit in the lab. Move the breakpoint, add a temporary check in the code, or use uprobes and `bpftrace`.

**Q8. Name the catchpoints you use and what for.**
`catch syscall` (which call, with which arguments, and what it returned), `catch signal`, `catch fork`, `catch vfork` and `catch exec` (process creation), `catch throw` (where a C++ exception starts), `catch load` (a library being loaded).

**Q9. A program uses `SIGUSR1` internally and gdb keeps stopping. Fix it.**
`handle SIGUSR1 nostop noprint pass`. And know that a signal gdb stopped on is delivered on `continue` unless you clear it.

**Q10. How do you debug the child of a `fork`?**
`set follow-fork-mode child`. To keep both, `set detach-on-fork off`, then `info inferiors` and `inferior N`; the one you are not on is held stopped. Or attach to the child by PID after it starts.

**Q11. What does attaching to a process do to it?**
`ptrace` attach stops every thread until you detach; the process is frozen while you look. It needs permission: same user plus `ptrace_scope` 0 under Yama, or root, or `CAP_SYS_PTRACE`.

**Q12. A service is hung. What do you type?**
`gdb -p PID -batch -ex "thread apply all bt"` (or the interactive equivalent), then look for threads blocked on locks, I/O or condition variables, read mutex owners, and `gcore` before detaching if you need more time.

**Q13. How do you prove a deadlock from a live process?**
Each blocked thread's stack names the mutex it waits for; each mutex's owner field names the thread holding it. A cycle in that wait-for graph is a deadlock: in the lab LWP x waited for `b` held by y, and y for `a` held by x.

**Q14. Other threads change data while you step. Why, and what do you do?**
In all-stop mode stepping resumes every thread. `set scheduler-locking step` (or `on`) runs only the current one; in the lab the other thread advanced by about a million counts or more with locking off, and not at all with it on.

**Q15. What is non-stop mode for?**
Stopping one thread while others continue, for servers with watchdogs or timeouts. Set it before `run`; `continue -a` resumes all.

**Q16. What happens when you `print func(x)` in gdb?**
gdb builds a call frame in the inferior and runs the function there, with all side effects; in the lab two `print validate(...)` calls raised a counter to 2 before `main` ran.

**Q17. `set var`, `return` and `jump`: differences and risks?**
`set var` changes data and runs nothing else, the safest. `return` pops the frame without running the rest of the function (the lab's counter stayed 0), skipping cleanup. `jump` moves the program counter; leaving the function or skipping initialisation is undefined behaviour.

**Q18. What is a gdb checkpoint and what does it not undo?**
A forked copy of the process you can `restart` to. It does not undo anything outside the process (files, network, terminal) and does not work with threads; for reverse execution use `rr` or `record`.

**Q19. Why does `print v` show a nice vector, and when do you not trust it?**
libstdc++ ships Python pretty printers that gdb auto-loads, and xmethods for operators. On a corrupt container they print garbage, so use `print/r` to see the three pointers.

**Q20. What would you write in gdb's Python API?**
Commands that automate an analysis (the lab's `waitgraph` finds a deadlock cycle), breakpoints whose `stop()` decides with state and logic, pretty printers for your own types, and stop-event hooks for logging.

---

## 13. Scenarios and where to practise

All scenarios use the programs of section 1. Their sources and the gdb scripts that produced each output are in [`labs/gdb_drills/`](labs/gdb_drills/README.md), with build commands.

**S1. A field in a long-lived object goes wrong after hours of running. Find the writer.**
*Where to practise:* `corrupt.c`; then change it so the overflow happens only on day 4 of 1,000.
*Approach:* catch the object when it is still right (`break` after creation, or `catch` its construction), `watch -l` the field, add a condition excluding the legitimate writers, check that you got a hardware watchpoint, run, `bt` at the stop. Mention ASan as the rebuild option and `rr` with a reverse watchpoint as the replay option.

**S2. Log every call to a function with its arguments, in a program you cannot rebuild, without stopping it.**
*Where to practise:* `hits.c` with `b1.gdb`.
*Approach:* `dprintf` or `commands` with `silent` and `continue`; measure the cost with `costhit.sh`; if the rate is high, switch to `bpftrace` uprobes or reduce the probe to a rarely called function.

**S3. A daemon forks a worker per connection; the bug is in the worker.**
*Where to practise:* `procs.c` with `k2.gdb`.
*Approach:* `set follow-fork-mode child`, breakpoints in the worker's code, `catch exec` if it re-executes, `detach-on-fork off` only if the parent must be held; or attach to the worker PID.

**S4. Production service hung. You have five minutes on the box.**
*Where to practise:* `deadlock.c` with `d1.gdb`, then `waitgraph.py`.
*Approach:* do not restart it. `gdb -p PID -batch -ex "thread apply all bt" > stacks.txt`, `gcore PID` for later, detach. Read blocked threads, find mutex owners, draw the cycle, then the lock-order fix.

**S5. Stepping a worker thread, shared state keeps changing under you.**
*Where to practise:* `sched.c` with `s1.gdb`.
*Approach:* explain all-stop resumption, `set scheduler-locking step`, the risk of `on` with dependent threads, and non-stop mode for live systems.

**S6. Test a fix without rebuilding: what if this function returned success?**
*Where to practise:* `calc.c` with `c2.gdb` and `ck.gdb`.
*Approach:* `set var` first, `return` if the function must not run, `jump` only within a function; take a `checkpoint` before so you can try several answers; list the side effects that are not rolled back.

**S7. A C++ program throws somewhere deep inside a library and the log only says "out_of_range".**
*Where to practise:* `stl.cpp` with `p1.gdb`.
*Approach:* `catch throw` (optionally by type), `bt`, inspect the arguments in the frame that threw, print containers with pretty printers and `print/r` if one looks wrong.

---

## 14. Strong answers (outlines)

**S1.** (1) Stop where right; (2) `watch -l` the address; (3) condition out expected writers; (4) confirm hardware; (5) `bt` at the stop; (6) ASan or `rr` as alternatives.
**S2.** (1) `dprintf` or silent `commands`; (2) cost per hit; (3) uprobes for high rates.
**S3.** (1) `follow-fork-mode child`; (2) breakpoints in worker code; (3) `catch exec`; (4) or attach by PID.
**S4.** (1) Do not restart; (2) all stacks to a file; (3) `gcore`; (4) detach; (5) owners and the cycle; (6) lock order.
**S5.** (1) All-stop resumes all; (2) scheduler locking `step`; (3) risk of `on`; (4) non-stop.
**S6.** (1) `set var`; (2) `return`; (3) `jump` in-function only; (4) `checkpoint`; (5) side effects outside the process.
**S7.** (1) `catch throw`; (2) `bt` and arguments; (3) printers and `print/r`.

---

## 15. Cheat sheet

```text
WATCH      watch [-l] EXPR [if COND] | rwatch | awatch | info watchpoints
           set can-use-hw-watchpoints 0|1      x86-64: 4 registers, 1/2/4/8 bytes, aligned
           condition N !$_any_caller_matches("^func$", 0)     skip expected writers
ACT        commands N / silent / ... / continue / end | dprintf LOC,"fmt",args | set dprintf-style gdb|call
CATCH      catch syscall NAME|NUM|group:G | catch signal SIG | catch fork|vfork|exec | catch throw|catch|rethrow [REGEX] | catch load
SIGNALS    info signals SIG | handle SIG [no]stop [no]print [no]pass | signal 0
PROCESSES  set follow-fork-mode parent|child | set detach-on-fork on|off | set follow-exec-mode same|new | info inferiors | inferior N
ATTACH     gdb -p PID | attach PID | detach | gcore [FILE]
THREADS    info threads | thread N | thread apply all bt [full] | set scheduler-locking off|on|step|replay | set non-stop on | continue -a
CHANGE     print f(x) | call f(x) | set var X = V | return [V] | jump LINE | checkpoint | info checkpoints | restart N
ASM        disassemble [/s] | x/Ni $pc | display/i $pc | stepi | nexti | info registers [R] | break *ADDR | layout asm|split|regs
C++        catch throw | print/r | info pretty-printer | disable pretty-printer
PYTHON     source F.py | python CODE | gdb.Command | gdb.Breakpoint.stop() | gdb.selected_inferior().threads() | frame.read_var
```

| Symptom | First command |
|---|---|
| A value is wrong, the writer unknown | `watch -l` with a condition |
| Need a log, not a stop | `dprintf` |
| Program crawls under gdb | Count breakpoint hits; move or remove the hot one |
| Signal stops are a nuisance | `handle SIG nostop noprint pass` |
| Bug is in a child process | `set follow-fork-mode child` |
| Process hung | `thread apply all bt`, mutex owners, `gcore`, `detach` |
| Shared data changes while stepping | `set scheduler-locking step` |
| Where did this exception start? | `catch throw` |
| Container looks wrong | `print/r` |

---

## 16. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- the GDB manual's pages on all-stop mode and scheduler locking (the `off`, `on`, `step` and `replay` modes, and all threads resuming when stepping);
- the pages on debugging forks (`follow-fork-mode`, `detach-on-fork`, `follow-exec-mode`);
- the page on breakpoints in Python (`stop()` returning `True` to stop, all `stop` methods at one location being called, not changing the inferior's state inside `stop`);
- the GDB internals wiki on watchpoints (hardware used when available, software watchpoints single-step and are very slow, debug registers shared with hardware breakpoints);
- gdb's `x86-dregs.c` (DR7 length encodings for 1, 2, 4 and 8 bytes);
- the x86 debug register description (DR0 to DR3 addresses, DR6 status, DR7 control, lengths 1, 2, 4 and 8 bytes);
- Red Hat's developer guide on forks.

**Run fresh for this tutorial** on a Linux 6.18 VM with `gcc` and `g++` 13.3, `gdb` 15.1 and glibc 2.39:

- every session in sections 2 to 10, run as the scripts shown;
- the two timing scripts;
- the Python command and breakpoint.

Addresses, process and thread IDs, and the timing and counter values change from run to run. The order and meaning of the output do not.

Two sessions were changed after a first attempt, and the text says so:

- the `dprintf` on a `for` line never fired;
- a conditional breakpoint over 1,000,000 calls was abandoned after two minutes.

**From memory, check before quoting:**

- that data watchpoints trap after the access and gdb reads DR6;
- glibc's mutex `__data.__owner` field being the owner's LWP (internal, version-dependent);
- the Yama `ptrace_scope` values, and `CAP_SYS_PTRACE` and seccomp in containers;
- `set dprintf-style`;
- `catch load`, `catch rethrow` and syscall groups;
- `follow-exec-mode new`;
- `continue -a` and `interrupt` in non-stop mode;
- the System V argument registers;
- xmethods;
- `gdb.printing`, `gdb.Function` and `gdb.events`;
- that checkpoints do not support threads.

**Not run, and why:**

- the TUI layouts, which need a terminal;
- `interrupt` in non-stop mode: the batch session did not show its effect reliably, so it was left out;
- Yama restrictions, since this kernel has no Yama;
- attaching inside a container;
- `catch load`, `catch rethrow`, `follow-exec-mode new`, and hardware breakpoints (`hbreak`);
- anything on Arm, whose debug registers differ in number and in how they match.

Earlier and later: [DBG 02](02_gdb_fundamentals.md); DBG 04 (crashes, core dumps and symbols) is next in the [debugging plan](00_plan.md), then DBG 05 (sanitizers) and DBG 06 (concurrency bugs).
