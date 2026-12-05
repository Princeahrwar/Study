# DBG 05: Memory bugs: sanitizers and Valgrind

*Part of the [debugging plan](00_plan.md) · You need: [DBG 03](03_gdb_advanced.md) (watchpoints), [DBG 04](04_crashes_core_dumps_and_symbols.md) (crashes and reading backtraces), [C 01](../02_c_language/01_types_conversions_and_undefined_behavior.md) (undefined behaviour) and [C 03](../02_c_language/00_plan.md) (pointers and the heap)*

Memory bugs in C and C++ are dangerous because they are usually **silent**. An overflow by one element, a read after `free`, a branch on an uninitialised value: the program keeps running, gives a plausible answer, and fails later, somewhere else, or only on another machine. Interviews for systems roles test whether you know the tools that make these bugs loud and what each one costs:

- "How does AddressSanitizer find a heap overflow?"
- "What can it not find?"
- "ASan or Valgrind, and why?"
- "How do you catch uninitialised reads?"
- "What would you run in CI?"

A weak answer: "run Valgrind". A strong answer gives the mechanism, the coverage and the cost:

- ASan checks every access against shadow memory, at about 2x CPU in typical use (more here) and a large memory cost;
- it does not see uninitialised reads, which is MSan's job (clang only) or Memcheck's;
- UBSan is cheap enough to leave on;
- Valgrind needs no rebuild but runs many times slower and misses overflows of stack and global arrays.

This tutorial runs one program with **eight bugs** under every tool, and shows the output each tool produced:

- a plain build;
- AddressSanitizer with LeakSanitizer;
- UndefinedBehaviorSanitizer;
- MemorySanitizer;
- Valgrind Memcheck;
- glibc's `MALLOC_CHECK_`.

It then:

- opens ASan's instrumentation in the disassembly;
- shows three bugs ASan does not report;
- measures the time and memory cost of each tool on one workload;
- profiles a growing heap with Massif and cache misses with Cachegrind.

Everything ran on Linux 6.18 with `gcc` 13.3, `clang` 18.1, glibc 2.39 and Valgrind 3.22.

**By the end you can:**

- explain how ASan works: shadow memory, the check compiled before each access, red zones, quarantine, and its own allocator;
- read an ASan report: the access, the allocation and free stacks, and the shadow bytes;
- say what ASan, LSan, UBSan, MSan, TSan (DBG 06) and Valgrind each catch and miss, and which cannot be combined;
- choose UBSan checks, ASan options and MSan's origin tracking deliberately;
- describe HWASan and Arm MTE, and what they change for production;
- use Valgrind Memcheck without a rebuild, Massif for heap growth and Cachegrind for cache behaviour;
- use glibc's own checks, and know when a watchpoint is still the right tool;
- design the sanitizer jobs for a CI pipeline.

---

## 1. Eight bugs that do not crash

```c
/* bugs.c: eight memory and undefined-behaviour bugs, one per mode, each written so the plain build runs on quietly */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int table[4] = {1, 2, 3, 4};
void *volatile sink;                                  /* stores here keep the compiler from deleting allocations */

__attribute__((noinline)) static int heap_overflow(void) {
    int *a = malloc(4 * sizeof *a);
    for (int i = 0; i <= 4; i++) a[i] = i;          /* writes a[4], one past the end */
    int s = a[0]; free(a); return s;
}
__attribute__((noinline)) static int stack_overflow(int n) {
    int a[4] = {0, 1, 2, 3};
    return a[n];                                      /* n = 4 reads past the array */
}
__attribute__((noinline)) static int global_overflow(int n) { return table[n]; }   /* n = 4 */
__attribute__((noinline)) static int use_after_free(void) {
    char *p = malloc(32); strcpy(p, "still here?");
    free(p);
    return p[0];                                      /* read after free */
}
__attribute__((noinline)) static int double_free(void) {
    char *p = malloc(32), *q = malloc(32);
    sink = p; sink = q;
    free(p); free(q); free(p);                        /* p freed twice */
    return 0;
}
__attribute__((noinline)) static int leak(void) {
    for (int i = 0; i < 10; i++) { char *p = malloc(100); p[0] = (char)i; sink = p; }   /* never freed */
    return 0;
}
__attribute__((noinline)) static int uninit(void) {
    int *v = malloc(4 * sizeof *v);                  /* malloc does not zero */
    v[0] = 1;
    int r = v[2] > 0 ? 7 : 3;                         /* branch on an uninitialised value */
    free(v); return r;
}
__attribute__((noinline)) static int ub(int x) {
    int big = INT_MAX - 1 + x;                        /* x = 2: signed overflow */
    return big >> (x * 20);                           /* shift by 40: more than the width */
}

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "";
    int four = argc + 2, two = argc;                  /* 4 and 2 when one argument is given, unknown to the compiler */
    int r = -1;
    if (!strcmp(m, "heap"))   r = heap_overflow();
    if (!strcmp(m, "stack"))  r = stack_overflow(four);
    if (!strcmp(m, "global")) r = global_overflow(four);
    if (!strcmp(m, "uaf"))    r = use_after_free();
    if (!strcmp(m, "double")) r = double_free();
    if (!strcmp(m, "leak"))   r = leak();
    if (!strcmp(m, "uninit")) r = uninit();
    if (!strcmp(m, "ub"))     r = ub(two);
    printf("%s: finished, result %d\n", m, r);
    return 0;
}
```

Five builds of the same source:

```sh
#!/bin/bash
# build.sh: the same source, five builds
set -e
B="-g -O1 -fno-omit-frame-pointer -w"
gcc   $B -o bugs bugs.c                                         # plain: for running natively, under Valgrind, with MALLOC_CHECK_
gcc   $B -fsanitize=address -o bugs_asan bugs.c                 # AddressSanitizer (LeakSanitizer included on Linux)
gcc   $B -fsanitize=undefined -o bugs_ubsan bugs.c              # UndefinedBehaviorSanitizer
clang $B -fsanitize=memory -fsanitize-memory-track-origins -o bugs_msan bugs.c   # MemorySanitizer: clang only
gcc   $B -fsanitize=address,undefined -o bugs_asan_ubsan bugs.c # the usual CI combination
```

The plain build, all eight:

```text
$ ./build.sh && ./plain.sh
heap    exit 0    heap: finished, result 0
stack   exit 0    stack: finished, result 0
global  exit 0    global: finished, result 990059265
uaf     exit 0    uaf: finished, result 107
double  exit 134  free(): double free detected in tcache 2
leak    exit 0    leak: finished, result 0
uninit  exit 0    uninit: finished, result 3
ub      exit 0    ub: finished, result -8388608
```

**Seven of the eight ran to completion with exit status 0.** The overflows read or wrote memory that happened to belong to something else. The use after free read a byte from a chunk the allocator had already reused. The uninitialised read picked whatever the allocator left. The undefined arithmetic produced a number. Only the double free was caught, and not by the program: glibc's allocator checks its thread cache (tcache) for a pointer freed twice and aborts with `free(): double free detected in tcache 2`. This is the normal state of a C program with memory bugs: tests pass, and the failure appears in production, later and elsewhere.

Each bug needed a little care to survive the optimiser. That is worth knowing in its own right:

- gcc deleted a `malloc` and `free` pair whose memory was never used, so the double free and the leak store their pointers in a `volatile` global;
- in `misses.c` (section 2.5) the compiler assumed two separate `malloc` results cannot overlap and reused a value it had already loaded.

Undefined behaviour gives the compiler licence to do exactly that ([C 01](../02_c_language/01_types_conversions_and_undefined_behavior.md)).

---

## 2. AddressSanitizer

### 2.1 How it works

ASan is a compiler pass plus a run-time library (`-fsanitize=address`, in gcc and clang).

- **Shadow memory.** Every 8 bytes of application memory have 1 byte of shadow. 0 means all 8 bytes are addressable. 1 to 7 means only the first k are. A negative value means none are, and the value says why: heap red zone, freed memory, stack red zone and so on. On x86-64 Linux the shadow of address `a` is at `(a >> 3) + 0x7fff8000`, so finding it is a shift and an add, with no table lookup.
- **A check before every load and store.** The compiler inserts code that reads the shadow byte and, if it is not zero, compares the access's last byte with the number of addressable bytes. On failure it calls a report function that prints and aborts.
- **Red zones.** The run-time library replaces `malloc` and `free` and puts poisoned red zones around every heap block. The compiler does the same for stack arrays and globals, so an access just past any object lands in poison.
- **Quarantine.** Freed memory is poisoned and held back from reuse for a while (a FIFO, 256 MB by default), so a use after free hits poison instead of a recycled block.
- **Stacks.** It records the allocation and free call stacks of each block for the report, and intercepts `memcpy`, `strcpy` and other library functions so their accesses are checked too.

Here is the check in front of `a[i] = i`, from the ASan build:

```text
$ ./asm_shadow.sh
12          for (int i = 0; i <= 4; i++) a[i] = i;          /* writes a[4], one past the end */
   0x0000000000001595 <+22>:    shr    $0x3,%rax
   0x0000000000001599 <+26>:    movzbl 0x7fff8000(%rax),%edx
   0x00000000000015a0 <+33>:    mov    %rdi,%rax
   0x00000000000015a3 <+36>:    and    $0x7,%eax
   0x00000000000015a6 <+39>:    add    $0x3,%eax
   0x00000000000015a9 <+42>:    cmp    %dl,%al
   0x00000000000015ab <+44>:    jl     0x15b5 <heap_overflow+54>
   0x00000000000015ad <+46>:    test   %dl,%dl
   0x00000000000015af <+48>:    jne    0x1677 <heap_overflow+248>
   0x00000000000015b5 <+54>:    movl   $0x0,(%rdi)
   0x0000000000001677 <+248>:   call   0x1190 <__asan_report_store4@plt>
```

The address is shifted right by 3 (`shr $0x3`), the shadow byte loaded from `0x7fff8000` plus that (`movzbl 0x7fff8000(%rax)`). If it is non-zero, the store's last byte (`(addr & 7) + 3` for a 4-byte store) is compared with it. Only then comes the original store (`movl $0x0,(%rdi)`). The slow path calls `__asan_report_store4`. Every memory access in the program got such a sequence, which is where the CPU cost comes from.

```mermaid
flowchart LR
  A["application address a<br/>(8-byte granule)"] -- "a >> 3, + 0x7fff8000" --> S["shadow byte"]
  S --> D{"value"}
  D -- "00" --> OK["all 8 bytes addressable:<br/>do the access"]
  D -- "01..07 (k)" --> P{"last byte of access<br/>< k ?"}
  P -- yes --> OK
  P -- no --> R["report and abort"]
  D -- "negative: fa red zone, fd freed,<br/>f1/f2/f3 stack, f9 global" --> R
```

### 2.2 Reading a report

```text
$ ./bugs_asan heap
==PID===============================================================
==PID==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x502000000020 at pc 0x55f71980f69c bp 0x7ffc5d752640 sp 0x7ffc5d752630
WRITE of size 4 at 0x502000000020 thread T0
    #0 0x55f71980f69b in heap_overflow /home/claude/dbg05/prog/bugs.c:12
    #1 0x55f71980f7db in main /home/claude/dbg05/prog/bugs.c:50
    #2 0x7faf0c02a1c9 in __libc_start_call_main ../sysdeps/nptl/libc_start_call_main.h:58
    #3 0x7faf0c02a28a in __libc_start_main_impl ../csu/libc-start.c:360
    #4 0x55f71980f244 in _start (/home/claude/dbg05/prog/bugs_asan+0x1244)

0x502000000020 is located 0 bytes after 16-byte region [0x502000000010,0x502000000020)
allocated by thread T0 here:
    #0 0x7faf0c4fd9c7 in malloc ../../../../src/libsanitizer/asan/asan_malloc_linux.cpp:69
    #1 0x55f71980f591 in heap_overflow /home/claude/dbg05/prog/bugs.c:11
    #2 0x55f71980f7db in main /home/claude/dbg05/prog/bugs.c:50
    #3 0x7faf0c02a1c9 in __libc_start_call_main ../sysdeps/nptl/libc_start_call_main.h:58
    #4 0x7faf0c02a28a in __libc_start_main_impl ../csu/libc-start.c:360
    #5 0x55f71980f244 in _start (/home/claude/dbg05/prog/bugs_asan+0x1244)

SUMMARY: AddressSanitizer: heap-buffer-overflow /home/claude/dbg05/prog/bugs.c:12 in heap_overflow
Shadow bytes around the buggy address:
  0x501ffffffd80: 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
  0x501ffffffe00: 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
  0x501ffffffe80: 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
  0x501fffffff00: 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
  0x501fffffff80: 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
=>0x502000000000: fa fa 00 00[fa]fa fa fa fa fa fa fa fa fa fa fa
  0x502000000080: fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa
  0x502000000100: fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa
  0x502000000180: fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa
  0x502000000200: fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa
  0x502000000280: fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa fa
Shadow byte legend (one shadow byte represents 8 application bytes):
  Addressable:           00
  Partially addressable: 01 02 03 04 05 06 07
  Heap left redzone:       fa
  Freed heap region:       fd
  Stack left redzone:      f1
  Stack mid redzone:       f2
  Stack right redzone:     f3
  Stack after return:      f5
  Stack use after scope:   f8
  Global redzone:          f9
  Global init order:       f6
  Poisoned by user:        f7
  Container overflow:      fc
  Array cookie:            ac
  Intra object redzone:    bb
  ASan internal:           fe
  Left alloca redzone:     ca
  Right alloca redzone:    cb
==PID==ABORTING
```

Read it top down:

1. **What and where**: `heap-buffer-overflow`, a 4-byte **write**, in `heap_overflow` at `bugs.c:12`, called from `main` at line 50.
2. **Which object**: the address is `0 bytes after 16-byte region [...10, ...20)`. That is the four-`int` array, and the write went one element past its end.
3. **Who allocated it**: the allocation stack, `malloc` at line 11. For a use after free the report adds a third stack, where it was freed (section 7).
4. **The shadow bytes**: the bracketed `[fa]` is the shadow of the faulting address. The block is the two `00` bytes (16 addressable bytes), surrounded by `fa`, heap red zone. With the legend, the shadow says exactly what the bad address was.

Check the arithmetic: (0x502000000020 >> 3) + 0x7fff8000 = 0xa047fff8004, inside the row the report marks with `=>`.

### 2.3 Options that matter

ASan is configured at run time through `ASAN_OPTIONS` (colon-separated):

| Option | Default | Why change it |
|---|---|---|
| `detect_leaks` | 1 on Linux | LeakSanitizer at exit (section 3); 0 for programs that intentionally leak at exit |
| `halt_on_error` | 1 | Continue after the first error (needs building with `-fsanitize-recover=address`) |
| `detect_stack_use_after_return` | Depends on compiler | Moves stack frames to a "fake stack" so returning a pointer to a local is caught; costs more |
| `quarantine_size_mb` | 256 | Larger catches older use-after-frees; smaller saves memory |
| `malloc_context_size` | 30 | Frames recorded per allocation; section 8 shows it decides memory use for some programs |
| `abort_on_error`, `disable_coredump` | | Get a core (DBG 04) instead of only the report |
| `log_path` | stderr | Write reports to files, one per process |

Build with `-g` and `-fno-omit-frame-pointer` for good stacks, and at `-O1` or above in practice.

### 2.4 Stack and global overflows

The `stack` and `global` modes read element 4 of a 4-element array. ASan reported `stack-buffer-overflow` and `global-buffer-overflow` (section 7). The compiler placed red zones around each local array and each global, which only a compile-time tool can do: a tool that sees only the running binary, like Valgrind, does not know where one stack or global object ends and the next begins.

### 2.5 What ASan does not see

```c
/* misses.c: three bugs AddressSanitizer does not report */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
struct rec { char name[8]; int balance; };
void *volatile sink;
int main(int argc, char **argv) {
    (void)argv;
    setvbuf(stdout, NULL, _IONBF, 0);
    /* 1. overflow inside one object: name[8] runs into balance, still inside the allocation */
    struct rec *r = malloc(sizeof *r); r->balance = 100;
    memcpy(r->name, "Bartholomew", 12);
    printf("1. intra-object overflow: balance is now %d\n", r->balance);
    /* 2. a far out-of-bounds write that jumps over the red zone into another live block */
    char *a = malloc(64), *b = malloc(64); sink = a; sink = b; memset(b, 0, 64);
    long off = (long)(b - a) + argc + 2;              /* computed at run time: lands 3 bytes into b */
    a[off] = 'X';
    printf("2. stride past the red zone: b[3] is now '%c'\n", ((volatile char *)b)[3]);
    /* 3. reading uninitialised heap memory: ASan has no notion of initialisation */
    int *v = malloc(16); sink = v;
    printf("3. uninitialised read: %s\n", v[1] == 12345 ? "equal" : "not equal");
    free(r); free(a); free(b); free(v);
    return 0;
}
```

```text
$ ./misses_asan
1. intra-object overflow: balance is now 7824749
2. stride past the red zone: b[3] is now 'X'
3. uninitialised read: not equal
exit status 0
```

Exit status 0, no report, three real bugs:

1. **Overflow inside one object.** `name[8]` overflowed into `balance` in the same `struct`. ASan's red zones surround whole allocations, not fields, so writing past a field into its neighbour is invisible (clang has an experimental intra-object mode, from memory). The bytes `mew` in the balance are the same corruption as DBG 03's watchpoint lab, and the watchpoint is still how you find it.
2. **A far jump over the red zone.** An index far enough out of bounds lands in another live block's addressable bytes, and the shadow there says "fine". Red zones catch near overflows, which are the common kind, not arbitrary pointer arithmetic.
3. **Uninitialised reads.** ASan tracks addressability, not initialisation. That is MSan's job (section 5) or Memcheck's (section 6).

Also outside ASan's reach:

- **Data races**: ThreadSanitizer ([DBG 06](00_plan.md)).
- **Memory reached through code that was not instrumented**: assembly, or libraries built without ASan, apart from the intercepted library functions.
- **Use after free once the block has left quarantine and been reused.**

---

## 3. LeakSanitizer

On Linux, ASan includes **LeakSanitizer**. At exit it stops the program, scans the stacks, registers and globals for pointers into heap blocks, follows pointers from block to block, and reports every block it could not reach (it can also run alone with `-fsanitize=leak`). Section 7 shows the result for `leak`: **900 bytes in 9 objects**. The loop allocated 10 blocks, but the last one's pointer was still in the global `sink`, so that block was reachable and not reported.

That is the definition every leak checker uses: **unreachable at exit**. Memory a long-running server holds in a cache that never shrinks is reachable and invisible to LSan; that needs a heap profile (Massif, section 6.2, or heap profilers such as heaptrack and jemalloc's). Suppress known leaks in third-party code with a suppressions file (`LSAN_OPTIONS=suppressions=FILE`, with lines like `leak:libfoo.so`).

---

## 4. UndefinedBehaviorSanitizer

UBSan (`-fsanitize=undefined`, gcc and clang) adds checks for undefined behaviour at the operations where it happens, with little run-time machinery, so it is cheap: 1.5x in section 8's run. In the matrix it reported:

- the signed overflow and the over-wide shift in `ub`;
- `index 4 out of bounds for type 'int [4]'` for the stack and global arrays (`-fsanitize=bounds`, which works where the array size is known statically);
- `store to address ... with insufficient space` for the heap overflow (`-fsanitize=object-size`, which uses the compiler's knowledge of allocation sizes and needs optimisation to work).

| Check group | Catches |
|---|---|
| `signed-integer-overflow`, `shift` | Signed overflow, shifts by negative or too large amounts |
| `bounds` | Out-of-bounds array indexing with a known array size |
| `object-size` | Accesses beyond the size the compiler knows for an object |
| `null`, `alignment` | Dereferencing NULL; misaligned pointers |
| `vptr` (C++) | Calls on objects of the wrong dynamic type |
| `return`, `unreachable` | Falling off a non-void function, reaching `__builtin_unreachable` |
| `float-cast-overflow`, `float-divide-by-zero` | Not in `undefined` by default; add them explicitly |
| `implicit-conversion`, `unsigned-integer-overflow` (clang) | Not undefined behaviour, but often bugs; opt in |

By default UBSan prints and continues. Use `-fno-sanitize-recover=all` in tests so the first error fails the run. Because it is cheap, UBSan is the sanitizer some projects keep in production builds, usually with `-fsanitize-trap=all`: each check becomes a trap instruction with no run-time library, and a failure is a `SIGILL` like DBG 04's `ud2`.

---

## 5. MemorySanitizer

MSan (`-fsanitize=memory`, **clang only**) tracks whether every bit of memory has been initialised, in a shadow as large as the memory itself. It reports when an uninitialised value is **used**: in a conditional branch, as a pointer, or passed to a system call. It does not report merely copying one. With `-fsanitize-memory-track-origins` it also records where the value came from. In section 7, the report for `uninit` names line 39, the comparison, and `Uninitialized value was created by a heap allocation` at line 36, the `malloc`.

Two properties decide whether you can use it:

- **Everything must be instrumented**, including the C++ standard library and every other library. Memory written by uninstrumented code looks uninitialised, which gives false reports. Projects that use MSan build their dependencies with it, often with a separately built libc++. This lab's program uses only libc functions that MSan intercepts.
- **It cannot be combined with ASan** in one build (both own the shadow memory), so it is a separate CI job.

MSan also reported the use after free, as a use of uninitialised memory "created by a heap deallocation": it poisons freed memory as uninitialised. ASan reports the same bug more precisely.

---

## 6. Valgrind

### 6.1 Memcheck

Valgrind runs the **unmodified binary** on a synthetic CPU. It translates machine code into its own intermediate form, adds checks, and runs the result. **Memcheck**, the default tool, keeps two kinds of shadow information:

- whether each byte is addressable;
- whether each bit is defined, so it finds uninitialised values like MSan.

It replaces `malloc` and `free` with versions that add red zones and track blocks. No rebuild is needed, which is its great advantage: a release binary, a third-party library, a program you cannot recompile.

What it gives up:

- **Speed**: the dynamic translation cost 9.4x on section 8's workload, and the Red Hat comparison puts typical programs at 20 to 50 times slower.
- **Stack and global overflows**: a binary has no record of where one stack array ends and the next begins, so `stack` and `global` produced no invalid-read report. For `stack`, Memcheck noticed only later, when the garbage value read past the array reached a branch in `printf`: `Conditional jump or move depends on uninitialised value(s)`. Right symptom, wrong place.
- **UB**: no notion of signed overflow or shifts.
- **Threads run one at a time**, so timing changes; Helgrind and DRD are its race detectors (DBG 06).

Useful flags:

- `--leak-check=full` (with `--show-leak-kinds`, `--errors-for-leak-kinds`);
- `--track-origins=yes` (like MSan's origins, slower);
- `--error-exitcode=N` for tests;
- `--suppressions=FILE` and `--gen-suppressions=all`;
- `--vgdb=yes` with `--vgdb-error=0`, which stops at the first error and lets gdb attach to the program inside Valgrind.

### 6.2 Massif: who owns the heap over time

Memory that grows without leaking (a cache that never evicts, a queue nobody drains) is reachable, so leak checkers say nothing. Massif records heap snapshots over time with the allocation stacks that hold the memory:

```c
/* grow.c: a "cache" that never evicts, next to a buffer that is freed; which allocation site owns the memory? */
#include <stdlib.h>
#include <string.h>
struct entry { char key[48]; char value[200]; struct entry *next; };
static struct entry *cache;
__attribute__((noinline)) static void remember(int i) {          /* grows forever */
    struct entry *e = malloc(sizeof *e); memset(e, i, sizeof *e); e->next = cache; cache = e;
}
__attribute__((noinline)) static void handle(int i) {            /* temporary: freed each time */
    char *buf = malloc(64 * 1024); memset(buf, i, 64 * 1024); free(buf);
}
int main(void) {
    for (int i = 0; i < 20000; i++) { handle(i); remember(i); }
    return 0;
}
```

```text
$ ./massif.sh
    MB
5.027^                                                                       :
     |                                                                     :::
     |                                                                  ::::::
     |                                                               ::@::::::
     |                                                            :::::@::::::
     |                                                         :@::::::@::::::
     |                                                      ::::@::::::@::::::
     |                                                   :::::::@::::::@::::::
     |                                                ::@:::::::@::::::@::::::
     |                                             :::::@:::::::@::::::@::::::
     |                                          ::::::::@:::::::@::::::@::::::
     |                                       :::::::::::@:::::::@::::::@::::::
     |                                    ::::::::::::::@:::::::@::::::@::::::
     |                                 :::::::::::::::::@:::::::@::::::@::::::
     |                              ::::::::::::::::::::@:::::::@::::::@::::::
     |                            :@::::::::::::::::::::@:::::::@::::::@::::::
     |                         :@::@::::::::::::::::::::@:::::::@::::::@::::::
     |                      @:::@::@::::::::::::::::::::@:::::::@::::::@::::::
     |                   :::@:::@::@::::::::::::::::::::@:::::::@::::::@::::::
     |               :::::::@:::@::@::::::::::::::::::::@:::::::@::::::@::::::
   0 +----------------------------------------------------------------------->Mi
     0                                                                   1.599

Number of snapshots: 78
--- the last detailed snapshot: who holds the heap
96.97% (3,931,904B) (heap allocation functions) malloc/new/new[], --alloc-fns, etc.
->96.97% (3,931,904B) 0x109155: remember (grow.c:7)
96.97% (4,587,264B) (heap allocation functions) malloc/new/new[], --alloc-fns, etc.
->96.97% (4,587,264B) 0x109155: remember (grow.c:7)
```

The graph climbs steadily to 5 MB over the run. Every detailed snapshot attributes about 97% of the heap to `remember` at line 7. The 64 KiB buffer in `handle`, allocated and freed on every iteration, does not appear in them. Massif samples, and a block that lives briefly between snapshots is missed (`--peak-inaccuracy` and `--detailed-freq` tune this). For the question "why does this service grow", that is exactly the answer you want: the call stack that owns the memory still held, not the one that allocated the most bytes in total. heaptrack and the jemalloc and tcmalloc heap profilers answer the same question at lower cost on a live service.

### 6.3 Cachegrind: memory performance, not correctness

Cachegrind simulates the caches and counts references and misses per line of code. The same sum over a 2048 × 2048 `int` matrix, by rows and by columns:

```text
$ ./cg.sh
row: D refs:        21,042,528  (4,253,106 rd   + 16,789,422 wr)
row: D1  misses:       526,090  (  263,546 rd   +    262,544 wr)
row: LLd misses:       263,677  (    1,173 rd   +    262,504 wr)
col: D refs:        21,042,528  (4,253,106 rd   + 16,789,422 wr)
col: D1  misses:     4,458,250  (4,195,706 rd   +    262,544 wr)
col: LLd misses:       263,677  (    1,173 rd   +    262,504 wr)
```

The same number of data references (the 16.8 million writes are `memset` filling the matrix), but 263,546 first-level read misses row by row against 4,195,706 column by column: 16 times more. Row order reads each 64-byte line once for 16 consecutive `int`s. Column order jumps 8 KiB per step and misses on nearly every read. `cg_annotate` puts these counts against source lines. The simulated machine is a model, not the real CPU: confirm with `perf stat` hardware counters on the real one ([LX 05](../06_linux/00_plan.md)).

---

## 7. The same bugs under every tool

```sh
#!/bin/bash
# matrix.sh: every bug under every tool; prints what each tool reported, or "-" for nothing
DBG=/lib/x86_64-linux-gnu/libc_malloc_debug.so.0
run() { timeout 60 "$@" > /tmp/m.out 2>&1; echo $?; } 2>/dev/null
printf "%-7s %-11s %-24s %-22s %-27s %-18s %-13s\n" bug plain ASan+LSan UBSan MSan Valgrind MALLOC_CHECK_
for b in heap stack global uaf double leak uninit ub; do
  s=$(run ./bugs $b); plain=$([ $s -ne 0 ] && echo "dies ($s)" || echo "-")
  run ./bugs_asan $b > /dev/null
  asan=$(grep -oE '(AddressSanitizer|LeakSanitizer): [a-z-]+( double-free)?' /tmp/m.out | head -1 | sed 's/.*: //;s/detected/leak/'); asan=${asan:--}
  run ./bugs_ubsan $b > /dev/null
  ubsan=$(grep -o 'runtime error: .*' /tmp/m.out | sed -E 's/.*out of bounds.*/bounds/; s/.*insufficient space.*/object-size/; s/.*signed integer overflow.*/signed-overflow/; s/.*shift exponent.*/shift/' | sort -u | tr '\n' ',' | sed 's/,$//'); ubsan=${ubsan:--}
  run ./bugs_msan $b > /dev/null
  msan=$(grep -oE 'MemorySanitizer: [a-z-]+' /tmp/m.out | head -1 | sed 's/.*: //'); msan=${msan:--}
  run valgrind -q --leak-check=full --errors-for-leak-kinds=definite --error-exitcode=99 ./bugs $b > /dev/null
  vg=$(grep -oE '(Invalid (read|write|free)|Conditional jump|definitely lost)' /tmp/m.out | head -1); vg=${vg:--}
  s=$(LD_PRELOAD=$DBG MALLOC_CHECK_=3 run ./bugs $b); mc=$([ $s -ne 0 ] && echo "aborts ($s)" || echo "-")
  printf "%-7s %-11s %-24s %-22s %-27s %-18s %-13s\n" $b "$plain" "$asan" "$ubsan" "$msan" "$vg" "$mc"
done
```

```text
$ ./matrix.sh
bug     plain       ASan+LSan                UBSan                  MSan                        Valgrind           MALLOC_CHECK_
heap    -           heap-buffer-overflow     object-size            -                           Invalid write      aborts (134)
stack   -           stack-buffer-overflow    bounds,object-size     -                           Conditional jump   -
global  -           global-buffer-overflow   bounds,object-size     -                           -                  -
uaf     -           heap-use-after-free      -                      use-of-uninitialized-value  Invalid read       -
double  dies (134)  attempting double-free   -                      -                           Invalid free       aborts (134)
leak    -           leak                     -                      -                           definitely lost    -
uninit  -           -                        -                      use-of-uninitialized-value  Conditional jump   -
ub      -           -                        shift,signed-overflow  -                           -                  -
```

| Bug | Best tool here | Notes |
|---|---|---|
| Heap overflow | ASan | Also UBSan `object-size`, Memcheck, `MALLOC_CHECK_` (it checks a byte after the block when freed) |
| Stack array overflow | ASan | UBSan `bounds` too; Memcheck saw only a later use of the garbage |
| Global array overflow | ASan | UBSan `bounds` too; Memcheck nothing |
| Use after free | ASan | Memcheck too; MSan reported it as an uninitialised use |
| Double free | ASan | Memcheck, `MALLOC_CHECK_`, and the plain build's tcache check |
| Leak | LSan (in ASan) | Memcheck too; only unreachable blocks |
| Uninitialised read | MSan | Memcheck too; ASan and UBSan cannot |
| Signed overflow, shift | UBSan | Nothing else |

No single tool caught all eight. ASan with UBSan caught seven; the eighth, the uninitialised read, needs MSan or Memcheck.

What the reports look like for the bugs not shown yet:

```text
$ ./reports.sh
=== ASan, use after free (the three stacks: the bad access, the free, the allocation)
==PID==ERROR: AddressSanitizer: heap-use-after-free on address 0x503000000040 at pc 0x56069d3f86e0 bp 0x7ffc2c4c1800 sp 0x7ffc2c4c17f0
READ of size 1 at 0x503000000040 thread T0
    #0 0x56069d3f86df in use_after_free /home/claude/dbg05/prog/bugs.c:23
    #1 0x56069d3f8806 in main /home/claude/dbg05/prog/bugs.c:53
0x503000000040 is located 0 bytes inside of 32-byte region [0x503000000040,0x503000000060)
freed by thread T0 here:
    #1 0x56069d3f86b9 in use_after_free /home/claude/dbg05/prog/bugs.c:22
previously allocated by thread T0 here:
    #1 0x56069d3f86ae in use_after_free /home/claude/dbg05/prog/bugs.c:21
=== LSan (part of ASan), leak
Direct leak of 900 byte(s) in 9 object(s) allocated from:
    #1 0x5621caf49554 in leak /home/claude/dbg05/prog/bugs.c:32
SUMMARY: AddressSanitizer: 900 byte(s) leaked in 9 allocation(s).
=== MSan with origins, uninitialised read
==PID==WARNING: MemorySanitizer: use-of-uninitialized-value
    #0 0x5564a6c51788 in uninit /home/claude/dbg05/prog/bugs.c:39:14
    #1 0x5564a6c51428 in main /home/claude/dbg05/prog/bugs.c:56:35
  Uninitialized value was created by a heap allocation
    #0 0x5564a6bf4f66 in malloc
    #1 0x5564a6c51723 in uninit /home/claude/dbg05/prog/bugs.c:36:14
=== Valgrind Memcheck, use after free
==PID== Invalid read of size 1
==PID==    at 0x1092C8: use_after_free (bugs.c:23)
==PID==    by 0x10946A: main (bugs.c:53)
==PID==  Address 0x4a81040 is 0 bytes inside a block of size 32 free'd
==PID==    at 0x484988F: free (in /usr/libexec/valgrind/vgpreload_memcheck-amd64-linux.so)
==PID==    by 0x1092C7: use_after_free (bugs.c:22)
==PID==    by 0x10946A: main (bugs.c:53)
==PID==  Block was alloc'd at
==PID==    at 0x4846828: malloc (in /usr/libexec/valgrind/vgpreload_memcheck-amd64-linux.so)
==PID==    by 0x1092BC: use_after_free (bugs.c:21)
==PID==    by 0x10946A: main (bugs.c:53)
uaf: finished, result 0
```

The use-after-free reports carry **three stacks**: the bad read at line 23, the `free` at line 22 and the `malloc` at line 21. That is what makes use-after-free debuggable, because the bug is almost always in the relationship between those three places. Memcheck gives the same three. The leak report gives the allocation site only. A leak's bug is the missing `free`, which no tool can point at.

---

## 8. What each tool costs

The cost was measured on a separate pointer-heavy workload, `work.c`: five rounds of building and freeing a 400,000-node binary search tree. Each tool's time is the best of five runs (Valgrind, best of two), with peak resident memory. Timings on this VM varied by up to 30% between attempts, so read the factors as rough:

```text
$ python3 bench.py
tool                      time s  slowdown    peak MB  memory x
native                      0.97      1.0x         14      1.0x
MALLOC_CHECK_=3             1.27      1.3x         20      1.4x
UBSan                       1.49      1.5x         16      1.2x
ASan (+LSan)                5.68      5.8x       1012     73.2x
ASan, malloc_context=2      1.81      1.9x        126      9.1x
ASan + UBSan                5.63      5.8x       1014     73.3x
MSan                        1.89      1.9x         33      2.4x
Valgrind Memcheck           9.13      9.4x        250     18.1x
```

- **UBSan and `MALLOC_CHECK_` cost little** (1.5x and 1.3x here, with UBSan commonly quoted near 1.2x), which is why they are candidates for always-on builds.
- **MSan cost 1.9x in time and 2.4x in memory** here; the documentation's typical figure is 3x.
- **ASan cost 5.8x in time and 73x in memory** (1 GB) on this workload, far more than its documented typical 2x. The cause is in the next row: with `malloc_context_size=2` the run took 1.9x and 126 MB. By default ASan stores a 30-frame stack for every allocation in a deduplicated stack depot. The tree insert is recursive, so allocations come from stacks of every depth, almost all distinct, and storing them dominated both time and memory. A workload with few allocation sites would see much less. Measure your own program, and know this option exists for programs with deep or recursive allocation paths, at the cost of shorter allocation stacks in reports.
- **Valgrind cost 9.4x in time and 18x in memory**, with no rebuild. On compute-heavy code the factor is higher, the 20 to 50 times quoted earlier.

| Tool | Rebuild | Catches | Cannot combine with | CPU, typical (here) |
|---|---|---|---|---|
| ASan (+LSan) | Yes | Overflows (heap, stack, global), use after free and return, double free, leaks | MSan, TSan | 2x (5.8x, 1.9x with short stacks) |
| UBSan | Yes | Undefined arithmetic, bounds, null, alignment, type | Anything | small (1.5x) |
| MSan | Yes, everything, clang | Uninitialised uses, with origins | ASan, TSan | 3x (1.9x) |
| TSan | Yes | Data races (DBG 06) | ASan, MSan | 5 to 15x |
| Valgrind Memcheck | No | Heap errors, uninitialised uses, leaks | Sanitized binaries | 20 to 50x (9.4x) |
| `MALLOC_CHECK_` | No | Some heap corruption at `free` time | Sanitized binaries | small (1.3x) |

---

## 9. Hardware-assisted and production-grade checking

- **HWASan** (clang, AArch64) uses the CPU's **top-byte ignore**: the top 8 bits of a pointer are not used for addressing, so they can carry a random tag. Each 16-byte granule of memory gets a tag in a shadow (1 byte per 16, not ASan's 1 per 8). Every allocation gives the pointer and its memory the same random tag, and each access checks that they match. There are no red zones and no quarantine, so memory overhead is far lower than ASan's. Detection is probabilistic: a bad access hits a matching tag about 1 time in 256. Android uses it widely.
- **Arm MTE** (Memory Tagging Extension, Armv8.5) moves the check into hardware. Memory has a **4-bit allocation tag per 16-byte granule**. The pointer carries a 4-bit logical tag in bits 59 to 56 (on top of top-byte ignore). The CPU compares them on every access. In synchronous mode a mismatch raises `SIGSEGV` with `SEGV_MTESERR` and the faulting address, and the access is not performed. Asynchronous mode is cheaper, with no faulting address. The allocator tags memory with `PROT_MTE` mappings. Overhead is low enough for production on hardware that has it (Pixel phones since the 8, from memory). For an embedded Arm platform engineer, this is the future of memory-safety checking.
- **GWP-ASan** samples a tiny fraction of allocations into guarded pages in production builds and reports overflows and use-after-free with stacks, at negligible cost (Chrome, Android and others, from memory).
- **KASAN** applies the ASan idea to the Linux kernel (`CONFIG_KASAN`): generic mode with 1/8 shadow, plus software and hardware tag-based modes. It belongs to the kernel track (K 08).

---

## 10. glibc's own checks, and the watchpoint

glibc has cheap checks of its own:

- **tcache and chunk-header checks** are always on: the plain build's double free was caught by one;
- **`MALLOC_CHECK_=3`** adds checks at `malloc` and `free` time, such as a guard byte after each block. Since glibc 2.34 it works only with `libc_malloc_debug.so` preloaded, as in this lab. It caught the heap overflow and the double free. It cannot catch reads, or anything the allocator never looks at;
- **`MALLOC_PERTURB_=N`** fills allocated and freed memory with a byte pattern, which turns uninitialised and use-after-free reads into visible garbage;
- **`mtrace()`** with `MALLOC_TRACE` logs every allocation for a leak report. It also needs the debug library now; it was not run here because the `mtrace` script is not installed.

When the corruption is inside an object (section 2.5), or the program cannot be rebuilt or slowed down, the tool is DBG 03's **watchpoint**:

1. find a value that goes wrong;
2. `watch -l` its address from a point where it is right;
3. filter out legitimate writers.

In practice the order is: sanitizers in CI to stop most of these bugs being merged, Memcheck for binaries you cannot rebuild, and watchpoints and `rr` ([DBG 08](00_plan.md)) for the ones that get through.

```mermaid
flowchart TD
  Q["suspected memory bug"] --> R{"can you rebuild?"}
  R -- yes --> A["ASan + UBSan first<br/>(overflows, UAF, double free, leaks, UB)"]
  A --> U{"wrong values but nothing reported?"}
  U -- yes --> M["MSan build (clang, all code instrumented)<br/>or Memcheck --track-origins"]
  U -- no --> F["fix; add the input as a test"]
  R -- no --> V["Valgrind Memcheck on the binary<br/>(slow; no stack/global overflows)"]
  M --> W{"still unexplained, or corruption inside one object?"}
  V --> W
  W -- yes --> G["watchpoint on the corrupted address (DBG 03)<br/>or record with rr and run backwards (DBG 08)"]
  Q --> L{"memory grows but no leak reported?"}
  L -- yes --> H["heap profile: Massif, heaptrack,<br/>jemalloc/tcmalloc profiling"]
```

---

## 11. Sanitizers in CI

What teams typically run, from the facts above:

1. **ASan + UBSan** build of the test suite on every change, with `-fno-sanitize-recover=all`, `-g -O1 -fno-omit-frame-pointer`, `ASAN_OPTIONS=detect_leaks=1:abort_on_error=1` and suppressions for known third-party issues.
2. **TSan** build of the concurrency tests (DBG 06), a separate job.
3. **MSan** build where the dependencies can be instrumented, otherwise a nightly Memcheck run with `--track-origins=yes`.
4. **Fuzzing** with the ASan + UBSan build (libFuzzer, AFL++), because sanitizers only check paths that run, and fuzzers find the paths. That is how most sanitizer bugs are actually found ([C 11](../02_c_language/00_plan.md)).
5. **UBSan in trap mode or GWP-ASan in production** where the cost is acceptable, and MTE on hardware that has it.

---

## 12. Common mistakes

- **Believing a passing test means no memory bugs**: seven of eight ran clean here.
- **Running only ASan** and missing uninitialised reads, which it cannot see.
- **Trying to combine ASan with MSan or TSan** in one build.
- **MSan on a program whose libraries are not instrumented**, then drowning in false reports.
- **Expecting Valgrind to catch stack or global array overflows.**
- **Treating "no leaks reported" as "memory does not grow"**: reachable growth needs a heap profile.
- **Sanitizer builds at `-O0` only**: some UBSan checks (`object-size`) need optimisation, and bugs that appear only optimised are missed.
- **Letting UBSan recover**, so errors scroll past in a passing test run.
- **Assuming ASan's cost is always 2x**: allocation-heavy code with deep stacks paid 5.8x and 73x memory here until `malloc_context_size` was reduced.
- **Ignoring intra-object overflows** because ASan was silent.
- **Running sanitizers without fuzzing**, so only the paths the tests already cover are checked.

---

## 13. Interview questions

**Q1. How does AddressSanitizer detect a heap overflow?**
Its allocator surrounds each block with poisoned red zones; every 8 bytes of memory have a shadow byte at `(addr >> 3) + 0x7fff8000` on x86-64; the compiler inserts a check before each access that loads the shadow and reports if the bytes are not addressable. In the lab: `shr $3`, load from `0x7fff8000(%rax)`, compare, then the store.

**Q2. What do the shadow byte values mean?**
0: all 8 bytes addressable; 1 to 7: only the first k; negative: none, with the value saying why (fa heap red zone, fd freed, f1/f2/f3 stack red zones, f9 global red zone, and others).

**Q3. How does ASan catch use after free?**
Freed blocks are poisoned and kept in a quarantine (256 MB by default) instead of being reused at once, so a later access hits poison; the report gives the access, free and allocation stacks.

**Q4. What does ASan cost, and what controls it?**
Typically about 2x CPU and 1.5 to 3x memory from shadow, red zones and quarantine. In the lab a recursive allocation-heavy workload paid 5.8x and 73x memory, mostly for recording 30-frame allocation stacks; `malloc_context_size=2` brought it to 1.9x and 126 MB.

**Q5. What can ASan not find?**
Uninitialised reads, data races, overflows within one object, accesses that jump past the red zone into another live block, use after free once the block has left quarantine, and bugs in uninstrumented code. All three demonstrated misses exited 0.

**Q6. What does LeakSanitizer consider a leak?**
A block not reachable from stacks, registers or globals at exit. In the lab 9 of 10 blocks were reported because the tenth was still referenced by a global; reachable growth is not a leak to it.

**Q7. What does UBSan catch, and why is it cheap?**
Signed overflow, invalid shifts, out-of-bounds indexing with known sizes, object-size violations, null and misaligned pointers, and more; each check is inline at the operation with a small runtime. 1.5x in the lab; trap mode needs no runtime and can ship.

**Q8. ASan and MSan: why both, and why not together?**
ASan checks addressability, MSan initialisation; both need the shadow address space, so they are separate builds. MSan also needs every library instrumented.

**Q9. How does MSan avoid reporting every copy of uninitialised data?**
It propagates the shadow through copies and arithmetic and reports only uses that change behaviour: branches, pointer dereferences, system call arguments. Origins tracking records where the value came from.

**Q10. ASan or Valgrind?**
ASan when you can rebuild: faster (2x against 20 to 50x), catches stack and global overflows Memcheck misses. Memcheck when you cannot rebuild, for uninitialised reads without MSan's all-code requirement, or for a quick check of a release binary.

**Q11. Why does Valgrind miss stack array overflows?**
It sees the binary, not the source, so it has no record of where each stack or global object ends; only the compiler knows, and ASan's compiler pass adds the red zones.

**Q12. Memory grows for days and no leak is reported. What do you use?**
A heap profiler that attributes live memory to allocation stacks over time: Massif in a test, heaptrack or jemalloc/tcmalloc profiling on the service. In the lab Massif put 97% of the heap on `remember` at line 7, a cache that never evicts.

**Q13. What is HWASan and how is it different from ASan?**
It tags pointers (top byte, ignored by the CPU) and 16-byte memory granules with random tags and checks they match on access; no red zones or quarantine, much lower memory, probabilistic detection; AArch64.

**Q14. What is Arm MTE?**
Hardware memory tagging: a 4-bit tag per 16-byte granule, a 4-bit tag in pointer bits 59 to 56, compared by the CPU on each access; synchronous mode faults with `SEGV_MTESERR` and the address, asynchronous mode is cheaper. Low enough cost for production.

**Q15. What can glibc tell you without any rebuild?**
Its chunk and tcache checks (the double free in the lab), `MALLOC_CHECK_=3` with `libc_malloc_debug.so` (caught the heap overflow at `free`), `MALLOC_PERTURB_` to expose uninitialised and stale reads, and `mtrace` for allocation logs.

**Q16. A field of a struct is corrupted, ASan is silent. What next?**
It is probably an overflow inside the object; use a watchpoint on the field's address with conditions, or `rr` to replay and watch backwards.

**Q17. What would you run in CI for a C/C++ codebase?**
ASan + UBSan on every change with no recovery, a TSan job for concurrent tests, MSan or nightly Memcheck for uninitialised reads, fuzzing with the sanitized build, and suppressions reviewed.

**Q18. Why fuzz with sanitizers?**
Sanitizers only check executed paths; fuzzers generate inputs that reach new paths, and silent memory bugs on those paths become crashes the fuzzer can record.

**Q19. What does Cachegrind measure, and what is its limit?**
Simulated cache references and misses per source line; in the lab column-order traversal had 16 times the first-level read misses of row order. It models a cache, so confirm with hardware counters.

**Q20. Your binary runs fine natively but crashes under ASan. Is ASan wrong?**
Almost never: it found a real bug that was silent before, or the build mixes instrumented and uninstrumented code inconsistently (for example a library compiled with different struct layouts), or the program depends on uninitialised or freed memory contents. Read the report before suspecting the tool.

---

## 14. Scenarios and where to practise

All programs and scripts are in [`labs/sanitizer_matrix/`](labs/sanitizer_matrix/README.md); run `build.sh` first.

**S1. "Tests pass, production crashes with corrupted data now and then."**
*Where to practise:* `bugs.c` under `matrix.sh`.
*Approach:* ASan + UBSan build of the tests with no recovery; if clean, MSan or Memcheck for uninitialised reads; fuzz the input parsers with the sanitized build; then watchpoints or `rr` for what remains.

**S2. "Read this ASan report and tell me the bug."**
*Where to practise:* `./bugs_asan heap`, `./bugs_asan uaf`.
*Approach:* the kind and access size, the faulting frame, which object and the offset from it, allocation and free stacks, the shadow row; then the code relationship between the stacks.

**S3. "A third-party binary leaks or corrupts memory; no source rebuild possible."**
*Where to practise:* `valgrind --leak-check=full --track-origins=yes ./bugs uaf` and the other modes.
*Approach:* Memcheck with origins and suppressions, `--vgdb` to stop at the first error, knowing it misses stack and global overflows; `MALLOC_CHECK_` and `MALLOC_PERTURB_` for a faster first look.

**S4. "The service's memory grows 2% a day; LSan finds nothing."**
*Where to practise:* `grow.c` with `massif.sh`.
*Approach:* distinguish leak, reachable growth and fragmentation; heap profile over time; find the owning stack; check eviction and caps.

**S5. "ASan makes our tests take ten times longer and run out of memory."**
*Where to practise:* `bench.py`, varying `ASAN_OPTIONS`.
*Approach:* measure; check allocation-stack depth (`malloc_context_size`), quarantine size, `detect_stack_use_after_return`; shard the tests; keep UBSan everywhere and ASan on a subset if needed.

**S6. "Design memory-safety checking for an Arm embedded platform."**
*Where to practise:* section 9.
*Approach:* sanitizers in host-side unit tests and fuzzing; HWASan or MTE on target where the SoC supports it; GWP-ASan-style sampling in field builds; UBSan trap mode; KASAN for kernel and driver work.

**S7. "A struct field is overwritten; ASan is clean."**
*Where to practise:* `misses.c` case 1, with DBG 03's `corrupt.c`.
*Approach:* intra-object overflow; watchpoint with conditions on the field; check `memcpy` and `strcpy` sizes into adjacent fields; `-D_FORTIFY_SOURCE` and `__builtin_object_size` checks.

---

## 15. Strong answers (outlines)

**S1.** (1) ASan + UBSan, no recovery; (2) MSan or Memcheck; (3) fuzz; (4) watchpoint or `rr`.
**S2.** (1) Kind and size; (2) frame; (3) object and offset; (4) three stacks; (5) shadow row.
**S3.** (1) Memcheck with origins; (2) suppressions; (3) `--vgdb`; (4) its blind spots; (5) glibc checks.
**S4.** (1) Leak against growth; (2) heap profile; (3) owning stack; (4) eviction.
**S5.** (1) Measure; (2) `malloc_context_size`; (3) quarantine and fake stack; (4) shard.
**S6.** (1) Host sanitizers and fuzzing; (2) HWASan or MTE; (3) sampling; (4) UBSan trap; (5) KASAN.
**S7.** (1) Intra-object; (2) watchpoint; (3) copy sizes; (4) fortify.

---

## 16. Cheat sheet

```text
BUILD      -g -O1 -fno-omit-frame-pointer  plus:
           -fsanitize=address (+LSan) | -fsanitize=undefined [-fno-sanitize-recover=all] [-fsanitize-trap=all]
           -fsanitize=memory -fsanitize-memory-track-origins (clang only, all code) | -fsanitize=thread (DBG 06)
           compatible: address+undefined, memory+undefined, thread+undefined; never address+memory, address+thread
ASAN       shadow = (addr >> 3) + 0x7fff8000; 00 ok, 01-07 partial, fa heap rz, fd freed, f1-f3 stack, f9 global
           ASAN_OPTIONS=detect_leaks=1:halt_on_error=1:abort_on_error=1:quarantine_size_mb=N:malloc_context_size=N
           :detect_stack_use_after_return=1:log_path=FILE   LSAN_OPTIONS=suppressions=FILE
VALGRIND   valgrind --leak-check=full --track-origins=yes --error-exitcode=99 [--vgdb=yes --vgdb-error=0] PROG
           --tool=massif + ms_print | --tool=cachegrind --cache-sim=yes + cg_annotate
GLIBC      LD_PRELOAD=libc_malloc_debug.so.0 MALLOC_CHECK_=3 | MALLOC_PERTURB_=N | mtrace() + MALLOC_TRACE
COSTS      UBSan small (1.5x here) | ASan ~2x (5.8x here, memory 73x until malloc_context_size=2) | MSan ~3x (1.9x)
           TSan 5-15x | Memcheck 20-50x (9.4x here)
```

| Bug | Tool |
|---|---|
| Heap, stack, global overflow | ASan (Memcheck: heap only) |
| Use after free, double free | ASan, Memcheck |
| Leak (unreachable) | LSan, Memcheck |
| Growth (reachable) | Massif, heaptrack, jemalloc profiling |
| Uninitialised read | MSan, Memcheck `--track-origins` |
| Signed overflow, shifts, bounds | UBSan |
| Overflow inside a struct | Watchpoint, `_FORTIFY_SOURCE` |
| Data race | TSan (DBG 06) |

---

## 17. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **The AddressSanitizer material:**
  - Serebryany's LLVM developer meeting slides: shadow = (addr >> 3) + offset, the instrumentation for 1-, 2-, 4- and 8-byte accesses, red zones, quarantine, allocation stacks, 1.5x to 4x slowdown for server applications;
  - Microsoft's shadow-byte page (one shadow byte per 8 bytes, 0 and 1 to 7);
  - Trail of Bits' ASan article (the shadow legend values);
  - clang's AddressSanitizer documentation (typical slowdown 2x);
  - clang's hardware-assisted ASan design page (ASan's overhead coming from red zones, quarantine and shadow);
  - the kernel's KASAN documentation.
- **Clang's MemorySanitizer documentation**: typical slowdown 3x, reporting on branches and pointer use, origin tracking with `-fsanitize-memory-track-origins`.
- **Red Hat's comparison of sanitizers and Valgrind**:
  - Valgrind 20 to 50 times slower;
  - the table of what each catches, including Memcheck missing stack and global overruns;
  - MSan not combinable with ASan.
- **The kernel's Arm MTE documentation**: 4-bit tags per 16-byte granule, logical tag in bits 59 to 56, top-byte ignore, `PROT_MTE`, synchronous `SEGV_MTESERR` and asynchronous `SEGV_MTEAERR` modes.

**Run fresh for this tutorial** on Linux 6.18 with `gcc` 13.3, `clang` 18.1.3, glibc 2.39 and Valgrind 3.22:

- every build and run shown;
- the matrix;
- the ASan report and disassembly;
- the three misses;
- the cost measurements, whose timings varied by up to 30% between attempts on this VM (the best of several runs is shown);
- Massif and Cachegrind.

**From memory, check before quoting:**

- the ASan option defaults;
- `detect_stack_use_after_return` defaults by compiler;
- that `-fsanitize=leak` runs alone;
- the UBSan check names outside those seen in the runs;
- `-fsanitize-trap`;
- MSan and libc++;
- TSan's cost figure;
- Valgrind's `--vgdb` options;
- `MALLOC_CHECK_` needing `libc_malloc_debug.so` since glibc 2.34 (consistent with the runs, which needed the preload);
- `MALLOC_PERTURB_`;
- HWASan's 1-in-256 detection;
- Pixel MTE and GWP-ASan deployments;
- clang's intra-object overflow mode;
- `_FORTIFY_SOURCE`.

**Not run, and why:**

- HWASan and MTE: the VM is x86-64 with no tagging hardware;
- TSan: DBG 06;
- `mtrace`: the script is not installed;
- heaptrack and jemalloc profiling: not installed;
- fuzzing: C 11.

Earlier and later: [DBG 04](04_crashes_core_dumps_and_symbols.md); DBG 06 (concurrency bugs: deadlocks, races and heisenbugs) is next in the [debugging plan](00_plan.md).
