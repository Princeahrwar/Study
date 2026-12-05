# DBG 04: Crashes, core dumps and symbols

*Part of the [debugging plan](00_plan.md) · You need: [DBG 02](02_gdb_fundamentals.md) and [DBG 03](03_gdb_advanced.md) (gdb, frames, registers), [OS 03](../05_operating_systems/00_plan.md) (signals and processes), [C 01](../02_c_language/01_types_conversions_and_undefined_behavior.md) (undefined behaviour) and [CO 07](../04_computer_organization/00_plan.md) (the stack and calling convention)*

Most crashes are not debugged live. They happen on a customer's device, in a container that has already restarted, or once a day on one server in a thousand, and you get what was saved at the moment of death. Interviews for platform and embedded roles probe exactly this:

- "A program crashes once a day in production. How do you capture enough to fix it?"
- "You have a core dump from a stripped binary. How do you get line numbers?"
- "Why is this backtrace full of `??`?"
- "What is safe to do in a SIGSEGV handler?"

A weak answer is "enable core dumps and open it in gdb". A strong answer covers the whole chain:

- what each signal means and what `si_code` and `si_addr` add to it;
- how the kernel decides whether and where to write a core;
- how a stripped binary is matched to its debug information by **build ID**;
- why caller frames need "address minus one";
- why backtraces break and how to read a broken one;
- what an in-process handler may do;
- how products collect crashes at scale.

This tutorial builds each piece and runs it:

- eight crashes, one for each common signal;
- core dumps to files and through a pipe to a collector program;
- a post-mortem session that recovers even the program's unflushed output;
- a stripped binary whose debug information is found by build ID, first in a local directory and then from a local `debuginfod` server;
- a crash handler, with and without an alternate stack;
- a smashed stack;
- the same crash unwound four ways, with and without frame pointers and unwind tables.

All of it ran on Linux 6.18 with `gcc` 13.3, `gdb` 15.1, glibc 2.39 and elfutils 0.190.

**By the end you can:**

- name what `SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGFPE` and `SIGILL` usually mean, and read `si_code` and `si_addr`;
- make a system write cores (`ulimit -c`, `core_pattern`, pipe handlers and `systemd-coredump`) and say why a core was not written;
- run a post-mortem session: backtrace, frames, variables, the faulting instruction, and memory such as unflushed buffers;
- ship stripped binaries and still debug them: separate debug files, build IDs, `.gnu_debuglink`, `debuginfod`;
- turn addresses into lines with `addr2line`, `eu-stack` and `nm`, accounting for position-independent load addresses and return addresses;
- explain unwinding by frame pointers and by DWARF CFI, why a backtrace comes out corrupt, and how to recover the real callers from raw stack memory;
- write a crash handler that is safe in a signal context, survives stack overflow and still produces a core;
- describe minidumps and how crashes are collected from embedded devices.

---

## 1. What a crash is

A crash on Linux is a **signal whose default action is to terminate the process and dump core**. The kernel sends it when the CPU raises an exception the kernel cannot resolve (an access to unmapped memory, a divide by zero, an invalid instruction). The process can also send one to itself (`abort()` raises `SIGABRT`). The kernel fills a `siginfo_t` with the signal number, a **code** saying why, and for memory faults the **faulting address**. A handler receives it, and gdb shows it as `$_siginfo`.

`crashes.c` produces each of the usual ones on request:

```c
/* crashes.c: one way to get each of the signals that end a program with a core dump */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static int depth(int n) { volatile char pad[512]; pad[0] = (char)n; return depth(n + 1) + pad[0]; }

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "segv";
    if (!strcmp(m, "segv"))  { int *p = NULL; return *p; }                 /* read through NULL */
    if (!strcmp(m, "wild"))  { int *p = (int *)0xdeadbeef0; *p = 1; }       /* write to an unmapped address */
    if (!strcmp(m, "ro"))    { char *s = (char *)"literal"; s[0] = 'L'; }   /* write to read-only memory */
    if (!strcmp(m, "stack")) return depth(0);                                /* unbounded recursion */
    if (!strcmp(m, "bus"))   {                                               /* touch a mapping past the end of its file */
        int fd = open("/tmp/bus.dat", O_RDWR | O_CREAT | O_TRUNC, 0600);
        ftruncate(fd, 4096);
        char *p = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        p[4096] = 1;
    }
    if (!strcmp(m, "abrt"))  { char *p = malloc(16); free(p); free(p); }    /* double free: glibc aborts */
    if (!strcmp(m, "fpe"))   { volatile int z = 0; return 10 / z; }          /* integer division by zero */
    if (!strcmp(m, "ill"))   __builtin_trap();                               /* ud2 on x86 */
    puts("no crash");
    return 0;
}
```

```sh
#!/bin/sh
# sigs.sh: run each crash under gdb and print the signal, its si_code and the faulting address
for m in segv wild ro stack bus abrt fpe ill; do
  gdb -q -batch -ex run -ex 'printf "%-6s %-8s si_code=%d si_addr=%p  pc: ", "'$m'", $_siginfo.si_signo == 11 ? "SIGSEGV" : $_siginfo.si_signo == 7 ? "SIGBUS" : $_siginfo.si_signo == 6 ? "SIGABRT" : $_siginfo.si_signo == 8 ? "SIGFPE" : "SIGILL", $_siginfo.si_code, $_siginfo._sifields._sigfault.si_addr' -ex 'x/i $pc' --args ./crashes $m 2>&1 | grep -E '^(segv|wild|ro|stack|bus|abrt|fpe|ill) '
done
```

```text
$ ./sigs.sh
segv   SIGSEGV  si_code=1 si_addr=(nil)  pc: => 0x5555555552df <main+84>:       mov    (%rax),%eax
wild   SIGSEGV  si_code=1 si_addr=0xdeadbeef0  pc: => 0x555555555312 <main+135>:        movl   $0x1,(%rax)
ro     SIGSEGV  si_code=2 si_addr=0x555555556011  pc: => 0x555555555341 <main+182>:     movb   $0x4c,(%rax)
stack  SIGSEGV  si_code=1 si_addr=0x7fffff7feeac  pc: => 0x555555555238 <depth+15>:     mov    %edi,-0x214(%rbp)
bus    SIGBUS   si_code=2 si_addr=0x7ffff7fba000  pc: => 0x5555555553ea <main+351>:     movb   $0x1,(%rax)
abrt   SIGABRT  si_code=-6 si_addr=0x92a  pc: => 0x7ffff7c9ec0c <__GI___pthread_kill+284>:      mov    %eax,%r14d
fpe    SIGFPE   si_code=1 si_addr=0x555555555457  pc: => 0x555555555457 <main+460>:     idiv   %ecx
ill    SIGILL   si_code=2 si_addr=0x555555555475  pc: => 0x555555555475 <main+490>:     ud2
```

| Signal | Codes seen here | What it usually means | Look at |
|---|---|---|---|
| `SIGSEGV` | 1 (`SEGV_MAPERR`): no mapping at that address; 2 (`SEGV_ACCERR`): mapped but not with that permission | NULL or near-NULL pointer (address 0 or a small offset), wild or freed pointer, write to read-only data (`ro` hit `.rodata`), stack overflow (an address just below the stack) | `si_addr`, the instruction, the register it used |
| `SIGBUS` | 2 (`BUS_ADRERR`): the address is mapped but has no backing | A memory-mapped file accessed past its end (the file shrank, or was smaller than the mapping), also misaligned access on some architectures | Mapped files, `ftruncate`, NFS |
| `SIGABRT` | -6 (`SI_TKILL`): sent by the process itself | `abort()`: an `assert`, glibc detecting heap corruption (`free(): double free detected`), `std::terminate`, the stack protector | The message on stderr, then the frames above `abort` |
| `SIGFPE` | 1 (`FPE_INTDIV`) | Integer division by zero or `INT_MIN / -1`; floating-point errors only if traps are enabled | The divisor |
| `SIGILL` | 2 (`ILL_ILLOPN`) | `__builtin_trap()` or `ud2` (compilers emit it for some undefined behaviour), a jump into data, an instruction the CPU lacks (built for a newer ISA) | `x/i $pc`, the build flags |

Three readings worth practising:

- **A small `si_addr` such as 0x8 means a NULL pointer to a structure**, and the number is the offset of the field (section 3 shows one).
- **An address just below the stack mapping** (here 0x7fffff7feebc) is a stack overflow. The stack is fixed in size (8 MiB by default) and the guard page below it catches the overflow.
- **For `SIGABRT` the address field is meaningless.** The signal was sent, not caused by a fault: that field carries the sender's PID and UID instead.

---

## 2. Getting a core dump

### 2.1 When the kernel writes one

On a fatal "core" signal the kernel writes the process's memory, registers and thread states as an ELF file, **if** all of these hold:

- the core size limit (`RLIMIT_CORE`, the shell's `ulimit -c`) is not 0;
- the target directory exists and is writable;
- the process is dumpable (not a set-user-ID program, unless `fs.suid_dumpable` allows it);
- the kernel was built with core dump support.

Where it goes is set by `/proc/sys/kernel/core_pattern`:

- a **file path template** with specifiers such as `%e` (executable name), `%p` (PID), `%s` (signal number) and `%t` (time);
- or a **pipe** to a program (a pattern starting with `|`) that receives the core on its standard input.

```sh
#!/bin/bash
# core1.sh: let the program dump core, then debug the core
rm -f /tmp/cores/core.orders.*
echo "core_pattern: $(cat /proc/sys/kernel/core_pattern)"
ulimit -S -c 0;        ./orders; echo "exit status $? (ulimit -c 0)"; ls /tmp/cores | grep -c orders
ulimit -S -c unlimited; ./orders; echo "exit status $? (ulimit -c unlimited)"
ls -l /tmp/cores/ | awk '/orders/ {print $5, $9}'
```

```text
$ ./core1.sh
core_pattern: /tmp/cores/core.%e.%p.%s
./core1.sh: line 5:  2370 Segmentation fault      ./orders
exit status 139 (ulimit -c 0)
0
./core1.sh: line 6:  2373 Segmentation fault      (core dumped) ./orders
exit status 139 (ulimit -c unlimited)
475136 core.orders.2373.11
```

The same crash produced no core with the limit at 0 and a 475 KB core with it raised. The shell reports `(core dumped)` only when one was written; exit status 139 is 128 + 11 (`SIGSEGV`) either way. One detail cost time here: `ulimit -c unlimited` raises both the soft and the hard limit, and raising the hard limit needs `CAP_SYS_RESOURCE`, which this sandbox lacks. Raising only the soft limit (`ulimit -S -c unlimited`) needs no privilege. Service managers set the limit for their services (`LimitCORE=` in a systemd unit, `--ulimit core=` for a container), so set it there, not in your shell.

`/proc/PID/coredump_filter` selects which kinds of mappings are written (for example, private and shared anonymous memory, file-backed mappings, huge pages), and `madvise(MADV_DONTDUMP)` excludes a region. Use them to keep large caches or secrets out of cores.

### 2.2 Piping cores to a collector

Distributions do not write files into the working directory. They pipe each core to a collector:

- `systemd-coredump` on most systemd systems, with a pattern like `|/usr/lib/systemd/systemd-coredump %P %u %g %s %t %c %h`; `coredumpctl list` and `coredumpctl gdb` then retrieve the cores;
- `apport` on Ubuntu desktops.

Writing a minimal one shows what they do:

```sh
#!/bin/sh
# collect.sh: a minimal core collector, run by the kernel for each crash (core_pattern = |collect.sh %P %e %s %t)
# The core arrives on stdin. The crashed process still exists, so /proc/PID can be read before it is reaped.
pid=$1; exe=$2; sig=$3; t=$4
dir=/tmp/crashes/$exe.$pid.$t
mkdir -p "$dir"
cat /proc/$pid/cmdline | tr '\0' ' ' > "$dir/cmdline"
cp /proc/$pid/maps "$dir/maps"
readlink /proc/$pid/exe > "$dir/exe"
echo "signal $sig" > "$dir/info"
gzip -1 > "$dir/core.gz"                      # compress the core as it streams in
```

```sh
#!/bin/bash
# pipe.sh: hand cores to a program instead of writing a file
rm -rf /tmp/crashes
old=$(cat /proc/sys/kernel/core_pattern)
echo "|$PWD/collect.sh %P %e %s %t" > /proc/sys/kernel/core_pattern
cat /proc/sys/kernel/core_pattern
ulimit -S -c 0                                # note: no core size limit needed in pipe mode
./orders > /dev/null; echo "exit status $?"
sleep 0.5
echo "$old" > /proc/sys/kernel/core_pattern
find /tmp/crashes -type f | sort | xargs ls -l | awk '{print $5, $9}'
cat /tmp/crashes/*/cmdline; echo; cat /tmp/crashes/*/info
gunzip -c /tmp/crashes/*/core.gz > /tmp/crashes/core
gdb -q -batch -ex bt ./orders /tmp/crashes/core 2>&1 | grep '^#'
```

```text
$ ./pipe.sh
|/home/claude/dbg04/prog/collect.sh %P %e %s %t
./pipe.sh: line 8:  2382 Segmentation fault      (core dumped) ./orders > /dev/null
exit status 139
9 /tmp/crashes/orders.2382.1796495799/cmdline
31368 /tmp/crashes/orders.2382.1796495799/core.gz
31 /tmp/crashes/orders.2382.1796495799/exe
10 /tmp/crashes/orders.2382.1796495799/info
2304 /tmp/crashes/orders.2382.1796495799/maps
./orders
signal 11
#0  price (o=0x7ffdf48dba50) at orders.c:17
#0  price (o=0x7ffdf48dba50) at orders.c:17
#1  main () at orders.c:23
```

Three properties of pipe mode, all visible here:

- **`RLIMIT_CORE` is ignored** (the limit was 0 and the core still arrived), so a pipe-based setup works even when every service runs with the default limit.
- **The crashed process still exists while the collector runs**, so the collector can read `/proc/PID` (command line, mappings, open files, environment). The kernel waits for the collector before reaping the process, and `kernel.core_pipe_limit` caps how many can be collected in parallel.
- **The collector can compress, rate-limit and forward.** The 475 KB core became 31 KB gzipped, mostly zeros. Production collectors also drop cores of the same crash signature after the first few, and upload the rest with metadata.

```mermaid
flowchart TD
  F["fatal signal with default action 'core'"] --> D{"dumpable? CONFIG_COREDUMP?"}
  D -- no --> X["no core"]
  D -- yes --> P{"core_pattern starts with | ?"}
  P -- "no: a file template" --> L{"RLIMIT_CORE > 0 and directory writable?"}
  L -- no --> X
  L -- yes --> W["kernel writes core file<br/>(coredump_filter, MADV_DONTDUMP decide what)"]
  P -- "yes: a pipe" --> C["kernel runs the collector, core on its stdin<br/>RLIMIT_CORE ignored; /proc/PID still readable"]
  C --> S["systemd-coredump, apport or your own:<br/>compress, deduplicate, store, upload"]
```

### 2.3 A core without a crash: `gcore`

For a hung or misbehaving process, take a core and let it continue:

```sh
#!/bin/bash
# gc.sh: take a core of a running process without stopping it for long
sleep 30 & P=$!
sleep 0.2
gcore -o /tmp/cores/live $P 2>&1 | tail -1
ls -l /tmp/cores/live.$P | awk '{print $5, $9}'
ps -o pid,stat,comm -p $P
kill $P
```

```text
$ ./gc.sh
[Inferior 1 (process 2406) detached]
627640 /tmp/cores/live.2406
  PID STAT COMMAND
 2406 S    sleep
```

`gcore` attached, wrote the core and detached, and the process carried on (`S`, sleeping, as before). The process is stopped while the core is written, for a time that grows with its memory, so on a large production process do it once and deliberately.

---

## 3. A post-mortem session

`orders` prices four orders; one customer, `umbrella`, is not in the table, and `find_customer` returns NULL. It was built with `-g -O2`, like real release builds with symbols:

```c
/* orders.c: price a list of orders; one customer is missing from the table */
#include <stdio.h>
#include <string.h>

struct customer { const char *name; int discount_pct; };
struct order { const char *customer; int cents; };

static struct customer customers[] = { {"acme", 10}, {"globex", 0}, {"initech", 25} };

static struct customer *find_customer(const char *name) {
    for (size_t i = 0; i < sizeof customers / sizeof customers[0]; i++)
        if (strcmp(customers[i].name, name) == 0) return &customers[i];
    return NULL;                                        /* not found */
}
static int price(const struct order *o) {
    struct customer *c = find_customer(o->customer);
    return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
}
int main(void) {
    struct order orders[] = { {"acme", 1000}, {"initech", 400}, {"umbrella", 250}, {"globex", 999} };
    long total = 0;
    for (size_t i = 0; i < sizeof orders / sizeof orders[0]; i++) {
        total += price(&orders[i]);
        printf("order %zu ok, running total %ld\n", i, total);
    }
    printf("total %ld\n", total);
    return 0;
}
```

The first `core1.sh` run printed nothing from the program's `printf`s. Its output went to a pipe, so stdio buffered it, and the buffer died with the process. The core still has it:

```text
set pagination off
bt
info frame
print o
print *o
print c
info locals
frame 1
info locals
print i
print orders[i]
print $_siginfo._sifields._sigfault.si_addr
x/i $pc
frame 0
x/i $pc
info registers rax rdx
x/s stdout->_IO_buf_base
```

```text
$ gdb -q -batch -x pm.gdb ./orders /tmp/cores/core.orders.*.11
Core was generated by `./orders'.
Program terminated with signal SIGSEGV, Segmentation fault.
#0  price (o=0x7ffe13efffb0) at orders.c:17
17          return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
#0  price (o=0x7ffe13efffb0) at orders.c:17
#1  main () at orders.c:23
Stack level 0, frame at 0x7ffe13f00020:
 rip = 0x55e67157b0a0 in price (orders.c:17); saved rip = 0x7f521ac2a1ca
 inlined into frame 1
 source language c.
 Arglist at unknown address.
 Locals at unknown address, Previous frame's sp in rsp
$1 = (const struct order *) 0x7ffe13efffb0
$2 = {customer = 0x55e67157c011 "umbrella", cents = 250}
$3 = (struct customer *) 0x0
c = 0x0
c = <optimized out>
#1  main () at orders.c:23
23              total += price(&orders[i]);
i = 2
orders = {{customer = 0x55e67157c004 "acme", cents = 1000}, {customer = 0x55e67157c009 "initech", cents = 400}, {customer = 0x55e67157c011 "umbrella", cents = 250}, {customer = 0x55e67157c01a "globex", cents = 999}}
total = 1200
$4 = 2
$5 = {customer = 0x55e67157c011 "umbrella", cents = 250}
$6 = (void *) 0x8
=> 0x55e67157b0a0 <main.cold>:  mov    0x8,%eax
#0  price (o=0x7ffe13efffb0) at orders.c:17
17          return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
=> 0x55e67157b0a0 <main.cold>:  mov    0x8,%eax
rax            0xfffffff4          4294967284
rdx            0x0                 0
0x55e6a653e2a0: "order 0 ok, running total 900\norder 1 ok, running total 1200\n"
```

How to read it, in the order you would work:

1. **The stop line and `bt`**: `SIGSEGV` in `price` at line 17, called from `main` at line 23. `info frame` says `inlined into frame 1`: at `-O2`, `price` and `find_customer` were inlined into `main`, and gdb rebuilt the logical frames from the DWARF inline information. The machine code is in `main.cold`, a section gcc uses for code it thinks is rarely run.
2. **The data**: `o` is the third order (`umbrella`, 250 cents), `c` is NULL, and in `main` `i` is 2 and `total` 1200. Orders 0 and 1 were priced, which matches the code.
3. **The faulting address is 0x8**, and the instruction is `mov 0x8,%eax`: a load from address 8. `discount_pct` is at offset 8 in `struct customer` (after an 8-byte pointer), so this is `c->discount_pct` with `c == NULL`. The compiler had already folded the NULL into the address. That is why `rdx` is 0 and no register holds `c`.
4. **The lost output**: `stdout->_IO_buf_base` (a glibc internal, from memory) points at the buffer, which holds both lines the program printed but never flushed. In a real incident that is the program's last log lines.

The core also holds every thread's stack (`thread apply all bt`), the heap, and the mapped libraries' state, but not the files, sockets or other processes. Debugging a core needs **the same binary and libraries** that produced it. A different build, even from the same source, has different addresses, and gdb will show nonsense or refuse. That is what build IDs solve.

---

## 4. Stripped binaries and debug information

### 4.1 Split, strip, link

Shipping binaries with full debug information makes them larger and gives away the source structure, so products ship **stripped** binaries and keep the debug information apart:

```sh
#!/bin/bash
# strip.sh: ship a stripped binary, keep its debug information apart, find it again by build ID
set -e
mkdir -p ship debug && rm -f ship/orders debug/orders.debug
gcc -g -O2 -Wall -o orders.full orders.c
objcopy --only-keep-debug orders.full debug/orders.debug     # everything gdb needs, nothing that runs
objcopy --strip-all orders.full ship/orders                  # what goes to the device or the container
objcopy --add-gnu-debuglink=debug/orders.debug ship/orders   # a name and a CRC, as a hint
ls -l orders.full ship/orders debug/orders.debug | awk '{print $5, $9}'
echo "--- build IDs"
readelf -n orders.full        | awk '/Build ID/ {print "orders.full        ", $3}'
readelf -n ship/orders        | awk '/Build ID/ {print "ship/orders        ", $3}'
readelf -n debug/orders.debug 2>/dev/null | awk '/Build ID/ {print "debug/orders.debug ", $3}'
echo "--- sections left in the shipped binary"
readelf -S -W ship/orders | grep -o ' \.[a-zA-Z_.-]*[a-zA-Z]' | tr -d '\n'; echo
echo "--- symbols"
nm ship/orders 2>&1 | head -1
nm debug/orders.debug | grep -E ' (price|find_customer|main)'
```

```text
$ ./strip.sh
8344 debug/orders.debug
19768 orders.full
14640 ship/orders
--- build IDs
orders.full         ecd58e556acbc1dc5ecb679642b3aa06d297614f
ship/orders         ecd58e556acbc1dc5ecb679642b3aa06d297614f
debug/orders.debug  ecd58e556acbc1dc5ecb679642b3aa06d297614f
--- sections left in the shipped binary
 .interp .note.gnu.property .note.gnu.build-id .note.ABI-tag .gnu.hash .dynsym .dynstr .gnu.version .gnu.version_r .rela.dyn .rela.plt .init .plt .plt.got .plt.sec .text .fini .rodata .eh_frame_hdr .eh_frame .init_array .fini_array .dynamic .got .data .bss .comment .gnu_debuglink .shstrtab
--- symbols
nm: ship/orders: no symbols
00000000000010b0 T main
00000000000010a0 t main.cold
```

- **`--only-keep-debug`** writes a file with the DWARF and the symbol table but no loadable content; **`--strip-all`** removes both from the shipped binary. Here 19.8 KB became 14.6 KB shipped plus 8.3 KB of debug data; for real programs debug information is often several times the code size.
- **All three files carry the same build ID**, a hash the linker stored in the `.note.gnu.build-id` note. It is the only reliable way to match a binary, a core and a debug file: names and version strings lie, and the build ID changes whenever the bytes do.
- **What survives stripping**: `.dynsym` (only the symbols needed for dynamic linking, none of them `main` or `price` here, so `nm` finds no symbols), and **`.eh_frame` with `.eh_frame_hdr`**, the unwind tables. These are loaded sections needed at run time for C++ exceptions and `backtrace()`, so `strip` keeps them. That is why the stripped binary in the next step still unwinds correctly.
- **`.gnu_debuglink`** stores just a file name and a CRC. gdb looks for that name next to the binary, in a `.debug` subdirectory, and under the global debug directory. It is a hint; the build ID is the identity.
- `nm` on the debug file shows only `main` and `main.cold`: `price` and `find_customer` were inlined and have no symbol. Their names live only in the DWARF.

### 4.2 Finding the debug file by build ID

The stripped binary crashes and writes a core (`core2.sh` runs it the same way as before). gdb first gets no help, then finds the debug file under `.build-id/xx/rest.debug`:

```sh
#!/bin/bash
# sym.sh: the same core, read with no debug information, then found by build ID, then from a debuginfod server
CORE=$(ls /tmp/cores/core.orders.* | head -1)
G="gdb -q -batch -iex 'set debuginfod enabled off'"
echo "=== 1. stripped binary, debug file not where gdb looks"
eval $G -ex bt ship/orders $CORE 2>&1 | grep -v libthread_db
echo "=== 2. debug file installed under .build-id/xx/rest.debug"
ID=$(readelf -n ship/orders | awk '/Build ID/ {print $3}')
mkdir -p symstore/.build-id/${ID:0:2}
cp debug/orders.debug symstore/.build-id/${ID:0:2}/${ID:2}.debug
find symstore -type f
eval $G -iex "'set debug-file-directory $PWD/symstore'" -ex bt -ex "'info symbol \$pc'" ship/orders $CORE 2>&1 | grep -v libthread_db
```

```text
$ ./core2.sh && ./sym.sh
./core2.sh: line 5:  2459 Segmentation fault      (core dumped) ./ship/orders > /dev/null
core.orders.2459.11
=== 1. stripped binary, debug file not where gdb looks
[New LWP 2459]
Core was generated by `./ship/orders'.
Program terminated with signal SIGSEGV, Segmentation fault.
#0  0x000055cbb2eee0a0 in ?? ()
#0  0x000055cbb2eee0a0 in ?? ()
#1  0x00007f635b62a1ca in __libc_start_call_main (main=main@entry=0x55cbb2eee0b0, argc=argc@entry=1, argv=argv@entry=0x7fff9f2c70a8) at ../sysdeps/nptl/libc_start_call_main.h:58
#2  0x00007f635b62a28b in __libc_start_main_impl (main=0x55cbb2eee0b0, argc=1, argv=0x7fff9f2c70a8, init=<optimized out>, fini=<optimized out>, rtld_fini=<optimized out>, stack_end=0x7fff9f2c7098) at ../csu/libc-start.c:360
#3  0x000055cbb2eee245 in ?? ()
=== 2. debug file installed under .build-id/xx/rest.debug
symstore/.build-id/ec/d58e556acbc1dc5ecb679642b3aa06d297614f.debug
[New LWP 2459]
Core was generated by `./ship/orders'.
Program terminated with signal SIGSEGV, Segmentation fault.
#0  price (o=0x7fff9f2c6f20) at orders.c:17
17          return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
#0  price (o=0x7fff9f2c6f20) at orders.c:17
#1  main () at orders.c:23
main[cold] in section .text of /home/claude/dbg04/prog/ship/orders
```

Without debug information gdb still unwound the stack, from `.eh_frame`. Its frames are right but nameless: `0x...0a0 in ?? ()`, and `__libc_start_call_main` called it. The C library has names and lines because this system has its debug information installed under `/usr/lib/debug/.build-id`, the same mechanism. With the debug file placed under the build-ID path, the identical core gives `price` at `orders.c:17` called from `main` at line 23. Nothing about the shipped binary or the core changed.

### 4.3 debuginfod: debug files from a server

Copying debug files around by hand does not scale. **`debuginfod`** (from elfutils) is an HTTP server that indexes debug files, executables and sources, and answers requests by build ID. gdb, `eu-stack`, `perf`, `systemtap` and Valgrind are its clients. Several distributions, including Ubuntu, run public servers for their packages. A company runs one for its own builds:

```sh
#!/bin/bash
# dif.sh: serve the debug files from a local debuginfod, and let gdb fetch them by build ID
CORE=$(ls /tmp/cores/core.orders.* | head -1)
ID=$(readelf -n ship/orders | awk '/Build ID/ {print $3}')
rm -rf /tmp/dicache /tmp/di.sqlite
debuginfod -d /tmp/di.sqlite -p 8002 -F debug > /tmp/debuginfod.log 2>&1 &
SERVER=$!
for i in $(seq 1 50); do curl -s localhost:8002/metrics | grep -q 'scanned_files_total.*[1-9]' && break; sleep 0.2; done
export DEBUGINFOD_URLS=http://localhost:8002 DEBUGINFOD_CACHE_PATH=/tmp/dicache
echo "=== debuginfod-find debuginfo $ID"
debuginfod-find debuginfo $ID
echo "=== gdb with an empty cache: only the server can help"
rm -rf /tmp/dicache
gdb -q -batch -iex 'set debuginfod enabled on' -ex bt ship/orders $CORE 2>&1 | grep -v libthread_db
kill $SERVER
```

```text
$ ./dif.sh
=== debuginfod-find debuginfo ecd58e556acbc1dc5ecb679642b3aa06d297614f
/tmp/dicache/ecd58e556acbc1dc5ecb679642b3aa06d297614f/debuginfo
=== gdb with an empty cache: only the server can help
Downloading separate debug info for /home/claude/dbg04/prog/ship/orders...
Downloading separate debug info for system-supplied DSO at 0x7f635b9a8000...
Core was generated by `./ship/orders'.
Program terminated with signal SIGSEGV, Segmentation fault.
#0  price (o=0x7fff9f2c6f20) at orders.c:17
17          return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
#0  price (o=0x7fff9f2c6f20) at orders.c:17
#1  main () at orders.c:23
```

gdb asked the server for the debug information of each object in the core by build ID, cached it in `DEBUGINFOD_CACHE_PATH`, and produced the full backtrace. It also fetched one for the vDSO, the small library the kernel maps into every process. The workflow this enables:

1. The build system uploads every build's debug files (or the unstripped binaries) to the server.
2. Devices run stripped binaries and send back cores or minidumps.
3. Any engineer's gdb resolves them with no manual matching.

`debuginfod-find source BUILD-ID PATH` fetches source files the same way.

```mermaid
flowchart LR
  B["build: gcc -g, linker writes build ID"] --> S1["strip: ship the binary"]
  B --> S2["objcopy --only-keep-debug:<br/>debug file, same build ID"]
  S2 --> St[("symbol store:<br/>.build-id/ab/cdef.debug<br/>or a debuginfod server")]
  S1 --> Dev["device or server crashes:<br/>core or minidump"]
  Dev --> G["gdb, eu-stack, perf:<br/>read build ID from the core's mappings"]
  St -- "lookup by build ID" --> G
```

---

## 5. From addresses to lines

### 5.1 A crash handler's backtrace, decoded offline

Many programs print their own backtrace when they crash (section 7 builds the handler). From a stripped position-independent executable (PIE), each line is `module(+offset)[runtime address]`. The **offset** is what to decode, because a PIE is loaded at a random base address each run:

```sh
#!/bin/bash
# h1.sh: the crash handler's output from a stripped binary, turned back into source lines
ulimit -S -c unlimited; rm -f /tmp/cores/core.handler.*
cd ship
./handler null 2> ../crash.log; echo "exit status $?"
cd ..
cat crash.log; ls /tmp/cores | grep handler
echo "--- offsets in the log, through addr2line on the debug file"
grep -o 'handler(+0x[0-9a-f]*)' crash.log | grep -o '0x[0-9a-f]*' | xargs addr2line -e debug/handler.debug -f -i -p
echo "--- the same, with 1 subtracted from return addresses (every frame after the faulting one)"
grep -o 'handler(+0x[0-9a-f]*)' crash.log | grep -o '0x[0-9a-f]*' | awk 'NR <= 2 {print; next} {printf "0x%x\n", strtonum($1) - 1}' | xargs addr2line -e debug/handler.debug -f -i -p
```

```text
$ ./h1.sh
./h1.sh: line 5:  2534 Segmentation fault      (core dumped) ./handler null 2> ../crash.log
exit status 139
*** fatal signal SIGSEGV at address 0x0000000000000003
./handler(+0x15f2)[0x55906e50b5f2]
/lib/x86_64-linux-gnu/libc.so.6(+0x45330)[0x7f047d445330]
./handler(+0x14a0)[0x55906e50b4a0]
./handler(+0x14b5)[0x55906e50b4b5]
./handler(+0x1332)[0x55906e50b332]
/lib/x86_64-linux-gnu/libc.so.6(+0x2a1ca)[0x7f047d42a1ca]
/lib/x86_64-linux-gnu/libc.so.6(__libc_start_main+0x8b)[0x7f047d42a28b]
./handler(+0x1385)[0x55906e50b385]
core.handler.2534.11
--- offsets in the log, through addr2line on the debug file
on_crash at /home/claude/dbg04/prog/handler.c:20
parse at /home/claude/dbg04/prog/handler.c:36
handle_request.constprop.0 at /home/claude/dbg04/prog/handler.c:37
main at /home/claude/dbg04/prog/handler.c:44 (discriminator 1)
_start at ??:?
--- the same, with 1 subtracted from return addresses (every frame after the faulting one)
on_crash at /home/claude/dbg04/prog/handler.c:20
parse at /home/claude/dbg04/prog/handler.c:36
handle_request at /home/claude/dbg04/prog/handler.c:37
main at /home/claude/dbg04/prog/handler.c:43 (discriminator 1)
_start at ??:?
```

- **The frames**: `on_crash` (the handler itself), libc's signal return trampoline, `parse` (the faulting instruction), `handle_request`, `main`, then libc's start-up. `addr2line -e DEBUGFILE -f -i -p OFFSET` gave function and line; `-i` also prints the chain of inlined functions at that address, and `.constprop.0` marks a copy of `handle_request` specialised for its constant argument.
- **Return addresses need minus one.** Every frame after the faulting one records a return address, the instruction **after** the call. That instruction can belong to the next source line. Raw, `main`'s address decoded to line 44, which is the wrong line. One byte earlier, inside the call instruction, gives line 43, where `handle_request` is actually called. gdb and `eu-stack` subtract one for caller frames automatically. With `addr2line`, you must do it yourself.
- **The runtime address is the base plus the offset.** In section 5.2 the mappings show this run's base.

### 5.2 Load addresses and `eu-stack`

```sh
#!/bin/bash
# es.sh: where the binary was loaded, and eu-stack on the handler's core, without and with debug information
CORE=$(ls /tmp/cores/core.handler.* | head -1)
gdb -q -batch -ex 'info proc mappings' ship/handler $CORE 2>&1 | grep -E 'Start Addr|ship/handler' | head -3
echo "--- eu-stack, stripped binary only"
eu-stack --core $CORE -e ship/handler 2>&1
ID=$(readelf -n ship/handler | awk '/Build ID/ {print $3}')
mkdir -p symstore/.build-id/${ID:0:2} && cp debug/handler.debug symstore/.build-id/${ID:0:2}/${ID:2}.debug
echo "--- eu-stack -s -i, debug file found by build ID"
eu-stack -s -i --core $CORE -e ship/handler --debuginfo-path=$PWD/symstore 2>&1
```

```text
$ ./es.sh
          Start Addr           End Addr       Size     Offset objfile
      0x55906e50a000     0x55906e50b000     0x1000        0x0 /home/claude/dbg04/prog/ship/handler
      0x55906e50b000     0x55906e50c000     0x1000     0x1000 /home/claude/dbg04/prog/ship/handler
--- eu-stack, stripped binary only
PID 2534 - core
TID 2534:
#0  0x000055906e50b4a0
#1  0x000055906e50b4b5
#2  0x000055906e50b332
#3  0x00007f047d42a1ca __libc_start_call_main
#4  0x00007f047d42a28b __libc_start_main@@GLIBC_2.34
#5  0x000055906e50b385
--- eu-stack -s -i, debug file found by build ID
PID 2534 - core
TID 2534:
#0  0x000055906e50b4a0 parse
    /home/claude/dbg04/prog/handler.c:36:69
#1  0x000055906e50b4b5 handle_request
    /home/claude/dbg04/prog/handler.c:37:80
#2  0x000055906e50b332 main
    /home/claude/dbg04/prog/handler.c:43:39
#3  0x00007f047d42a1ca
#4  0x00007f047d42a28b __libc_start_main
#5  0x000055906e50b385 _start
```

The executable's first mapping (file offset 0x0) starts at its **load base** in that process. Subtracting the base from frame #0's address gives 0x14a0, the `handler(+0x14a0)` in the log. The arithmetic matters when all you have is a log of raw addresses and a `/proc/PID/maps` (crash reporters send both). For a non-PIE executable the base is fixed and the address is the offset.

`eu-stack` is elfutils' unwinder. It works on a live PID (`eu-stack -p PID`, a fast way to sample a hung process without starting gdb) or a core. With the debug file found by build ID it printed function names and file:line:column, `-i` expanding inlined frames. It is smaller and faster than gdb, which is why crash pipelines use it, or libdwfl, its library, to symbolise cores in bulk.

| Tool | Input | Use |
|---|---|---|
| `addr2line -e FILE -f -i -p ADDR` | Offsets (for PIE) or addresses (non-PIE) | Decode a logged backtrace offline; subtract 1 for return addresses |
| `nm -n FILE`, `nm -D FILE` | A binary or debug file | Which symbol contains an address; `-D` lists the dynamic symbols a stripped binary keeps |
| `eu-stack -p PID` / `--core CORE -e EXE` | A live process or a core | Fast backtrace of all threads, `-s` source lines, `-i` inlines, finds debug files by build ID and `debuginfod` |
| `gdb EXE CORE` | A core | Full post-mortem: variables, memory, every thread |
| `readelf -n`, `eu-readelf -n` | Any ELF, including cores | Build IDs (a core lists those of every mapped object) |

---

## 6. Unwinding, and broken backtraces

### 6.1 Two ways to find the caller

To print a backtrace, an unwinder must find, for each frame, where the caller's frame starts and where it will return to. There are two sources:

- **Frame pointers.** With `-fno-omit-frame-pointer`, every function saves the caller's `rbp` and sets `rbp` to its own frame. The frames form a linked list: `[rbp]` is the caller's `rbp` and `[rbp+8]` the return address. Walking it is cheap and needs no tables, which is why profilers like it. The cost is one register and two instructions per call. On x86-64 most distributions built without frame pointers for years, and several (Fedora and Ubuntu among them) have turned them back on.
- **DWARF call frame information (CFI)**: tables in `.eh_frame` that say, for every instruction address, how to compute the caller's stack pointer and where the return address and saved registers are. They work without frame pointers and at every instruction, but they are larger and slower to evaluate. gdb, `eu-stack`, `backtrace()` and C++ exceptions use them.

The same four-deep crash, built four ways:

```c
/* deep.c: four calls deep, then a NULL write; used to compare unwinding with and without CFI and frame pointers */
#include <stdio.h>
#include <stdlib.h>
__attribute__((noinline)) void level4(int *p, int n) { volatile int t[8]; t[0] = n; *p = t[0]; }
__attribute__((noinline)) void level3(int *p, int n) { volatile int t[8]; t[1] = n; level4(p, t[1] + 1); t[2] = 0; }
__attribute__((noinline)) void level2(int *p, int n) { volatile int t[8]; t[1] = n; level3(p, t[1] + 1); t[2] = 0; }
__attribute__((noinline)) void level1(int *p, int n) { volatile int t[8]; t[1] = n; level2(p, t[1] + 1); t[2] = 0; }
int main(int argc, char **argv) { (void)argv; level1(argc > 5 ? malloc(4) : NULL, 1); puts("unreachable"); return 0; }
```

```sh
#!/bin/bash
# unwind.sh: the same crash, unwound with and without frame pointers and CFI (.eh_frame)
ulimit -S -c unlimited
for v in "fp cfi:-fno-omit-frame-pointer:keep" "nofp cfi:-fomit-frame-pointer:keep" "fp nocfi:-fno-omit-frame-pointer:drop" "nofp nocfi:-fomit-frame-pointer:drop"; do
  name=${v%%:*}; rest=${v#*:}; flags=${rest%%:*}; cfi=${rest#*:}
  gcc -O2 $flags -o deep_v deep.c
  [ $cfi = drop ] && objcopy --remove-section .eh_frame --remove-section .eh_frame_hdr deep_v
  rm -f /tmp/cores/core.deep_v.*
  ./deep_v 2>/dev/null
  printf "%-11s frames: " "$name"
  gdb -q -batch -ex bt ./deep_v /tmp/cores/core.deep_v.* 2>&1 | grep -E '^#[0-9]+ ' | awk '!seen[$1]++' | awk '{for (i = 1; i <= NF; i++) if ($i == "in") { print $(i+1); next } print $2}' | tr '\n' ' '
  gdb -q -batch -ex bt ./deep_v /tmp/cores/core.deep_v.* 2>&1 | grep -o 'Backtrace stopped.*' | head -1
  echo
done
```

```text
$ ./unwind.sh
fp cfi      frames: level4 level3 level2 level1 main
nofp cfi    frames: level4 level3 level2 level1 main
fp nocfi    frames: level4 level3 level2 level1 main
nofp nocfi  frames: level4 ?? ?? ?? init_cpu_features __libc_start_main_impl _start
```

With either source of information the unwind was complete. With neither, gdb found `level4` (the program counter tells it that) and then guessed: three `??` frames and a nonsense path through `init_cpu_features`. **A backtrace that is right at the top and garbage below is the signature of missing unwind information**, typical of:

- hand-written assembly, JIT-compiled code and some third-party libraries;
- binaries whose `.eh_frame` was removed to save space on embedded targets;
- code built with `-fno-asynchronous-unwind-tables`.

Keep `.eh_frame` in shipped binaries, or build with frame pointers, or both.

### 6.2 A smashed stack

The other cause of a broken backtrace is a damaged stack. `smash` copies a 40-byte string into a 16-byte buffer, overwriting the saved `rbp` and the return address:

```c
/* smash.c: a stack buffer overflow overwrites the saved frame pointer and return address */
#include <stdio.h>
#include <string.h>
__attribute__((noinline)) static void copy_name(const char *src) {
    char name[16];
    strcpy(name, src);                       /* no length check */
    printf("hello %s\n", name);
}
__attribute__((noinline)) static void greet(const char *who) { copy_name(who); puts("greeted"); }
__attribute__((noinline)) static void session(const char *who) { greet(who); puts("session over"); }
int main(int argc, char **argv) {
    session(argc > 1 ? argv[1] : "world");
    return 0;
}
```

```sh
#!/bin/bash
# sm.sh: what a smashed stack looks like to the debugger, and with the stack protector
ulimit -S -c unlimited; rm -f /tmp/cores/core.smash*
LONG=AAAAAAAABBBBBBBBCCCCCCCCDDDDDDDDEEEEEEEE
./smash "$LONG" > /dev/null; echo "smash: exit status $?"
./smash_ssp "$LONG" > /dev/null; echo "smash_ssp: exit status $?"
ls /tmp/cores | grep smash
```

```text
$ ./sm.sh
./sm.sh: line 5:  2662 Segmentation fault      (core dumped) ./smash "$LONG" > /dev/null
smash: exit status 139
*** stack smashing detected ***: terminated
./sm.sh: line 6:  2663 Aborted                 (core dumped) ./smash_ssp "$LONG" > /dev/null
smash_ssp: exit status 134
core.smash.2662.11
core.smash_ssp.2663.6
```

```text
set pagination off
bt
info registers rip rsp rbp
x/i $pc
x/10a $sp-24
```

```text
$ ./smash2.sh                 # sm.gdb on the first core, then bt on the second
#0  0x00005616819b81c9 in copy_name (src=0x7fffb0db32ff "AAAAAAAABBBBBBBBCCCCCCCCDDDDDDDDEEEEEEEE") at smash.c:8
8       }
#0  0x00005616819b81c9 in copy_name (src=0x7fffb0db32ff "AAAAAAAABBBBBBBBCCCCCCCCDDDDDDDDEEEEEEEE") at smash.c:8
#1  0x4444444444444444 in ?? ()
#2  0x4545454545454545 in ?? ()
#3  0x00007fffb0db3200 in ?? ()
#4  0x00007fffb0db22d0 in ?? ()
#5  0x00005616819b8214 in session (who=<error reading variable: Cannot access memory at address 0x434343434343433b>) at smash.c:10
Backtrace stopped: Cannot access memory at address 0x434343434343434b
rip            0x5616819b81c9      0x5616819b81c9 <copy_name+64>
rsp            0x7fffb0db2298      0x7fffb0db2298
rbp            0x4343434343434343  0x4343434343434343
=> 0x5616819b81c9 <copy_name+64>:       ret
0x7fffb0db2280: 0x4141414141414141      0x4242424242424242
0x7fffb0db2290: 0x4343434343434343      0x4444444444444444
0x7fffb0db22a0: 0x4545454545454545      0x7fffb0db3200
0x7fffb0db22b0: 0x7fffb0db22d0  0x5616819b8214 <session+28>
0x7fffb0db22c0: 0x0     0x7fffb0db32ff
=== the build with the stack protector
#0  __pthread_kill_implementation (no_tid=0, signo=6, threadid=<optimized out>) at ./nptl/pthread_kill.c:44
#1  __pthread_kill_internal (signo=6, threadid=<optimized out>) at ./nptl/pthread_kill.c:78
#2  __GI___pthread_kill (threadid=<optimized out>, signo=signo@entry=6) at ./nptl/pthread_kill.c:89
#3  0x00007f143944527e in __GI_raise (sig=sig@entry=6) at ../sysdeps/posix/raise.c:26
#4  0x00007f14394288ff in __GI_abort () at ./stdlib/abort.c:79
#5  0x00007f14394297b6 in __libc_message_impl (fmt=fmt@entry=0x7f14395cf77e "*** %s ***: terminated\n") at ../sysdeps/posix/libc_fatal.c:134
#6  0x00007f1439536ea9 in __GI___fortify_fail (msg=msg@entry=0x7f14395cf796 "stack smashing detected") at ./debug/fortify_fail.c:24
#7  0x00007f1439538134 in __stack_chk_fail () at ./debug/stack_chk_fail.c:24
#8  0x000055b19b69220b in copy_name (src=0x7ffc8ed222f7 "AAAAAAAABBBBBBBBCCCCCCCCDDDDDDDDEEEEEEEE") at smash.c:8
#9  0x000055b19b692200 in copy_name (src=<error reading variable: Cannot access memory at address 0x454545454545451d>) at smash.c:8
```

How to read the unprotected one:

- **The crash is at `ret`** in `copy_name`, the instruction that pops the return address. `0x4444444444444444` ("DDDDDDDD") is not a canonical x86-64 address, so the `ret` itself faulted.
- **`rbp` is "CCCCCCCC"**: the saved frame pointer was overwritten first.
- **The backtrace is the payload**: frames #1 and #2 are the string's bytes read as return addresses. The unwinder trusted what was on the stack.
- **Recovery**: `x/10a $sp-24` prints stack words and labels any that point into code. The buffer's 16 bytes, the overwritten `rbp`, the overwritten return address and the rest of the string are visible. A few words up, `0x...214 <session+28>` survived. It is the return address of the call from `session` to `greet`, so the real chain was `session` → `greet` → `copy_name`. Scanning the raw stack for return addresses with `x/Na` or `info symbol` is how you rebuild a call chain when the unwinder gives up.

With **`-fstack-protector-strong`** the compiler placed a random **canary** between the buffer and the saved registers and checked it before returning. The overflow changed it, `__stack_chk_fail` printed `*** stack smashing detected ***` and aborted (`SIGABRT`, exit status 134). The backtrace now names the function whose buffer overflowed, `copy_name`, cleanly, which is why the protector is on by default in most distributions. Below that frame it is still garbage, because the overflow had already damaged the caller's saved state.

---

## 7. Crash handlers inside the program

Programs install handlers for `SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGFPE` and `SIGILL` to log a backtrace, flush state or upload a report. The handler runs in the worst possible state: the heap may be corrupt, a lock held by the crashing code may be held forever, the stack may be exhausted. The rules follow from that:

```c
/* handler.c: an in-process crash handler that prints a backtrace, then lets the crash continue */
#define _GNU_SOURCE
#include <execinfo.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void put(const char *s) { write(2, s, strlen(s)); }          /* write(2) is async-signal-safe */
static void put_hex(unsigned long v) {                                /* no printf in a signal handler */
    char b[19] = "0x"; for (int i = 0; i < 16; i++) b[2 + i] = "0123456789abcdef"[(v >> (60 - 4 * i)) & 15];
    b[18] = 0; put(b);
}
static void on_crash(int sig, siginfo_t *si, void *ctx) {
    (void)ctx;
    void *frames[64];
    put("*** fatal signal "); put(sig == SIGSEGV ? "SIGSEGV" : sig == SIGABRT ? "SIGABRT" : "other");
    put(" at address "); put_hex((unsigned long)si->si_addr); put("\n");
    int n = backtrace(frames, 64);                                    /* walks the stack using .eh_frame */
    backtrace_symbols_fd(frames, n, 2);                               /* writes to fd 2, no malloc */
    signal(sig, SIG_DFL);                                             /* restore the default action ... */
    raise(sig);                                                       /* ... so the process still dies and dumps core */
}
static void install(int use_altstack) {
    if (use_altstack) {                                               /* a separate stack, for stack overflows */
        stack_t ss = { .ss_sp = malloc(SIGSTKSZ * 4), .ss_size = SIGSTKSZ * 4, .ss_flags = 0 };
        sigaltstack(&ss, NULL);
    }
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_crash;
    sa.sa_flags = SA_SIGINFO | (use_altstack ? SA_ONSTACK : 0);
    sigaction(SIGSEGV, &sa, NULL); sigaction(SIGABRT, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
    void *warm[1]; backtrace(warm, 1);                                /* load libgcc now, not inside the handler */
}

__attribute__((noinline)) static int parse(const char *s) { return s[3]; }          /* crashes on NULL */
__attribute__((noinline)) static int handle_request(const char *body) { return parse(body) + 1; }
__attribute__((noinline)) static int recurse(int n) { volatile char pad[256]; pad[0] = (char)n; return recurse(n + 1) + pad[0]; }

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "null";
    install(argc > 2 ? strcmp(argv[2], "noalt") != 0 : 1);
    if (!strcmp(mode, "null")) return handle_request(NULL);
    if (!strcmp(mode, "stack")) return recurse(0);
    return 0;
}
```

- **Only async-signal-safe functions** (listed in `signal-safety(7)`): `write`, `open`, `read`, `_exit`, `sigaction`, `raise` and a few dozen more. Not `printf`, `malloc` or `syslog`, which may take a lock the interrupted code holds and deadlock: a crash handler that hangs is worse than none. Here a hand-written hex formatter replaces `printf`.
- **`backtrace()` and `backtrace_symbols_fd()`**: the man page notes they do not call `malloc` themselves, but the first call loads `libgcc` dynamically, which can allocate. So the handler calls `backtrace()` once at start-up to load it. `backtrace_symbols()` (without `_fd`) returns a `malloc`ed array and must not be used in a handler. Even `backtrace()` is not formally async-signal-safe; it is the usual compromise.
- **An alternate stack** (`sigaltstack` plus `SA_ONSTACK`): a stack overflow leaves no stack to run the handler on.
- **Let the crash continue.** Restore the default action and re-raise, so the process still dies with the right signal and writes a core. Here `raise` inside the handler does not kill at once, because the signal is blocked while its handler runs. When the handler returns, the faulting instruction runs again, faults with the default action, and the core shows the original location. That is why the `eu-stack` output in section 5.2 starts at `parse`, not in the handler. Exiting with a normal status hides the crash from supervisors and from core collection.

The alternate stack, run:

```sh
#!/bin/bash
# h2.sh: a stack overflow, with and without an alternate signal stack
cd ship
echo "--- with sigaltstack"
./handler stack 2> /tmp/h2.log; echo "exit status $?, handler wrote $(wc -l < /tmp/h2.log) lines:"; head -4 /tmp/h2.log
echo "--- without"
./handler stack noalt 2> /tmp/h2.log; echo "exit status $?, handler wrote $(wc -l < /tmp/h2.log) lines"
```

```text
$ ./h2.sh
--- with sigaltstack
exit status 139, handler wrote 65 lines:
*** fatal signal SIGSEGV at address 0x00007ffea2696fa0
./handler(+0x15f2)[0x558ad3e975f2]
/lib/x86_64-linux-gnu/libc.so.6(+0x45330)[0x7fe1a7245330]
./handler(+0x146a)[0x558ad3e9746a]
--- without
exit status 139, handler wrote 0 lines
```

With `sigaltstack` the handler ran and printed 65 lines: the header plus 64 frames, the limit of its array, mostly `recurse`. Without it the handler wrote nothing. The kernel could not push a signal frame onto the exhausted stack, so it killed the process with plain `SIGSEGV`. Same exit status, no report.

**Out-of-process reporters do better.** **Breakpad** and its successor **Crashpad** (Chrome, Firefox, many games and desktop apps) keep the in-process part tiny. In Crashpad's case a separate handler process, started in advance, is told about the crash and reads the crashed process's memory with `ptrace` (on Linux) to write a **minidump**. A minidump is a compact file: thread lists, registers, the stack memory of each thread, the module list with build IDs, and optionally some heap around pointers. That is typically tens to hundreds of kilobytes instead of a full core. The server symbolises minidumps against a symbol store, just as debuginfod does for cores. On Android, `debuggerd` and `crash_dump` play this role and write tombstones (from memory, check before quoting).

---

## 8. Crashes on embedded devices

The same chain applies, with tighter constraints:

| Problem | Usual answers |
|---|---|
| No space for a full core | Pipe through a collector that compresses or truncates; `coredump_filter` to drop file-backed and huge mappings; minidumps; `minicoredumper`-style tools that dump only selected regions (from memory) |
| No persistent storage | Pipe the core to a socket or `netcat` to a collection host; keep it in RAM (`/tmp`, `pstore`) until it can be uploaded |
| No debugger on the device | Bring the core back and debug it on a workstation with `gdb-multiarch` and a **sysroot** holding the device's exact libraries (`set sysroot`, `set solib-search-path`) ([DBG 09](00_plan.md)) |
| Binaries are stripped | Build IDs on every binary, a symbol store or `debuginfod` per release, never ship without archiving the debug files |
| Kernel or firmware crashes | Kernel oops and panic logs saved by `pstore` or `kdump` (K 08); for microcontrollers the hard-fault handler saves the exception frame (DBG 09) |

The discipline that makes all of this work is a **build ID on every binary, and the debug files for every release archived where tools can find them**. Without that, the best core in the world shows `??`.

---

## 9. Common mistakes

- **Testing core dumps from an interactive shell** where `ulimit -c` was raised, then finding services produce none. The service manager sets the limit.
- **A `core_pattern` pointing to a directory that does not exist** or is not writable in the crashing process's mount namespace (containers).
- **Debugging a core with a different build** of the binary or libraries; check build IDs first (`readelf -n core`, `eu-unstrip -n --core core`).
- **Shipping stripped binaries without archiving debug files**, or archiving them by name instead of build ID.
- **Removing `.eh_frame`** to save space, then getting `??` backtraces from the field.
- **Decoding caller frames with `addr2line` without subtracting 1**, and blaming the line after the call.
- **Decoding PIE runtime addresses as if they were file offsets**; subtract the load base.
- **`printf`, `malloc` or locks in a crash handler**, which can deadlock instead of reporting.
- **No `sigaltstack`**, so stack overflows are never reported.
- **A handler that calls `exit(0)`**, hiding the crash from supervisors and core collection.
- **Trusting a backtrace below a smashed frame**; read the raw stack instead.
- **Reading `si_addr` for `SIGABRT`**; it is meaningless there.

---

## 10. Interview questions

**Q1. What do `SIGSEGV`, `SIGBUS`, `SIGABRT`, `SIGFPE` and `SIGILL` usually mean?**
Invalid memory access (unmapped or wrong permission); an access to a mapping with no backing, such as a truncated mapped file, or misalignment on some CPUs; the program called `abort` (assert, heap corruption detected, `std::terminate`, stack protector); integer division by zero; an invalid instruction, often `ud2` from `__builtin_trap` or code built for a newer CPU.

**Q2. What do `si_code` and `si_addr` tell you for a `SIGSEGV`?**
`SEGV_MAPERR` (nothing mapped) against `SEGV_ACCERR` (mapped, wrong permission), and the faulting address. A small address means a NULL pointer plus a field offset; in the lab 0x8 was `discount_pct` in a NULL `struct customer`. An address just below the stack means stack overflow.

**Q3. A program crashes once a day in production. How do you capture enough to fix it?**
Make cores reliable: a pipe-based collector (`systemd-coredump` or your own) that ignores `RLIMIT_CORE`, compresses, deduplicates and uploads with metadata. Ship stripped binaries with build IDs and keep debug files in a symbol store or `debuginfod`. Add a signal-safe handler that logs a backtrace and re-raises. Keep logs flushed.

**Q4. Why might no core be written?**
`RLIMIT_CORE` 0, `core_pattern` directory missing or not writable (often in a container's view), a set-user-ID or non-dumpable process, a pipe collector that failed, or a kernel without core dump support. And a handler that exits instead of re-raising.

**Q5. How does a pipe `core_pattern` differ from a file one?**
The kernel runs the program with the core on stdin, ignores `RLIMIT_CORE`, and keeps the process unreaped so the collector can read `/proc/PID`. It is how `systemd-coredump` and apport work.

**Q6. What is in a core dump, and what is not?**
Memory mappings (filtered by `coredump_filter` and `MADV_DONTDUMP`), every thread's registers, the auxiliary vector and the list of mapped files with their build IDs. Not the files, sockets, other processes or kernel state. And not the binary's own debug information.

**Q7. You have a core from a stripped binary. How do you get line numbers?**
Read the build ID from the core or binary, find the matching debug file in a `.build-id` directory, through `debug-file-directory`, or from `debuginfod`, and open the core with the shipped binary. In the lab the same core went from `?? ()` to `price` at `orders.c:17` with nothing changed but the debug file's location.

**Q8. What is a build ID and why use it instead of the version?**
A hash the linker writes into a note section, identical in the binary, its debug file and the core's list of mappings. It identifies the exact bytes; version strings and file names do not.

**Q9. What does `debuginfod` do?**
Serves debug files, executables and sources over HTTP by build ID. gdb, `eu-stack`, `perf` and others fetch what a core needs automatically, with a local cache.

**Q10. Why does a stripped binary still give a correct, if nameless, backtrace?**
`strip` keeps `.eh_frame`, the unwind tables needed at run time for exceptions and `backtrace()`; only names and DWARF are removed.

**Q11. How do you decode a logged address from a PIE?**
Subtract the module's load base (from `/proc/PID/maps`, or use the `+offset` that `backtrace_symbols_fd` prints) and run `addr2line -e DEBUGFILE -f -i` on the offset.

**Q12. Why subtract one from return addresses?**
A caller frame records the instruction after the call, which can belong to the next line; in the lab raw decoding said line 44 and minus one gave line 43, the call. gdb and `eu-stack` do it; `addr2line` does not.

**Q13. Frame pointers against DWARF CFI for unwinding?**
Frame pointers make a linked list of frames: fast, table-free, cost a register. CFI tables describe every instruction, work without frame pointers, but are larger and slower. In the lab either one sufficed and with neither the unwind turned to garbage after the first frame.

**Q14. Why is a backtrace corrupt or truncated?**
Missing unwind information (assembly, JIT, stripped `.eh_frame`), a smashed stack (the unwinder reads overwritten return addresses: the lab showed the string's bytes as frames), a corrupted stack pointer, a mismatched binary, or code with no debug information below a certain frame.

**Q15. How do you recover callers when the backtrace is garbage?**
Dump stack memory with `x/Na $sp` (or a larger window) and look for words that point into code: return addresses, labelled by gdb. In the lab `<session+28>` survived above the overwritten frame and gave the real chain.

**Q16. What does `-fstack-protector-strong` do to a stack overflow?**
Places a canary between local buffers and saved registers and checks it on return; on mismatch `__stack_chk_fail` aborts with "stack smashing detected", so the crash names the function that overflowed instead of jumping to garbage.

**Q17. What is safe in a crash handler?**
Async-signal-safe functions only: `write`, `open`, `_exit`, `sigaction`, `raise` and similar; no `malloc`, `printf` or locks. Use `backtrace` and `backtrace_symbols_fd` with `libgcc` preloaded, run on a `sigaltstack`, then restore the default action and re-raise.

**Q18. Why does a crash handler need `sigaltstack`?**
On stack overflow there is no stack left to push the signal frame; the kernel kills the process without running the handler. In the lab: 65 lines of report with an alternate stack, none without.

**Q19. What is a minidump and when do you prefer it to a core?**
A compact crash file (threads, registers, stack memory, module list with build IDs) written by Breakpad or Crashpad, usually from another process. Tens to hundreds of kilobytes, cheap to upload from many clients; a core is complete but large and may hold sensitive data.

**Q20. How do you debug a crash from an embedded device?**
Collect a compressed or filtered core (or minidump) through a pipe collector, bring it back, and open it with `gdb-multiarch`, a sysroot with the device's exact libraries, and debug files found by build ID.

---

## 11. Scenarios and where to practise

All programs and scripts are in [`labs/stripped_core/`](labs/stripped_core/README.md); run `build.sh` first. The labs change `core_pattern` globally: use a VM.

**S1. "Our service restarts a few times a day and we have nothing to go on."**
*Where to practise:* `pipe.sh` and `collect.sh`.
*Approach:* check `core_pattern`, the service's `LimitCORE`, and whether a handler exits with status 0; install a pipe collector; add metadata (build ID, version, maps); compress and deduplicate; verify by crashing a test process with `kill -SEGV`.

**S2. "Here is a core and a stripped binary from a customer."**
*Where to practise:* `core2.sh`, `sym.sh`, `dif.sh`.
*Approach:* `readelf -n` or `eu-unstrip -n --core` for build IDs; fetch matching debug files from the symbol store or `debuginfod`; open in gdb; check every library matched; then the post-mortem method of section 3.

**S3. "The log has a backtrace of hex addresses; the box is gone."**
*Where to practise:* `h1.sh` and `es.sh`.
*Approach:* identify the module and load base, compute offsets, `addr2line -f -i` on the debug file, subtract one for caller frames, and say how confident each line is.

**S4. "The backtrace is full of `??`."**
*Where to practise:* `unwind.sh`, `smash2.sh`.
*Approach:* distinguish missing symbols (frames right, names missing), missing unwind information (garbage after the top frames), a smashed stack (frames are data), and a mismatched binary; fix each accordingly and read the raw stack when needed.

**S5. "Write the crash handler for our daemon."**
*Where to practise:* `handler.c`, `h2.sh`.
*Approach:* `sigaction` with `SA_SIGINFO | SA_ONSTACK`, `sigaltstack`, preload `libgcc`, async-signal-safe output only, include build ID and offsets, re-raise with the default action; consider an out-of-process reporter instead.

**S6. "A NULL dereference in an optimised build: the variable is `<optimized out>`."**
*Where to practise:* `pm.gdb` on `orders`.
*Approach:* `si_addr` gives the field offset; `x/i $pc` and registers give the base; caller frames and inline information give the context; recovered stdio buffers give the last output.

**S7. "Design crash reporting for 100,000 embedded devices."**
*Where to practise:* sections 2.2, 4.3 and 8.
*Approach:* build IDs and a symbol server per release; on device, a pipe collector writing minidumps or filtered compressed cores; rate limiting, deduplication by signature, privacy filtering; upload when connected; server-side symbolisation and grouping; alarms on new signatures.

---

## 12. Strong answers (outlines)

**S1.** (1) Why no core; (2) pipe collector; (3) metadata; (4) dedupe and compress; (5) test with `kill -SEGV`.
**S2.** (1) Build IDs; (2) symbol store or `debuginfod`; (3) all libraries match; (4) post-mortem.
**S3.** (1) Module and base; (2) offsets; (3) `addr2line -f -i`; (4) minus one; (5) confidence.
**S4.** (1) Missing names; (2) missing CFI; (3) smashed stack; (4) mismatch; (5) raw stack.
**S5.** (1) `SA_ONSTACK` and `sigaltstack`; (2) preload; (3) safe output; (4) build ID and offsets; (5) re-raise; (6) out-of-process option.
**S6.** (1) `si_addr` offset; (2) instruction and registers; (3) callers and inlines; (4) buffers.
**S7.** (1) Build IDs and symbol server; (2) minidumps or filtered cores; (3) dedupe and privacy; (4) upload; (5) symbolise and group.

---

## 13. Cheat sheet

```text
SIGNALS    SEGV: MAPERR 1 unmapped / ACCERR 2 permission; BUS: mapping with no backing; ABRT: abort();
           FPE: INTDIV; ILL: ud2 or wrong ISA.  Exit status 128 + signal (139 SEGV, 134 ABRT)
           gdb: p $_siginfo  (si_signo, si_code, _sifields._sigfault.si_addr)
ENABLE     ulimit -S -c unlimited | LimitCORE=infinity | cat /proc/sys/kernel/core_pattern
           core_pattern: /path/core.%e.%p.%s.%t  or  |/collector %P %e %s %t  (pipe ignores RLIMIT_CORE)
           /proc/PID/coredump_filter | MADV_DONTDUMP | coredumpctl list / gdb | gcore PID
POSTMORTEM gdb EXE CORE: bt, thread apply all bt, frame N, info locals, p $_siginfo, x/i $pc, info registers
SYMBOLS    readelf -n FILE (build ID) | objcopy --only-keep-debug A A.debug | objcopy --strip-all A
           objcopy --add-gnu-debuglink=A.debug A | DIR/.build-id/ab/cdef...debug
           set debug-file-directory DIR | DEBUGINFOD_URLS=... | debuginfod-find debuginfo ID
ADDRESSES  offset = runtime - load base (maps) | addr2line -e A.debug -f -i -p OFFSET (minus 1 for callers)
           nm -n | nm -D | eu-stack -p PID | eu-stack -s -i --core CORE -e EXE
UNWIND     frame pointers (-fno-omit-frame-pointer) or .eh_frame CFI; keep at least one
           broken bt: x/32a $sp, info symbol ADDR; -fstack-protector-strong names the overflowing function
HANDLER    sigaction SA_SIGINFO|SA_ONSTACK, sigaltstack, backtrace() once at start, write + backtrace_symbols_fd,
           signal(sig, SIG_DFL) and raise(sig); never malloc/printf/locks; or Crashpad/Breakpad minidumps
```

| Symptom | First check |
|---|---|
| No core | `core_pattern`, limit as the service sees it, directory, handler exiting |
| `??` frames, depth looks right | Debug file missing: build ID, symbol store, `debuginfod` |
| Garbage below the top frames | Missing unwind info, or a smashed stack: raw stack |
| Address 0x0 to a few KB | NULL pointer plus field offset |
| Address near the stack bottom | Stack overflow |
| `SIGABRT` with a glibc message | Heap corruption: ASan or Valgrind (DBG 05) |
| Wrong line for a caller | Return address: subtract one |

---

## 14. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **The `core(5)` manual page**: the conditions under which no core is written; the `%e`, `%p`, `%s`, `%t`, `%P` and `%E` specifiers; pipe patterns and command-line arguments; `RLIMIT_CORE` being ignored in pipe mode; `core_pipe_limit`; `coredump_filter` defaults and inheritance; the `systemd-coredump` pattern.
- **The GDB manual on separate debug files**: build IDs, `.gnu_debuglink`, the `.build-id/nn/rest.debug` layout, `debug-file-directory`, `debuginfod`.
- **Red Hat's articles** on debuginfo and on introducing `debuginfod`.
- **Ubuntu's server documentation** on `debuginfod` (`DEBUGINFOD_URLS`, `set debuginfod enabled on`).
- **MaskRay's article** on the distribution of debug information (`--only-keep-debug`, `.gnu_debuglink` holding a name and CRC).
- **The `backtrace(3)` manual page**: `backtrace_symbols_fd` does not call `malloc`, but loading `libgcc` on first use can.
- **glibc mailing list threads** on `backtrace` in signal handlers, and Rust's `rustc` signal handler, which uses `sigaltstack` and `backtrace_symbols_fd`.

**Run fresh for this tutorial** on Linux 6.18 with `gcc` 13.3, `gdb` 15.1, glibc 2.39, binutils and elfutils 0.190 with `debuginfod`:

- every script and session shown;
- the eight signals;
- file and pipe `core_pattern`, and `gcore`;
- the post-mortem session, including the recovered stdio buffer;
- strip, build-ID lookup and a local `debuginfod` server;
- the crash handler, `addr2line` and `eu-stack`;
- the smashed stack, with and without the protector;
- the four-way unwinding comparison.

Addresses, PIDs and sizes change from run to run. The `core_pattern` changes were made on a disposable VM.

**From memory, check before quoting:**

- the `si_code` names;
- the 8 MiB default stack;
- that `SI_TKILL` signals carry PID and UID instead of an address;
- `fs.suid_dumpable`;
- `LimitCORE` and container `--ulimit`;
- `apport`;
- `stdout->_IO_buf_base` as a glibc internal;
- `main.cold`;
- distributions re-enabling frame pointers;
- canonical addresses;
- Crashpad's process model and minidump contents;
- Android's `debuggerd` and tombstones;
- `minicoredumper`;
- `pstore` and `kdump`;
- `eu-unstrip -n --core`.

**Not run, and why:**

- `systemd-coredump` and `coredumpctl`: the VM does not run systemd as init, so a collector was written to show the mechanism;
- Breakpad and Crashpad: not installed, and outside a short lab;
- cross-architecture cores and `gdb-multiarch`: DBG 09;
- core dumps inside a container with its own mount namespace.

Earlier and later: [DBG 03](03_gdb_advanced.md); DBG 05 (memory bugs: sanitizers and Valgrind) is next in the [debugging plan](00_plan.md).
