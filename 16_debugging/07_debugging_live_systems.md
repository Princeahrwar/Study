# DBG 07: Debugging live systems without stopping them

*Part of the [debugging plan](00_plan.md) · You need: [DBG 01](01_method_and_toolbox.md) (the method), [DBG 03](03_gdb_advanced.md) (attaching with gdb), [LX 03](../06_linux/03_processes_signals_and_proc.md) (processes, signals and `/proc`) and [LX 05](../06_linux/05_performance_methodology_and_triage.md) (performance triage). [LX 10](../06_linux/10_perf_and_flame_graphs.md) and [LX 11](../06_linux/11_ftrace_ebpf_and_bpftrace.md) go deeper on `perf` and eBPF.*

Most production bugs are not handed to you as a crash with a core file. They arrive as "the service is stuck", "one box is at 100 % CPU", "memory grows until the OOM killer comes" or "it works on my machine but not on the server". The process is running, it is serving other users, and restarting it destroys the evidence. Interviews for platform and infrastructure roles test exactly this:

- "A process is hung. What do you look at, in what order?"
- "How does `strace` work, and what does it cost?"
- "What is the `D` state, and why can't you kill it?"
- "How do you find which code is burning the CPU, without a profiler build?"
- "A binary fails with 'cannot open shared object file'. How do you debug the loader?"

A weak answer is "attach gdb" or "add logging and redeploy". A strong answer:

- starts with the cheapest, least intrusive look (`ps`, `/proc`) and escalates only when needed;
- knows what each tool does to the process: stops it, slows it, or leaves it alone;
- reads the kernel's answer to "what is it waiting for" (`wchan`, `/proc/<pid>/stack`, `/proc/<pid>/syscall`) before guessing;
- separates the symptoms (blocked, spinning, leaking, misconfigured) because each has a different first tool;
- can change behaviour without a rebuild (`LD_PRELOAD`, fault injection) to test a theory.

Every section below runs one misbehaving program and examines it from outside, with the output it produced. The "service", `svc.c`, has five ways to misbehave:

/* svc.c: a small "service" with five ways to misbehave, picked by the first argument */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

__attribute__((noinline)) static void handle_request(int n) {                        /* each request appends to a journal and syncs it */
    int fd = open("/var/tmp/svc.journal", O_WRONLY | O_CREAT | O_APPEND, 0644);
    char line[64]; int len = snprintf(line, sizeof line, "request %d\n", n);
    write(fd, line, len);
    fsync(fd);                                             /* the slow part */
    close(fd);
}
__attribute__((noinline)) static long checksum(const char *p, long n) { long s = 0; for (long i = 0; i < n; i++) s = s * 31 + p[i]; return s; }

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "slow";
    printf("pid %d mode %s\n", getpid(), mode); fflush(stdout);
    if (!strcmp(mode, "slow")) for (int i = 0; i < 200; i++) handle_request(i);
    if (!strcmp(mode, "hang")) {                           /* waits for a reply that never comes */
        int sv[2]; socketpair(AF_UNIX, SOCK_STREAM, 0, sv);
        char buf[16]; read(sv[0], buf, sizeof buf);
    }
    if (!strcmp(mode, "spin")) {                           /* busy in one function, forever */
        static char data[1 << 20]; static volatile long s;
        for (;;) s += checksum(data, sizeof data);
    }
    if (!strcmp(mode, "fdleak")) {                         /* opens a socket per "connection" and forgets to close it */
        for (int i = 0; ; i++) {
            int s = socket(AF_INET, SOCK_STREAM, 0);
            if (s < 0) { printf("connection %d: socket: %s\n", i, strerror(errno)); fflush(stdout); pause(); }
            if (i % 10 == 0) usleep(50000);
        }
    }
    if (!strcmp(mode, "grow")) {                           /* a cache that keeps every entry */
        for (int i = 0; ; i++) { char *e = malloc(4096); memset(e, i, 4096); if (i % 1000 == 0) usleep(100000); }
    }
    return 0;
}

- `slow`: every request appends to a journal file and calls `fsync`;
- `hang`: reads from a socket nobody writes to;
- `spin`: computes a checksum forever;
- `fdleak`: opens sockets and never closes them;
- `grow`: allocates and never frees.

All of it ran on Linux 6.18 with 2 CPUs, `gcc` 13.3, glibc 2.39, `strace` 6.8, `ltrace` 0.7.3, `gdb` 15.1, `perf` 6.8 and `bpftrace`, as root. The build is `gcc -g -O1 -Wall -Wno-unused-result -o svc svc.c`.

**By the end you can:**

- triage "hung", "100 % CPU", "memory grows" and "too many open files" from outside the process, in that order of cheapness;
- read process states, including `D`, and say why some `D` sleeps can be killed;
- use `/proc/<pid>` (`status`, `stack`, `syscall`, `wchan`, `fd`, `maps`, `limits`) as a debugger that never stops the target;
- use `strace` well (`-c`, `-w`, `-T`, `-tt`, `-k`, `-f`, `-p`, `-e`, fault injection), and explain its cost and how `--seccomp-bpf` removes most of it;
- use `ltrace`, `LD_DEBUG` and `LD_PRELOAD` for library and loader problems;
- sample stacks with gdb (the poor man's profiler) and with `perf`, and say when each is acceptable;
- answer the same questions in the kernel with `perf trace` and `bpftrace` one-liners.

---

## 1. Triage: the symptom picks the first tool

The first minute decides whether you keep the evidence. Before anything else, write down the PID, the time and what the user reported; then look, from the least intrusive tool upwards.

```mermaid
flowchart TD
    A[Process misbehaves] --> B{ps: STAT and TIME}
    B -->|S or D, TIME not growing| C[Blocked: what is it waiting for?]
    B -->|R, TIME growing fast| D[Spinning: where is the CPU going?]
    B -->|RSS or fd count growing| E[Leaking: what is accumulating?]
    B -->|Fails at start| F[Loader or environment]
    C --> C1["wchan, /proc/PID/stack, /proc/PID/syscall"]
    C1 --> C2["/proc/PID/fd, ss, lsof: the other end"]
    C2 --> C3["strace -p, then gdb thread stacks"]
    D --> D1["pidstat: user or system time?"]
    D1 -->|user| D2["perf record -p, or gdb stack samples"]
    D1 -->|system| D3["strace -c -p, perf trace -s"]
    E --> E1["/proc/PID/status, fd count over time"]
    E1 --> E2["pmap -x, lsof, malloc_stats"]
    F --> F1["ldd, LD_DEBUG=libs, strace -e trace=file"]
```

| Symptom | First look (does not stop the process) | Next (stops or slows it) |
|---|---|---|
| Hung, no CPU | `ps -o stat,wchan`, `/proc/PID/stack`, `/proc/PID/syscall`, `/proc/PID/fd`, `ss -p` | `strace -p`, `gdb -batch -ex "thread apply all bt"`, `gcore` |
| 100 % CPU | `top -H`, `pidstat -u -t`, `perf top -p` | `perf record -p`, gdb stack samples |
| Slow, little CPU | `strace -c -w -p` for a few seconds, `perf trace -s -p` | `strace -T -tt`, `bpftrace` latency histograms |
| Memory grows | `/proc/PID/status` (VmRSS) over time, `pmap -x`, `smaps_rollup` | `malloc_stats()` from gdb, heap profiler on a copy |
| "Too many open files" | `ls /proc/PID/fd \| wc -l`, `/proc/PID/limits`, `lsof -p` | `strace -e trace=desc -k` to find who opens |
| Won't start, library errors | `ldd`, `LD_DEBUG=libs`, `strace -e trace=openat` | (not running yet, so nothing to disturb) |

The rest of the tutorial walks this table row by row.

---

## 2. Process states and what `/proc` tells you for free

### 2.1 The states

`ps` shows a one-letter state from `/proc/PID/stat` (proc_pid_stat(5)):

| State | Name | Meaning | Counts in load average |
|---|---|---|---|
| `R` | Running or runnable | On a CPU or on a run queue | Yes |
| `S` | Interruptible sleep | Waiting for an event; any signal wakes it | No |
| `D` | Uninterruptible sleep | Waiting in the kernel, usually for I/O; signals do not wake it | **Yes** |
| `I` | Idle | Kernel threads in an uninterruptible wait that should not count as load (`TASK_IDLE`) | No |
| `T`, `t` | Stopped, tracing stop | `SIGSTOP`, or stopped by a debugger | No |
| `Z` | Zombie | Exited; parent has not called `wait` yet | No |

Two consequences are worth knowing by heart. A load average far above the CPU count with idle CPUs means many tasks in `D`, almost always storage or NFS. And a process in `D` does not die on `kill -9` until the kernel call it is in returns, so "unkillable" usually means "stuck in a driver or on a dead storage device".

```mermaid
stateDiagram-v2
    [*] --> R: fork
    R --> S: wait for event (interruptible)
    S --> R: event or signal
    R --> D: wait in kernel (uninterruptible)
    D --> R: I/O completes
    R --> T: SIGSTOP or ptrace stop
    T --> R: SIGCONT or ptrace continue
    R --> Z: exit
    Z --> [*]: parent waits
```

The kernel has a middle ground, `TASK_KILLABLE`: an uninterruptible sleep that a fatal signal can still end. `ps` shows it as `D` as well. `dstate.c` puts a process in one: the parent of a `vfork()` waits in the kernel until the child calls `exec` or `_exit`.

/* dstate.c: the parent of a vfork() waits in the kernel, uninterruptibly, until the child execs or exits */
#include <stdio.h>
#include <unistd.h>
int main(void) {
    printf("parent %d\n", getpid()); fflush(stdout);
    if (vfork() == 0) { sleep(30); _exit(0); }   /* the child should only exec or _exit; sleeping keeps the parent blocked */
    return 0;
}

#!/bin/bash
# dstate.sh: what a process in state D looks like, and what a signal does to it
./dstate > /tmp/d.out & P=$!; sleep 0.3
C=$(pgrep -P $P)
echo "--- ps: parent and child"
ps -o pid,ppid,stat,wchan:22,comm -p $P,$C
echo "--- the parent's kernel stack"
cat /proc/$P/stack
echo "--- SIGTERM to the parent"
kill -TERM $P; sleep 0.3
ps -o pid,stat,comm -p $P > /dev/null && echo "still there" || echo "parent exited: this wait is killable (TASK_KILLABLE), shown as D"
kill $C 2>/dev/null; wait 2>/dev/null; true

```text
--- ps: parent and child
  PID  PPID STAT WCHAN                  COMMAND
 2094  2092 D    kernel_clone           dstate
 2096  2094 S    hrtimer_nanosleep      dstate
--- the parent's kernel stack
[<0>] kernel_clone+0x1d3/0x400
[<0>] __do_sys_vfork+0x66/0x90
[<0>] do_syscall_64+0x71/0x290
[<0>] entry_SYSCALL_64_after_hwframe+0x76/0x7e
--- SIGTERM to the parent
parent exited: this wait is killable (TASK_KILLABLE), shown as D
```

The parent is in `D` in `kernel_clone`, called from `vfork`, while the child sleeps in `S`. `SIGTERM`, a catchable signal, ended it: the `vfork` wait is killable, so a fatal signal wakes it. A true `TASK_UNINTERRUPTIBLE` wait, such as a read from a hung NFS server mounted `hard`, ignores even `SIGKILL` until the operation completes. The lesson for triage: `D` tells you *where* it waits (read the stack), and only the stack tells you whether killing it will help.

### 2.2 The `/proc` files that answer most questions

| File | What it gives | Stops the process? |
|---|---|---|
| `/proc/PID/status` | State, threads, `VmRSS`, `VmData`, signal masks, capabilities | No |
| `/proc/PID/stat`, `.../task/TID/stat` | State, CPU ticks (fields 14 and 15), start time | No |
| `/proc/PID/wchan` | The kernel function it sleeps in | No |
| `/proc/PID/stack` | The kernel stack (root only) | No |
| `/proc/PID/syscall` | The system call number and arguments it is blocked in | No |
| `/proc/PID/fd/`, `fdinfo/` | Every open descriptor, its target, offset and flags | No |
| `/proc/PID/maps`, `smaps_rollup` | Mappings, and resident memory per mapping or in total | No |
| `/proc/PID/limits` | The resource limits it actually runs with | No |
| `/proc/PID/sched` | Context switches, run time, wait time | No |
| `/proc/PID/environ`, `cmdline`, `cwd`, `exe` | How it was started | No |

These files are why the first look is free: the kernel already keeps all of it, and reading it costs the target nothing.

---

## 3. "It's hung": what is it waiting for?

`svc hang` reads from one end of a socket pair it holds both ends of; nobody will ever write.

#!/bin/bash
# hang.sh: a process that "does nothing", examined from outside
./svc hang > /dev/null 2>&1 & P=$!; sleep 0.3
echo "--- ps: state and kernel wait channel"
ps -o pid,stat,wchan:20,etime,time,comm -p $P
echo "--- /proc/$P/syscall: the system call it is in (number, then arguments)"
cat /proc/$P/syscall
echo "--- /proc/$P/stack: its kernel stack"
cat /proc/$P/stack
echo "--- strace -p: attach and watch for 1 second"
timeout 1 strace -p $P 2>&1
echo "--- /proc/$P/fd: what fd 3 and 4 are"
ls -l /proc/$P/fd | awk 'NR > 1 {print $9, $10, $11}'
echo "--- ss: who holds the other end of that socket"
ss -xp | grep "pid=$P" | awk '{print $1, $2, $5, $6, $7, $8, $9}'
kill $P; wait $P 2>/dev/null; true

```text
--- ps: state and kernel wait channel
  PID STAT WCHAN                    ELAPSED     TIME COMMAND
 1778 S    unix_stream_read_gen       00:00 00:00:00 svc
--- /proc/1778/syscall: the system call it is in (number, then arguments)
0 0x3 0x7ffe4cce1620 0x10 0x7ffe4cce1618 0xa 0x0 0x7ffe4cce1608 0x7f2d8511bd31
--- /proc/1778/stack: its kernel stack
[<0>] unix_stream_read_generic+0x716/0xce0
[<0>] unix_stream_recvmsg+0x8b/0xa0
[<0>] sock_recvmsg+0xb2/0xc0
[<0>] sock_read_iter+0xb3/0x130
[<0>] vfs_read+0x397/0x3d0
[<0>] ksys_read+0xc3/0xf0
[<0>] do_syscall_64+0x71/0x290
[<0>] entry_SYSCALL_64_after_hwframe+0x76/0x7e
--- strace -p: attach and watch for 1 second
strace: Process 1778 attached
read(3, strace: Process 1778 detached
 <detached ...>
--- /proc/1778/fd: what fd 3 and 4 are
0 -> /dev/null
1 -> /dev/null
2 -> /dev/null
3 -> socket:[7452]
4 -> socket:[7453]
--- ss: who holds the other end of that socket
u_str ESTAB * 7452 * 7453 users:(("svc",pid=1778,fd=3))
u_str ESTAB * 7453 * 7452 users:(("svc",pid=1778,fd=4))
```

Read it from the top:

1. **`ps`**: state `S`, `TIME` zero, so it is waiting, not working; `wchan` names `unix_stream_read_generic` (truncated to 20 characters), so it is reading a Unix stream socket.
2. **`/proc/PID/syscall`**: system call `0` is `read` on x86-64, and the first argument is `0x3`: it is blocked reading fd 3. The next two arguments are the buffer and the length, 16.
3. **`/proc/PID/stack`**: the kernel path, `ksys_read` to `sock_read_iter` to `unix_stream_read_generic`, confirms it without any user-space tool.
4. **`strace -p`**: attaching shows the same `read(3,` in progress; `strace` adds nothing here except confirmation, and it stopped the process to attach.
5. **`/proc/PID/fd`** and **`ss -xp`**: fd 3 is `socket:[N]`, and `ss` shows the peer inode, whose holder is the same process on fd 4. It is waiting for itself.

In a real service the last step is the important one: the other end of the socket is a database, an upstream service or a pipe from a child process, and `ss -tp`, `ss -xp` or `lsof -p` names it. For a multi-threaded process, do the same per thread (`ps -L -o tid,stat,wchan`, `/proc/PID/task/TID/stack`), then take user-space stacks with `gdb -p PID -batch -ex "thread apply all bt"` (DBG 03) and a core with `gcore` before anyone restarts it. DBG 06 shows the same procedure on a mutex deadlock, where every thread sits in `futex_wait`.

---

## 4. `strace` and `ltrace`

### 4.1 How `strace` works

`strace` uses `ptrace(2)`. It attaches (`PTRACE_SEIZE`), and asks the kernel to stop the tracee at every system call entry and exit (`PTRACE_SYSCALL`). At each stop the kernel switches to `strace`, which reads registers and memory, prints, and resumes the tracee.

```mermaid
sequenceDiagram
    participant T as Tracee
    participant K as Kernel
    participant S as strace
    T->>K: syscall entry (fsync)
    K-->>S: tracee stopped (syscall-enter stop)
    S->>K: PTRACE_GETREGS, read arguments
    S->>K: PTRACE_SYSCALL (resume)
    K->>K: run fsync
    K-->>S: tracee stopped (syscall-exit stop)
    S->>K: read return value, print line
    S->>K: PTRACE_SYSCALL (resume)
    K-->>T: return to user space
```

Two context switches to another process per system call, and the tracee waits for each. That is the cost measured in section 5.

### 4.2 The options that matter

#!/bin/bash
# strace.sh: the slow service, seen through strace's main options
echo "--- strace -c: where the system-call time goes"
strace -c -o /tmp/c.txt ./svc slow > /dev/null; head -6 /tmp/c.txt
echo "--- strace -c -w: the same run counted in wall-clock time, which is what a caller waits for"
strace -c -w -o /tmp/w.txt ./svc slow > /dev/null; head -6 /tmp/w.txt
echo "--- strace -tt -T: wall-clock time and time spent in each call"
strace -tt -T -e trace=openat,write,fsync,close ./svc slow 2>&1 | grep -A4 'svc.journal' | head -5
echo "--- strace -k: the user-space stack behind one fsync"
strace -k -e trace=fsync ./svc slow 2>&1 | sed -n '/^fsync/,/^fsync/p' | head -8 | sed -E 's#/[^ (]*/##; s/ \[0x[0-9a-f]+\]//'
echo "--- strace -f: follow children; here only the execve of every process, with its pid"
strace -f -qq -e trace=execve -e signal=none sh -c './svc slow > /dev/null; ls /nonexistent 2>/dev/null; true' 2>&1 | sed -E 's/, 0x[0-9a-f]+ \/\* [0-9]+ vars \*\//, envp/; s/^\[pid +[0-9]+\]/[pid child]/'

```text
--- strace -c: where the system-call time goes
% time     seconds  usecs/call     calls    errors syscall
------ ----------- ----------- --------- --------- ----------------
 56.24    0.009677          48       200           fsync
 13.99    0.002408          11       201           write
 13.63    0.002346          11       202           openat
 12.85    0.002212          10       202           close
--- strace -c -w: the same run counted in wall-clock time, which is what a caller waits for
% time     seconds  usecs/call     calls    errors syscall
------ ----------- ----------- --------- --------- ----------------
 76.52    0.059434         297       200           fsync
  7.59    0.005894          29       202           close
  7.13    0.005537          27       202           openat
  7.11    0.005525          27       201           write
--- strace -tt -T: wall-clock time and time spent in each call
19:20:13.037498 openat(AT_FDCWD, "/var/tmp/svc.journal", O_WRONLY|O_CREAT|O_APPEND, 0644) = 3 <0.000022>
19:20:13.037600 write(3, "request 0\n", 10) = 10 <0.000026>
19:20:13.037672 fsync(3)                = 0 <0.000426>
19:20:13.038141 close(3)                = 0 <0.000022>
19:20:13.038204 openat(AT_FDCWD, "/var/tmp/svc.journal", O_WRONLY|O_CREAT|O_APPEND, 0644) = 3 <0.000021>
--- strace -k: the user-space stack behind one fsync
fsync(3)                                = 0
 > libc.so.6(fsync+0x14)
 > svc(handle_request+0x6f)
 > svc(main+0x24b)
 > libc.so.6(__libc_init_first+0x8a)
 > libc.so.6(__libc_start_main+0x8b)
 > svc(_start+0x25)
fsync(3)                                = 0
--- strace -f: follow children; here only the execve of every process, with its pid
execve("/usr/bin/sh", ["sh", "-c", "./svc slow > /dev/null; ls /none"...], envp) = 0
[pid child] execve("./svc", ["./svc", "slow"], envp) = 0
[pid child] execve("/usr/bin/ls", ["ls", "/nonexistent"], envp) = 0
```

What each run shows:

- **`-c`** counts calls and errors and, by default, **system CPU time**: `fsync` used tens of microseconds of CPU per call.
- **`-c -w`** counts **wall-clock time** in each call. The same `fsync` took about 0.3 ms: most of it was waiting for the disk, not CPU. For latency questions ("why is each request slow?") use `-w`; for "why is the system time high?" use plain `-c`. Mixing them up leads to the wrong conclusion.
- **`-tt -T`** gives the time of day and the duration of every call, so a slow call stands out and can be matched against logs from other components.
- **`-k`** prints the user-space stack at each traced call (it needs `strace` built with libunwind or libdw). It answers "who calls `fsync` 200 times?" without gdb: `handle_request`, called from `main`.
- **`-f`** follows children and threads; each line gets the thread or process ID. Without `-f` you trace only the first process, and a server that forks workers appears idle.
- **`-e trace=`** selects calls by name or class (`file`, `desc`, `network`, `process`, `memory`, `signal`, `%net`); `-e signal=none` silences signal lines; `-p PID` attaches to a running process, and `-o FILE` keeps the trace out of the terminal.

Other options worth knowing: `-y` and `-yy` print paths and socket addresses next to descriptors, `-s 256` shows longer strings, `-e status=failed` shows only failing calls, and `-z` only successful ones.

### 4.3 `ltrace`: library calls

`ltrace` puts breakpoints on PLT entries, so it sees calls into shared libraries, not system calls.

```text
pid 2282 mode slow
% time     seconds  usecs/call     calls      function
------ ----------- ----------- --------- --------------------
 40.94    0.081117         405       200 fsync
 16.21    0.032109         160       200 write
 16.19    0.032084         160       200 close
 15.97    0.031651         158       200 open
  9.91    0.019626          98       200 __snprintf_chk
--- ltrace -e fsync+open: just two functions, with arguments
svc->open("/var/tmp/svc.journal", 1089, 0644)    = 3
svc->fsync(3, 0x7ffe9e5ea700, 10, 0x7f322811c844) = 0
```

It shows what `strace` cannot: `__snprintf_chk` (the fortified `snprintf`, which never enters the kernel), and calls by their libc name, `open` rather than `openat`. Its argument decoding depends on prototypes it knows; `fsync` got four arguments printed where it has one, because `ltrace` had no prototype and printed registers. It is slow (every call hits a breakpoint: compare the per-call times with `strace -c`), it does not see calls made inside a library or through `dlsym` pointers, and `ltrace` 0.7.3 is old and fragile on modern binaries. For production use, `bpftrace` uprobes (section 10) and `perf probe` answer the same questions more cheaply.

---

## 5. What tracing costs

`sysloop.c` makes 200,000 `getppid` calls, about the cheapest system call there is, so it shows the worst case: per-call overhead with no real work to hide it.

/* sysloop.c: 200,000 cheap system calls, to measure what tracing costs */
#include <stdio.h>
#include <unistd.h>
int main(void) { long s = 0; for (int i = 0; i < 200000; i++) s += getppid(); printf("%d\n", s > 0); return 0; }

#!/bin/bash
# overhead.sh: one program, 200,000 getppid calls, under different tracers
t() { local s=$(date +%s.%N); "$@" > /dev/null 2>&1; echo "$(date +%s.%N) - $s" | bc; }
base=$(t ./sysloop)
row() { printf "%-48s %7.3f s  %6.0fx\n" "$1" $2 $(echo "$2 / $base" | bc -l); }
row "native" $base
row "strace (every call printed to /dev/null)" $(t strace -o /dev/null ./sysloop)
row "strace -e trace=openat (stops on every call)" $(t strace -o /dev/null -e trace=openat ./sysloop)
row "strace --seccomp-bpf -e trace=openat" $(t strace -o /dev/null --seccomp-bpf -f -e trace=openat ./sysloop)
row "bpftrace counting syscalls (in-kernel)" $(t bpftrace -e 'tracepoint:raw_syscalls:sys_enter /comm == "sysloop"/ { @n = count(); }' -c ./sysloop)
row "  of which bpftrace's own start-up and exit" $(t bpftrace -e 'tracepoint:raw_syscalls:sys_enter /comm == "nosuchcomm"/ { @n = count(); }' -c ./sysloop_none)

```text
native                                             0.017 s       1x
strace (every call printed to /dev/null)          10.388 s     619x
strace -e trace=openat (stops on every call)       8.964 s     534x
strace --seccomp-bpf -e trace=openat               0.020 s       1x
bpftrace counting syscalls (in-kernel)             0.321 s      19x
  of which bpftrace's own start-up and exit        0.312 s      19x
```

- **Plain `strace`** made the program several hundred times slower: two ptrace stops and context switches per call.
- **`strace -e trace=openat`** was almost as slow, although it printed nothing: the filter is applied in `strace` after the stop, so every call still stops.
- **`strace --seccomp-bpf`** (strace 5.3 and later) installs a seccomp BPF filter in the tracee that returns `SECCOMP_RET_TRACE` only for the selected calls; all others run without stopping. The run took about as long as without tracing. It needs `-f` (the filter is inherited by children and cannot be removed), and it is useful only together with `-e trace=`.
- **`bpftrace`** counted every call in the kernel; its total is almost entirely its own start-up (the second row runs a program with no system calls), so the per-call cost is negligible here.

`perf trace` is left out of the table: on this machine it was in the same range as plain `strace` for this loop, because it decodes and buffers every call. Its summary mode on a real workload is still useful (section 10).

The practical rules: on a production process, use `strace -c -w -p PID` for a few seconds, or `-e trace=... --seccomp-bpf -f` for a narrow question, never an unfiltered trace for minutes; for anything long-running or high-rate, use the in-kernel tools. Remember that `strace` changes timing: a race can vanish under it (DBG 06), and a timeout can fire because of it.

---

## 6. "It's at 100 % CPU": where is it going?

`svc spin` computes a checksum in a loop.

#!/bin/bash
# spin.sh: a process at 100% CPU, sampled without stopping it for long
./svc spin > /dev/null 2>&1 & P=$!; sleep 0.5
echo "--- ps and pidstat: where the CPU goes (user or system)"
ps -o pid,stat,%cpu,time,comm -p $P
pidstat -u -p $P 1 1 | grep -E 'UID|svc' | head -2
echo "--- the poor man's profiler: 20 gdb stack samples, counted"
for i in $(seq 20); do
  gdb -q -batch -p $P -ex 'bt 3' 2>/dev/null | grep -oE '^#[0-9]+ +(0x[0-9a-f]+ in )?[a-z_]+' | awk '{print $NF}' | tr '\n' ' '; echo
  sleep 0.05
done | sort | uniq -c | sort -rn
s0=$(date +%s.%N); gdb -q -batch -p $P -ex "bt 3" > /dev/null 2>&1; s1=$(date +%s.%N)
printf "one gdb sample took about %.0f ms, and the process is stopped from attach to detach\n" $(echo "($s1 - $s0) * 1000" | bc)
echo "--- perf record with the cpu-clock software event (this VM has no hardware counters), 2 seconds"
perf record -e cpu-clock -F 999 -g -p $P -o /tmp/perf.data -- sleep 2 2>&1 | grep -v '^\[ perf record'
perf report -i /tmp/perf.data --stdio --no-children --sort symbol 2>/dev/null | grep -E "^ +[0-9]" | awk "{print \$1, \$2, \$3}" | head -3
kill $P; wait $P 2>/dev/null; true

```text
--- ps and pidstat: where the CPU goes (user or system)
  PID STAT %CPU     TIME COMMAND
 1793 R     100 00:00:00 svc
19:19:13      UID       PID    %usr %system  %guest   %wait    %CPU   CPU  Command
19:19:14        0      1793  100.00    0.00    0.00    0.00  100.00     1  svc
--- the poor man's profiler: 20 gdb stack samples, counted
     20 checksum main
one gdb sample took about 136 ms, and the process is stopped from attach to detach
--- perf record with the cpu-clock software event (this VM has no hardware counters), 2 seconds
99.95% [.] checksum
0.05% [k] handle_softirqs
```

1. **`pidstat -u`** splits the CPU into user and system time. 100 % user means the program's own code; high system time would point to system calls instead, and `strace -c -p` or `perf trace -s -p` would be the next step.
2. **The poor man's profiler**: attach gdb, take a stack, detach, repeat, count identical stacks. 20 out of 20 samples were in `checksum` called from `main`. It needs only gdb and symbols. A sample took about a tenth of a second here, and the process is stopped from the moment gdb attaches until it detaches, so on a latency-sensitive service a few samples are tolerable and a few hundred are not.
3. **`perf record -p`** samples the stack in the kernel at 999 Hz for two seconds without stopping the process: `checksum` had all but a sample or two. This VM exposes no hardware counters, so the `cpu-clock` software event was used; on real hardware the default `cycles` event is better. `perf top -p PID` shows the same live.

For a multi-threaded process, start with `top -H -p PID` or `pidstat -t` to find the hot thread, then `perf record -t TID` or gdb on that thread. If the hot code is a lock spin or a busy-wait on a flag, the stacks look like a loop around an atomic; DBG 06 covers that case.

---

## 7. Leaks: file descriptors and memory

### 7.1 "Too many open files"

#!/bin/bash
# fdleak.sh: a file-descriptor leak, watched as it grows to the limit
ulimit -n 256
./svc fdleak > /tmp/fdleak.out 2>&1 & P=$!
echo "--- limit, from /proc/$P/limits"
grep 'Max open files' /proc/$P/limits
echo "--- open descriptors over time"
for i in 1 2 3 4 5 6; do echo "after ${i}00 ms  fds: $(ls /proc/$P/fd | wc -l)"; sleep 0.1; done
sleep 1
echo "--- what they are: /proc/$P/fd targets by kind, and lsof's view of two"
ls -l /proc/$P/fd | awk 'NR > 1 {sub(/:.*/, "", $11); print $11}' | sort | uniq -c | sort -rn
lsof -p $P -a -d 10,11 2>/dev/null
echo "--- the program's own error"
cat /tmp/fdleak.out
kill $P; wait $P 2>/dev/null; true

```text
--- limit, from /proc/2024/limits
Max open files            256                  256                  files
--- open descriptors over time
after 100 ms  fds: 4
after 200 ms  fds: 24
after 300 ms  fds: 44
after 400 ms  fds: 64
after 500 ms  fds: 84
after 600 ms  fds: 104
--- what they are: /proc/2024/fd targets by kind, and lsof's view of two
    253 socket
      2 /tmp/fdleak.out
      1 /dev/null
COMMAND  PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
svc     2024 root   10u  sock    0,9      0t0 6994 protocol: TCP
svc     2024 root   11u  sock    0,9      0t0 6995 protocol: TCP
--- the program's own error
pid 2024 mode fdleak
connection 253: socket: Too many open files
```

- **`/proc/PID/limits`** shows the limit the process actually has, which is what matters: it was started with 256, not with the shell's or systemd's default. Services started by systemd take `LimitNOFILE=` from the unit, not from `/etc/security/limits.conf`.
- **Counting `/proc/PID/fd`** over time shows the growth rate; here 20 every 100 ms, so the limit was reached in about a second.
- **Grouping the targets** shows what leaks: 253 sockets. `lsof` adds the protocol: TCP sockets never connected or closed.
- **The program's error** is `EMFILE` from `socket()`. The descriptor count was 256 (253 sockets, stdin, and stdout and stderr on the output file), equal to the limit.

To find the code that opens without closing, trace the opening calls with stacks: `strace -f -k -e trace=socket,openat,accept4 -p PID` for a few seconds, or `bpftrace` counting `ustack` on `sys_enter_socket`. Raising the limit only delays the failure.

### 7.2 Memory that keeps growing

#!/bin/bash
# grow.sh: memory that keeps growing, measured from outside, then asked from inside
./svc grow > /dev/null 2> /tmp/grow.err & P=$!
echo "--- /proc/$P/status over time"
for i in 1 2 3 4; do sleep 0.5; echo "after $((i * 500)) ms  $(grep -E 'VmRSS|VmData' /proc/$P/status | tr -s ' \t' ' ' | tr '\n' ' ')"; done
echo "--- which mappings hold it (largest resident first)"
pmap -x $P | sort -k3 -n -r | head -3
echo "--- glibc's view, printed by the process itself when gdb calls malloc_stats()"
gdb -q -batch -p $P -ex 'call (void) malloc_stats()' > /dev/null 2>&1
cat /tmp/grow.err
kill $P; wait $P 2>/dev/null; true

```text
--- /proc/2060/status over time
after 500 ms  VmRSS: 17864 kB VmData: 17224 kB
after 1000 ms  VmRSS: 37944 kB VmData: 37292 kB
after 1500 ms  VmRSS: 58020 kB VmData: 57364 kB
after 2000 ms  VmRSS: 78100 kB VmData: 77432 kB
--- which mappings hold it (largest resident first)
total kB           79920   78100   76432
0000557057880000   76316   76308   76308 rw---   [ anon ]
00007f6fcc628000    1572    1164       0 r-x-- libc.so.6
--- glibc's view, printed by the process itself when gdb calls malloc_stats()
Arena 0:
system bytes     =   82341888
in use bytes     =   82248880
Total (incl. mmap):
system bytes     =   82341888
in use bytes     =   82248880
max mmap regions =          0
max mmap bytes   =          0
```

- **`VmRSS` and `VmData`** grew about 20 MB every half second: a steady leak, not a cache that fills and stops.
- **`pmap -x`** sorted by resident size shows one large anonymous mapping: the main heap (`brk`). Many large anonymous mappings of 64 MB would point to glibc's per-thread arenas; a growing file mapping or `[stack]` would point elsewhere.
- **`malloc_stats()`**, called with gdb in the running process, prints glibc's own view to the process's stderr: almost all of the heap is "in use", so the memory is allocated and not yet freed. If "system bytes" were far above "in use bytes", the problem would be fragmentation or memory not returned to the system, not a leak; `malloc_trim(0)` called the same way tests that theory.

Calling functions in the target with gdb runs code in it: it stops the process and can deadlock if the call needs a lock the process holds (`malloc_stats` takes the arena locks). Do it on a process you can afford to lose, or on a copy. To find *which* allocations leak, use a heap profiler on a reproduction: LeakSanitizer or Valgrind (DBG 05), `heaptrack`, or `bpftrace` counting `malloc` stacks with uprobes for a short time.

---

## 8. Loader problems: `ldd` and `LD_DEBUG`

`hello` needs `libgreet.so`, which is in `lib/`, a directory the loader does not search.

#!/bin/bash
# ld.sh: a program whose library cannot be found, diagnosed with ldd and LD_DEBUG
echo "--- run it"
./hello
echo "--- ldd"
ldd ./hello | grep -E 'greet|libc'
echo "--- LD_DEBUG=libs: where the loader looked"
LD_DEBUG=libs ./hello 2>&1 | grep -E 'find library=libgreet|search path|trying file' | sed 's/^ *[0-9]*://' | cut -c1-118 | head -8
echo "--- with LD_LIBRARY_PATH=lib, and LD_DEBUG=bindings for the symbol greet"
LD_LIBRARY_PATH=lib LD_DEBUG=bindings ./hello 2>&1 | grep -E "symbol .greet.|hello," | sed 's/^ *[0-9]*://'

```text
--- run it
./hello: error while loading shared libraries: libgreet.so: cannot open shared object file: No such file or directory
--- ldd
        libgreet.so => not found
        libc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007ff81f000000)
--- LD_DEBUG=libs: where the loader looked
        find library=libgreet.so [0]; searching
         search path=/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v4:/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v3:/lib/x86_64-li
          trying file=/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v4/libgreet.so
          trying file=/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v3/libgreet.so
          trying file=/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v2/libgreet.so
          trying file=/lib/x86_64-linux-gnu/libgreet.so
          trying file=/usr/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v4/libgreet.so
          trying file=/usr/lib/x86_64-linux-gnu/glibc-hwcaps/x86-64-v3/libgreet.so
--- with LD_LIBRARY_PATH=lib, and LD_DEBUG=bindings for the symbol greet
        binding file ./hello [0] to lib/libgreet.so [0]: normal symbol `greet'
hello, loader
```

- **`ldd`** marks the missing library as `not found`. Do not run `ldd` on untrusted binaries: for some it executes the program; `objdump -p FILE | grep NEEDED` or `readelf -d` reads the same list safely.
- **`LD_DEBUG=libs`** shows the search: the loader tried the hardware-capability subdirectories (`glibc-hwcaps/x86-64-v4`, `v3`, `v2`) and then the system directories, in order. The order is `DT_RPATH` (if there is no `DT_RUNPATH`), `LD_LIBRARY_PATH`, `DT_RUNPATH`, `/etc/ld.so.cache`, then the default directories (ld.so(8)).
- **`LD_DEBUG=bindings`** shows each symbol and the object it was bound to: `greet` from `lib/libgreet.so`. This answers "which copy of a function is actually being called?" when two libraries define the same symbol.

`LD_DEBUG=help` lists the other categories (`symbols`, `files`, `versions`, `reloc`, `scopes`, `statistics`, `all`), and `LD_DEBUG_OUTPUT=file` writes to `file.PID` instead of stderr. Common real causes: a library installed but `ldconfig` not rerun, a container image missing a package, a `RUNPATH` pointing at the build machine, and a symbol version newer than the installed library (`version 'GLIBC_2.38' not found`, visible with `LD_DEBUG=versions`). `LD_DEBUG` is ignored for set-user-ID programs.

---

## 9. Changing behaviour without a rebuild

### 9.1 An `LD_PRELOAD` shim

A shared library named in `LD_PRELOAD` is searched before all others, so its `fsync` wins; it calls the real one through `dlsym(RTLD_NEXT, "fsync")`.

/* shim.c: an LD_PRELOAD library that wraps fsync: counts and times every call, and can make it fail on demand */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static int (*real_fsync)(int);
static long calls, total_us;
static int fail_every;
static double now_us(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e6 + t.tv_nsec / 1e3; }
__attribute__((constructor)) static void init(void) {
    real_fsync = dlsym(RTLD_NEXT, "fsync");                 /* the next fsync in search order: libc's */
    fail_every = getenv("SHIM_FAIL_EVERY") ? atoi(getenv("SHIM_FAIL_EVERY")) : 0;
}
int fsync(int fd) {
    calls++;
    if (fail_every && calls % fail_every == 0) { errno = EIO; return -1; }   /* fault injection */
    double t = now_us(); int r = real_fsync(fd); total_us += (long)(now_us() - t);
    return r;
}
__attribute__((destructor)) static void report(void) {
    fprintf(stderr, "[shim] fsync called %ld times, %ld us in total\n", calls, total_us);
}

#!/bin/bash
# inject.sh: wrap and break fsync, with an LD_PRELOAD shim and with strace's fault injection
gcc -shared -fPIC -O2 -o shim.so shim.c -ldl
echo "--- LD_PRELOAD shim: count and time"
LD_PRELOAD=./shim.so ./svc slow; echo "exit status $?"
echo "--- LD_PRELOAD shim: every 50th fsync fails with EIO"
SHIM_FAIL_EVERY=50 LD_PRELOAD=./shim.so ./svc slow; echo "exit status $? (the program never noticed)"
echo "--- strace fault injection: the same, without writing any code"
strace -e trace=fsync -e inject=fsync:error=EIO:when=50+50 ./svc slow 2>&1 | grep -E 'INJECTED|exited' | head -5

```text
--- LD_PRELOAD shim: count and time
pid 2313 mode slow
[shim] fsync called 200 times, 43831 us in total
exit status 0
--- LD_PRELOAD shim: every 50th fsync fails with EIO
pid 2314 mode slow
[shim] fsync called 200 times, 41167 us in total
exit status 0 (the program never noticed)
--- strace fault injection: the same, without writing any code
fsync(3)                                = -1 EIO (Input/output error) (INJECTED)
fsync(3)                                = -1 EIO (Input/output error) (INJECTED)
fsync(3)                                = -1 EIO (Input/output error) (INJECTED)
fsync(3)                                = -1 EIO (Input/output error) (INJECTED)
+++ exited with 0 +++
```

The first run measured every `fsync` without changing the program. The second made every 50th `fsync` fail with `EIO`, and the program exited 0: it never checks the return value. That is a real class of bug (data loss on a failing disk is reported as success), found by injecting the failure instead of waiting for a disk to fail.

Limits of `LD_PRELOAD`: it sees only calls that go through the dynamic linker. A static binary, a call inside libc itself (libc calling its own `fsync` internally), a direct `syscall()` and Go programs that make system calls themselves bypass it. It is ignored for set-user-ID programs. And a shim that calls something that calls the wrapped function recurses.

### 9.2 Fault injection with `strace`

`strace -e inject=fsync:error=EIO:when=50+50` does the same in the kernel's view, with no code: the selected call is not executed and returns the error. `when=` takes `N`, `N+` or `N+STEP`; `retval=`, `signal=` and `delay_enter=`/`delay_exit=` inject a return value, a signal or latency. Latency injection is the quickest way to test a timeout path. Both techniques belong in tests too: a test that makes `fsync`, `write` or `malloc` fail is the only way most error paths ever run.

---

## 10. In the kernel: `perf trace` and `bpftrace`

#!/bin/bash
# ebpf.sh: the same questions answered in the kernel, with perf trace and bpftrace
echo "--- perf trace -s: per-syscall summary for one run"
perf trace -s ./svc slow 2>&1 >/dev/null | grep -E '^ +(syscall|-+|fsync|openat|write|close) ' | head -6
echo "--- bpftrace: which files does svc open (an opensnoop in one line)"
bpftrace -q -e 'tracepoint:syscalls:sys_enter_openat /comm == "svc"/ { @[str(args->filename)] = count(); }' -c './svc slow' 2>&1 | grep -v '^pid' | grep -E '^@' | head -6
echo "--- bpftrace: fsync latency histogram, in microseconds"
bpftrace -q -e 'tracepoint:syscalls:sys_enter_fsync /comm == "svc"/ { @s[tid] = nsecs; }
  tracepoint:syscalls:sys_exit_fsync /@s[tid]/ { @us = hist((nsecs - @s[tid]) / 1000); delete(@s[tid]); }
  END { clear(@s); }' -c './svc slow' 2>&1 | grep -vE '^pid|^$|RLIMIT_MEMLOCK'

```text
--- perf trace -s: per-syscall summary for one run
   syscall            calls  errors  total       min       avg       max       stddev
   --------------- --------  ------ -------- --------- --------- ---------     ------
   fsync                200      0    61.050     0.164     0.305     0.989      1.67%
   write                201      0     6.595     0.018     0.033     0.051      0.99%
   openat               202      0     6.554     0.017     0.032     0.073      1.33%
   close                202      0     6.144     0.016     0.030     0.058      1.19%
--- bpftrace: which files does svc open (an opensnoop in one line)
@[/etc/ld.so.cache]: 1
@[/lib/x86_64-linux-gnu/libc.so.6]: 1
@[/var/tmp/svc.journal]: 200
--- bpftrace: fsync latency histogram, in microseconds
@us:
[128, 256)           191 |@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@|
[256, 512)             8 |@@                                                  |
[512, 1K)              1 |                                                    |
```

- **`perf trace -s`** gives the `strace -c -w` summary (calls, errors, total, minimum, average, maximum, in milliseconds) from kernel tracepoints. It can attach to a PID (`-p`), to all processes (`-a`), and add page faults (`-F`) and scheduler events.
- **The `bpftrace` "opensnoop"** counted every `openat` by file name: the loader opened the cache and libc once, and the service opened its journal 200 times, a hint that it should keep it open.
- **The latency histogram** measured each `fsync` from entry to exit in the kernel: almost all between 128 and 512 microseconds, with no slow outliers. A bimodal histogram is the usual sign of two code paths, for example cache hit and miss.

Other one-liners worth having ready (LX 11 explains the language):

```text
# system calls by process, system-wide, until Ctrl-C
bpftrace -e 'tracepoint:raw_syscalls:sys_enter { @[comm] = count(); }'
# who calls fsync, with user stacks
bpftrace -e 'tracepoint:syscalls:sys_enter_fsync /pid == PID/ { @[ustack] = count(); }'
# off-CPU: what a process blocks on, by kernel stack
bpftrace -e 'kprobe:finish_task_switch /pid == PID/ { @[kstack] = count(); }'
# new processes and their arguments
bpftrace -e 'tracepoint:syscalls:sys_enter_execve { printf("%s %s\n", comm, str(args->filename)); }'
```

The BCC tools package (`execsnoop`, `opensnoop`, `biolatency`, `tcplife`, `offcputime`) ships ready-made versions of these. All of them need root or `CAP_BPF` and `CAP_PERFMON`, and a kernel with BPF and BTF; many production kernels have both.

---

## 11. What each tool does to the process

| Tool | Mechanism | Effect on the target |
|---|---|---|
| `ps`, `/proc` files, `ss`, `lsof`, `pmap` | Read kernel state | None |
| `perf record`, `perf top` | Sampling interrupts | Small, proportional to the frequency |
| `bpftrace`, `perf trace` | Kernel probes and tracepoints | Small per event; can add up at millions of events a second |
| `strace --seccomp-bpf -e trace=X` | ptrace stops only on selected calls | Large on those calls, none on others |
| `strace`, `strace -e trace=X` | ptrace stop on every system call | Very large per call (hundreds of times on a call-heavy loop) |
| `ltrace` | Breakpoint on every library call | Very large per call |
| `gdb -p` (stacks) | ptrace stop of all threads | Process frozen for the duration |
| `gdb -p` (`call` a function) | Runs code in the target | Can deadlock or corrupt it |
| `gcore` | Stops and copies the address space | Frozen for seconds on a large process |
| `LD_PRELOAD`, fault injection | Changes behaviour | Intended; only at start or in tests |

Two further constraints: only one tracer can `ptrace` a process at a time (a process already under `strace` cannot be attached by gdb), and ptrace attach may be restricted by Yama (`/proc/sys/kernel/yama/ptrace_scope`) or by container security profiles; root or `CAP_SYS_PTRACE` is then needed.

---

## 12. Common mistakes

- **Restarting first.** The evidence (stacks, descriptors, the peer of a socket, a core) is gone; take it, then restart.
- **Reading `strace -c` as latency.** Default `-c` is CPU time; `fsync` looked cheap until `-w` showed the wait.
- **Leaving an unfiltered `strace` attached to a busy production process.** Several hundred times slower per call; use `-c` for seconds, `--seccomp-bpf`, or in-kernel tools.
- **Forgetting `-f`.** A forking or threaded server looks idle when only its first thread is traced.
- **`kill -9` on a `D` process and expecting it to die.** Read the stack; the fix is usually on the storage or driver side.
- **Assuming a high load average means busy CPUs.** `D` tasks count too.
- **Raising the descriptor limit to "fix" a leak.** The count keeps growing; find the opener.
- **Calling functions with gdb in a process that holds a lock they need.**
- **Running `ldd` on an untrusted binary.**
- **Expecting `LD_PRELOAD` to catch every call.** Static binaries, internal libc calls and raw system calls bypass it.
- **Profiling a VM with `perf record` and the default event**, getting nothing, and concluding `perf` does not work; use `-e cpu-clock` where hardware counters are not exposed.

---

## 13. Interview questions

**Q1. A process is hung. What do you do, in order?**
Record PID and time; `ps -o stat,wchan,time` (blocked or spinning); for blocked, `/proc/PID/stack`, `/proc/PID/syscall`, `/proc/PID/fd` and `ss -p` to find what it waits on; then `strace -p` briefly and gdb thread stacks; `gcore` before restarting.

**Q2. How does `strace` work?**
`ptrace`: it seizes the process and requests a stop at every system call entry and exit; at each stop it reads registers and memory, prints, and resumes. Two context switches per call, during which the tracee waits.

**Q3. What does `strace` cost, and how do you reduce it?**
Hundreds of times slower on call-heavy code in the lab. Use `-c` for a few seconds; `-e trace=` alone does not help because every call still stops; `--seccomp-bpf` installs a seccomp filter so unselected calls do not stop; for long or high-rate tracing use `perf trace` or `bpftrace`.

**Q4. What is the difference between `strace -c` and `strace -c -w`?**
`-c` sums system CPU time per call by default; `-w` sums wall-clock time. In the lab `fsync` used tens of microseconds of CPU but took about 0.3 ms: for latency, use `-w`.

**Q5. What are the process states, and which count towards load average?**
R, S, D, I, T, t, Z. On Linux, R and D count (I does not), so a high load with idle CPUs usually means tasks in D waiting on I/O.

**Q6. Why can't you kill a process in `D`?**
It is in `TASK_UNINTERRUPTIBLE`: signals are not delivered until the kernel operation returns. Some waits use `TASK_KILLABLE` (also shown as `D`), which a fatal signal ends, as the `vfork` parent in the lab showed. The stack tells which.

**Q7. What does `wchan` show, and what replaced its detail?**
The kernel function the task sleeps in. `/proc/PID/stack` shows the whole kernel stack (root only), and `/proc/PID/syscall` the system call and arguments.

**Q8. How do you find what is at the other end of a blocked socket read?**
`/proc/PID/fd` gives the socket inode; `ss -xp` (Unix) or `ss -tp` (TCP) gives the peer and the process holding it; `lsof -p` shows the same. For TCP, `ss -ti` adds queue sizes and retransmissions.

**Q9. A process is at 100 % CPU. How do you find where, without a special build?**
`pidstat -u` for user against system; user: `perf top -p` or `perf record -g -p` (with `-e cpu-clock` in VMs without counters), or a few gdb stack samples; system: `strace -c -p` or `perf trace -s -p`. Per thread first with `top -H`.

**Q10. What is the poor man's profiler, and when is it acceptable?**
Repeated `gdb -batch -ex bt` samples, counted. It needs only gdb and symbols, but each sample freezes the process (about 0.1 s here), so a few samples on a production service are acceptable, many are not.

**Q11. "Too many open files": how do you debug it?**
`/proc/PID/limits` for the real limit, count `/proc/PID/fd` over time for the rate, group targets (sockets, files, pipes), `lsof` for details, then trace the opening calls with stacks (`strace -k`, bpftrace `ustack`). Raising the limit is not a fix.

**Q12. Memory grows. How do you tell a leak from a cache or fragmentation?**
Watch `VmRSS` over time (steady growth against a plateau), `pmap -x` for which mapping grows, and glibc's `malloc_stats`: in use close to system bytes means allocated and not freed; system far above in use means fragmentation or memory not returned. A heap profiler on a reproduction finds the allocation site.

**Q13. How do you debug "error while loading shared libraries"?**
`ldd` or `readelf -d` for the needed list; `LD_DEBUG=libs` for the search path and files tried; check `RUNPATH`, `LD_LIBRARY_PATH`, `ldconfig`; `LD_DEBUG=versions` for symbol versions.

**Q14. In which order does the dynamic loader search for libraries?**
`DT_RPATH` (if no `DT_RUNPATH`), `LD_LIBRARY_PATH`, `DT_RUNPATH`, `/etc/ld.so.cache`, then default directories; `glibc-hwcaps` subdirectories are tried first within each.

**Q15. How does `LD_PRELOAD` interposition work, and what does it miss?**
The preloaded library comes first in symbol lookup, so its definition wins; it reaches the original with `dlsym(RTLD_NEXT, ...)`. It misses static binaries, calls inside the same library, raw system calls and set-user-ID programs.

**Q16. How would you test that a program handles `fsync` failing?**
`strace -e inject=fsync:error=EIO`, or an `LD_PRELOAD` shim, or a fault-injecting filesystem in tests. In the lab the program ignored the error and exited 0.

**Q17. What do `ltrace` and `strace` each see?**
`strace`: system calls (the kernel boundary). `ltrace`: calls into shared libraries through the PLT, including ones that never enter the kernel. `ltrace` is slower and misses internal and `dlsym` calls.

**Q18. When would you use `bpftrace` over `strace`?**
For long-running or high-rate tracing, system-wide questions, latency histograms, kernel functions, and when ptrace cannot be used. The cost per event is small and the process is never stopped.

**Q19. You cannot attach gdb or strace to a process. Why might that be?**
Another tracer is already attached (one at a time), Yama `ptrace_scope`, missing `CAP_SYS_PTRACE` (in containers), or the process is in `D` and cannot stop until its call returns.

**Q20. What does each tool do to the process you are debugging?**
`/proc`, `ss`, `lsof`: nothing. Sampling profilers and eBPF: little. `strace`: stops at each traced call. gdb: freezes it; calling functions runs code in it. `gcore`: freezes it while copying. Choose accordingly on production.

---

## 14. Scenarios and where to practise

All programs and scripts are in [`labs/live_triage/`](labs/live_triage/README.md). Most scripts need root (`/proc/PID/stack`, `perf`, `bpftrace`).

**S1. "The API server stopped answering, but the process is up."**
*Where to practise:* `svc hang` with `hang.sh`.
*Approach:* no restart; state and `wchan`; kernel stack and system call; descriptors and the socket peer with `ss`; per-thread stacks with gdb; `gcore`; then fix the missing timeout on the upstream call.

**S2. "One node is at 100 % CPU and requests time out."**
*Where to practise:* `svc spin` with `spin.sh`.
*Approach:* hot thread with `top -H`; user or system time; `perf record -g` for 10 seconds or a few gdb samples; flame graph (LX 10); compare with a healthy node.

**S3. "Each request takes 300 ms but CPU is idle."**
*Where to practise:* `svc slow` with `strace.sh` and `ebpf.sh`.
*Approach:* `strace -c -w -p` for seconds; the slow call (`fsync`); `-k` or bpftrace `ustack` for who calls it; histogram for the distribution; batch or move the sync off the request path.

**S4. "After two days the service fails with 'Too many open files'."**
*Where to practise:* `svc fdleak` with `fdleak.sh`.
*Approach:* effective limit; growth rate; group descriptors; `lsof`; opener stacks; a test that counts descriptors before and after a request loop.

**S5. "Memory grows until the OOM killer restarts the service every night."**
*Where to practise:* `svc grow` with `grow.sh`.
*Approach:* RSS over time; `pmap`; `malloc_stats`; leak or fragmentation; reproduce under a heap profiler or LeakSanitizer (DBG 05); container memory limits and the OOM killer log (LX 06).

**S6. "The new build works on CI but not on the target: 'cannot open shared object file'."**
*Where to practise:* `hello` with `ld.sh`.
*Approach:* `readelf -d` for `NEEDED` and `RUNPATH`; `LD_DEBUG=libs`; `ldconfig -p`; symbol versions; fix the image or the `RUNPATH`, not the user's environment.

**S7. "We think the service loses data when the disk has errors. Prove it."**
*Where to practise:* `shim.c` and `inject.sh`.
*Approach:* inject `EIO` on `fsync` and `write` with `strace -e inject` or a shim; observe exit status and logs; add error checks; keep the injection as a test.

---

## 15. Strong answers (outlines)

**S1.** (1) Preserve: stacks, fds, core; (2) state and wait channel; (3) the peer; (4) timeouts.
**S2.** (1) Hot thread; (2) user or system; (3) sample stacks; (4) compare with a healthy node.
**S3.** (1) Wall-clock summary; (2) the slow call; (3) its caller; (4) distribution; (5) off the request path.
**S4.** (1) Effective limit; (2) rate; (3) kind; (4) opener stack; (5) regression test.
**S5.** (1) Growth shape; (2) mapping; (3) allocator view; (4) heap profiler on a reproduction.
**S6.** (1) Needed list and RUNPATH; (2) loader search; (3) versions; (4) fix the packaging.
**S7.** (1) Inject; (2) observe; (3) fix; (4) keep as a test.

---

## 16. Cheat sheet

```text
FIRST LOOK  ps -o pid,stat,wchan:30,etime,time,comm -p PID ; ps -L -o tid,stat,wchan:30,time -p PID
            /proc/PID/{status,stack,syscall,wchan,fd,limits,maps,smaps_rollup,sched,environ}
            ss -tpi | ss -xp ; lsof -p PID ; pmap -x PID ; pidstat -u -t -p PID 1
STATES      R run, S sleep, D uninterruptible (counts in load), I idle kthread, T/t stopped, Z zombie
            TASK_KILLABLE shows as D but dies on a fatal signal ; the kernel stack says which
STRACE      strace -c -w -p PID (Ctrl-C after seconds) ; -c alone = CPU time
            -f -tt -T -y -s 256 -o out.txt ; -e trace=file|desc|network|process|%net ; -e status=failed
            -k stacks ; --seccomp-bpf -f -e trace=X (cheap filter) ; -e inject=CALL:error=EIO:when=N+STEP
LTRACE      ltrace -c CMD ; ltrace -e 'fsync+open' CMD   (slow; PLT only)
CPU         top -H -p PID ; perf top -p PID ; perf record -g -p PID [-e cpu-clock] -- sleep 10
            poor man's profiler: for i in 1..N: gdb -p PID -batch -ex "thread apply all bt" | sort | uniq -c
LEAKS       watch 'ls /proc/PID/fd | wc -l' ; grep VmRSS /proc/PID/status ; gdb -p PID -batch -ex 'call (void) malloc_stats()'
LOADER      readelf -d BIN | grep -E 'NEEDED|RUNPATH|RPATH' ; LD_DEBUG=libs|bindings|versions|help ; LD_DEBUG_OUTPUT=f
            order: RPATH(no RUNPATH) > LD_LIBRARY_PATH > RUNPATH > ld.so.cache > /lib,/usr/lib
PRELOAD     LD_PRELOAD=./shim.so CMD ; real = dlsym(RTLD_NEXT, "name") ; misses static, internal, raw syscalls, setuid
EBPF        perf trace -s -p PID ; bpftrace -e 'tracepoint:syscalls:sys_enter_X /pid == PID/ { @[ustack] = count(); }'
            latency: @s[tid] = nsecs at enter ; hist((nsecs - @s[tid]) / 1000) at exit
BEFORE RESTART  gdb -p PID -batch -ex "thread apply all bt" > stacks.txt ; gcore -o core PID ; copy /proc/PID/{fd,maps,status}
```

| Question | Tool, cheapest first |
|---|---|
| Blocked on what? | `wchan`, `/proc/PID/stack`, `/proc/PID/syscall`, `ss -p`, then `strace -p`, gdb |
| CPU where? | `pidstat`, `perf top`/`record`, then gdb samples |
| Slow in which call? | `strace -c -w` (seconds), `perf trace -s`, bpftrace histogram |
| What leaks? | `/proc/PID/fd` and `status` over time, `lsof`, `pmap`, `malloc_stats` |
| Why won't it load? | `readelf -d`, `LD_DEBUG=libs` |
| What if this call fails? | `strace -e inject`, `LD_PRELOAD` shim |

---

## 17. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **Paul Chaignon's blog post and FOSDEM 2020 talk on `strace --seccomp-bpf`**: ptrace overhead from two stops per system call, the seccomp-BPF filter that stops only on selected calls, available since strace 5.3, and the need for `-f` because the filter is inherited.
- **proc_pid_stat(5) and the `ps` manual**: the process state letters, `D` as uninterruptible ("disk") sleep.
- **Discussions of `TASK_KILLABLE`** (LWN and kernel sources summarised): an uninterruptible sleep that fatal signals can end, shown as `D`; `TASK_IDLE` shown as `I` and not counted in the load average.
- **ld.so(8) and Oracle's linker documentation for `LD_DEBUG`**: the `libs`, `bindings`, `symbols`, `versions` and `help` tokens, `LD_DEBUG_OUTPUT`, `LD_PRELOAD`, `LD_BIND_NOW` and the library search order.

**Run fresh for this tutorial** on a 2-CPU Linux 6.18 VM with `gcc` 13.3, glibc 2.39, `strace` 6.8, `ltrace` 0.7.3, gdb 15.1, `perf` 6.8 and `bpftrace`, as root:

- every program and script shown, and every output;
- the overhead table;
- the `D`-state demonstration and its response to `SIGTERM`;
- the `LD_PRELOAD` shim, the `strace` fault injection and the loader traces.

Timings, PIDs, inode numbers and addresses change from run to run; the patterns did not across repeated runs.

Some programs needed changes before their output meant what the text claims, and the text keeps them visible:

- the journal is on `/var/tmp` (ext4), because on `/tmp` (tmpfs) `fsync` returns at once and the "slow" service was not slow;
- `checksum` is `noinline` and its result goes to a `volatile`, because at `-O1` gcc otherwise removed or inlined it and the profiles showed only `main`;
- `fdleak` sleeps every 10 sockets so the growth can be watched before it hits the limit.

**From memory, check before quoting:**

- that the `vfork` parent waits with `TASK_KILLABLE` (consistent with what the run showed, but not read in the source for this tutorial);
- that `perf trace` costs as much as `strace` on a tight loop in general (it did on this run, which was not kept in the table);
- `strace` options `-y`, `-yy`, `-e status=failed`, `-z`, `delay_enter`, `retval=` and `-k` requiring libunwind or libdw;
- that `ldd` can execute the program it inspects;
- `LD_DEBUG` being ignored for set-user-ID programs;
- `LimitNOFILE=` in systemd units;
- the BCC tool names;
- the `CAP_BPF` and `CAP_PERFMON` capabilities;
- Yama `ptrace_scope`.

**Not run, and why:**

- a true `TASK_UNINTERRUPTIBLE` hang (for example a `hard` NFS mount to a dead server): it needs a second machine or a broken device, and leaves an unkillable process behind;
- `perf record` with the hardware `cycles` event: this VM exposes no hardware counters;
- `heaptrack` and BCC tools: not installed;
- multi-threaded versions of the hang and spin cases: the per-thread commands are shown in the text, and DBG 06 runs them on a deadlock.

Earlier and later: [DBG 06](06_concurrency_bugs.md); DBG 08 (record and replay, and the hardest bugs) is next in the [debugging plan](00_plan.md).
