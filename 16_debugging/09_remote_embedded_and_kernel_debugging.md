# DBG 09: Remote, embedded and kernel debugging

*Part of the [debugging plan](00_plan.md) · You need: [DBG 02](02_gdb_fundamentals.md) and [DBG 03](03_gdb_advanced.md) (gdb), [DBG 04](04_crashes_core_dumps_and_symbols.md) (symbols and build IDs), [DRV 01](../09_drivers/01_kernel_modules.md) (modules). [K 08](../08_kernel/00_plan.md) continues with oops decoding, ftrace, KASAN, lockdep and kdump; [DRV 04](../09_drivers/04_sysfs_procfs_debugfs.md) with debugfs; the [embedded plan](../13_embedded/00_plan.md) with RTOS-level debugging.*

So far the program and the debugger shared one machine. On an access point, a router, a microcontroller or inside the kernel they do not:

- the target has no room for gdb, no debug symbols, sometimes no operating system;
- it may be a different CPU architecture;
- it may be the kernel itself, which cannot be stopped by a user-space tool running on top of it.

The answer in every case is the same split: a small **stub** on or next to the target that can stop the CPU, read and write registers and memory, and set breakpoints; and the full **debugger** on a host, with the symbols, talking to the stub over a wire. This tutorial runs every variant of that split that runs without hardware. Interview questions for embedded, driver and platform roles:

- "How does remote debugging work? What runs where?"
- "Why do you need a sysroot?"
- "A Cortex-M board stops in the HardFault handler. Walk me through finding the cause."
- "How do you debug a kernel module?"
- "What is the difference between debugging the kernel under QEMU, with kgdb and over JTAG?"

A weak answer names tools. A strong answer:

- explains the stub and host split and what the remote protocol carries;
- keeps symbols on the host and matches them to the target binary exactly (build IDs, sysroot);
- reads a Cortex-M exception frame and fault status registers without a debugger GUI;
- knows that QEMU's stub, kgdb and a JTAG/SWD probe give the same gdb view from three different places, each with its own limits.

Everything below ran on Linux 6.18 with 2 CPUs, gdb 15.1, `gdb-multiarch` 15.1, `gdbserver`, QEMU 8.2 (user mode for AArch64; system mode for x86-64 and an emulated Cortex-M3 board), `arm-none-eabi-gcc` and a 6.8.12 kernel built for this tutorial. No physical board or debug probe was available, so OpenOCD and SWD are explained, not run.

**By the end you can:**

- debug a stripped binary on a target with `gdbserver`, with symbols on the host, and read the remote protocol;
- debug a program for another architecture with `gdb-multiarch`, a sysroot and QEMU's gdb stub;
- run bare-metal Cortex-M code in QEMU, catch a HardFault, read the stacked frame and decode CFSR, HFSR and BFAR;
- explain how the same session works over SWD with OpenOCD or a vendor probe;
- build a kernel for debugging, boot it in QEMU stopped, and use `vmlinux` with the `lx-*` helpers, including breakpoints in a module;
- use kgdb over a serial port, and say when to prefer it, QEMU or JTAG;
- know where this hands over to kernel crash analysis (K 08).

---

## 1. The split: stub on the target, debugger on the host

```mermaid
flowchart LR
    subgraph Host
        G["gdb / gdb-multiarch<br/>symbols: unstripped ELF, vmlinux, sysroot"]
    end
    subgraph Wire["Remote serial protocol over TCP or serial"]
    end
    subgraph Targets
        A["gdbserver<br/>(Linux process on the target)"]
        B["QEMU gdb stub<br/>(-g for user mode, -s for system mode)"]
        C["kgdb<br/>(inside the target kernel)"]
        D["OpenOCD / J-Link / ST-LINK server<br/>(drives a JTAG or SWD probe)"]
    end
    G <--> Wire
    Wire <--> A
    Wire <--> B
    Wire <--> C
    Wire <--> D
```

| Stub | Where it runs | What it can stop | Typical use |
|---|---|---|---|
| `gdbserver` | On the target, as a Linux process | One process (or several with `--multi`) | Applications on embedded Linux, containers, other machines |
| QEMU `-g PORT` | In the QEMU user-mode emulator | One emulated process | Cross-architecture programs without hardware |
| QEMU `-s` (`-gdb tcp::1234`) | In the hypervisor, outside the guest | The whole virtual machine, kernel included | Kernel, bootloader, bare-metal firmware |
| kgdb | Inside the target kernel | The kernel (all CPUs) | Real kernels on hardware with a serial line |
| OpenOCD, J-Link GDB server, ST-LINK GDB server | On the host, driving a probe | The physical CPU through its debug port | Microcontrollers, bootloaders, board bring-up |

They all speak the gdb **remote serial protocol** (RSP), so the gdb commands are the same everywhere. What differs is how much of the machine the stub controls, and what it costs to stop it.

---

## 2. `gdbserver`: a stripped target, symbols on the host

/* target.c: the program we debug "on the target": it parses a config line and divides by a field */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
struct config { int rate; int divisor; };
__attribute__((noinline)) static int parse(const char *line, struct config *c) {
    return sscanf(line, "rate=%d divisor=%d", &c->rate, &c->divisor) == 2 ? 0 : -1;
}
__attribute__((noinline)) static int per_slot(const struct config *c) { return c->rate / c->divisor; }
int main(int argc, char **argv) {
    struct config c = { 0, 0 };
    const char *line = argc > 1 ? argv[1] : "rate=1000 divisor=4";
    if (parse(line, &c)) { fprintf(stderr, "bad config\n"); }
    printf("per slot: %d\n", per_slot(&c));
    return 0;
}

#!/bin/bash
# remote.sh: the stripped binary runs under gdbserver (the "target"); gdb on the "host" has the debug copy
echo "--- target side: gdbserver starts the stripped program and waits"
gdbserver --once :2345 ./target "rate=1000 divisorr=4" > /tmp/gs.log 2>&1 &
sleep 0.5; head -2 /tmp/gs.log
echo "--- host side: gdb with the unstripped file, connected over TCP"
gdb -q -batch -ex 'set sysroot /' -ex 'file target.debug' -ex 'target remote :2345' -ex continue \
    -ex bt -ex 'print *c' -ex 'info sharedlibrary' 2>&1 | grep -vE '^$|libthread_db|Reading|warning: (Unable|Could not)|^For more|^Download'
wait
echo "--- a second session with 'set debug remote 1': one packet of each kind, in order"
gdbserver --once :2346 ./target > /dev/null 2>&1 &
sleep 0.5
gdb -q -batch -ex 'set sysroot /' -ex 'file target.debug' -ex 'set debug remote 1' -ex 'target remote :2346' \
    -ex 'break per_slot' -ex continue -ex 'kill' > /tmp/rsp.log 2>&1
# one example of each kind of packet, in the order the session sent them
L=$(grep -oE '(Sending packet|Packet received): .*' /tmp/rsp.log | sed -E 's/^Sending packet: /-> /; s/^Packet received: /<- /')
for p in '-> \$qSupported' '-> \$QStartNoAckMode' '-> \$qXfer:features' '-> \$\?#' '-> \$m[0-9a-f]+,' '-> \$Z0,' '-> \$vCont;c' '<- T05' '-> \$g#' '<- [0-9a-f]{40}' '-> \$vKill|-> \$k#'; do
  echo "$L" | grep -m1 -E "^($p)" | cut -c1-96
done
wait 2>/dev/null; true

```text
14472 target
20216 target.debug
bad config
/bin/bash: line 1:  8250 Floating point exception./target 'rate=1000 divisorr=4'
exit status 136
--- target side: gdbserver starts the stripped program and waits
Process ./target created; pid = 8255
Listening on port 2345
--- host side: gdb with the unstripped file, connected over TCP
0x00007ffff7fe4540 in _start () from /lib64/ld-linux-x86-64.so.2
Program received signal SIGFPE, Arithmetic exception.
0x00005555555551ac in per_slot (c=c@entry=0x7fffffff9830) at target.c:9
9       __attribute__((noinline)) static int per_slot(const struct config *c) { return c->rate / c->divisor; }
#0  0x00005555555551ac in per_slot (c=c@entry=0x7fffffff9830) at target.c:9
#1  0x0000555555555229 in main (argc=<optimized out>, argv=<optimized out>) at target.c:14
$1 = {rate = 1000, divisor = 0}
From                To                  Syms Read   Shared Object Library
0x00007ffff7fc6000  0x00007ffff7ff0195  Yes         /lib64/ld-linux-x86-64.so.2
0x00007ffff7c28800  0x00007ffff7db0039  Yes         /lib/x86_64-linux-gnu/libc.so.6
--- a second session with 'set debug remote 1': one packet of each kind, in order
-> $qSupported:multiprocess+;swbreak+;hwbreak+;qRelocInsn+;fork-events+;vfork-events+;exec-event
-> $QStartNoAckMode#b0
-> $qXfer:features:read:target.xml:0,1000#0c
-> $?#3f
-> $m555555554040,2d8#d7
-> $Z0,5555555551a9,1#bb
-> $vCont;c:p204a.-1#d5
<- T0506:0000000000000000;07:8099ffffff7f0000;10:4045fef7ff7f0000;thread:p204a.204a;core:0;
-> $g#67
<- 0600000004000000400000000000000040000000000000004000000000000000d802000000000000d802000000000
-> $vKill;204a#34
```

1. **The target copy is stripped**, as on a real device where flash is precious. The host keeps `target.debug` with full debug information. They are the same code: same build, same build ID (DBG 04). A host binary from a different build gives wrong lines and wrong variables without any warning from gdb.
2. **`gdbserver` started the program stopped at its first instruction** (in the dynamic loader, `_start`) and waited. On a device it is usually `gdbserver :2345 /usr/bin/app` or `gdbserver --attach :2345 PID`.
3. **`target remote`** connected; `continue` ran to the crash. The divisor was 0 because the config line had a typo (`divisorr`), and `parse` reported it but the caller carried on.
4. **Shared libraries** were found under `set sysroot /`, the host's own root, which works only because host and target are the same machine here. On a real device the host needs a copy of the target's libraries: the sysroot.

### 2.1 What goes over the wire

The protocol is ASCII packets `$data#checksum`. The second session shows one packet of each kind:

| Packet | Meaning |
|---|---|
| `qSupported` | Feature negotiation: software and hardware breakpoints, fork events, packet size |
| `QStartNoAckMode` | Stop acknowledging each packet with `+` (reliable transports such as TCP) |
| `qXfer:features:read:target.xml` | The target describes its registers: this is how one gdb supports many CPUs |
| `?` | Why is the target stopped? |
| `m ADDR,LEN` | Read memory; `M` writes |
| `Z0,ADDR,KIND` | Insert a software breakpoint; `Z1` hardware, `Z2` to `Z4` watchpoints |
| `vCont;c` | Continue (or `s` to step) |
| `T05...` | Stop reply: signal 5 (`SIGTRAP`), with some registers and the thread |
| `g` | Read all registers, as one hex string |
| `vKill` | Kill the process |

Knowing the protocol pays off when a vendor stub misbehaves: `set debug remote 1` shows whether gdb asked for the right thing and what came back. It is also why a slow serial link makes `bt` slow: every frame is several `m` packets.

---

## 3. Another architecture: `gdb-multiarch`, a sysroot and QEMU

#!/bin/bash
# cross.sh: the same program built for AArch64, run under QEMU user mode with its gdb stub, debugged with gdb-multiarch
aarch64-linux-gnu-gcc -g -O1 -o target.arm64 target.c
file target.arm64 | cut -d, -f1-2
echo "--- run it: qemu-aarch64 with the AArch64 sysroot (-L), stopped until gdb connects (-g)"
qemu-aarch64 -L /usr/aarch64-linux-gnu -g 1234 ./target.arm64 "rate=1000 divisorr=4" > /tmp/q.out 2>&1 &
sleep 0.5
gdb-multiarch -q -batch -ex 'set sysroot /usr/aarch64-linux-gnu' -ex 'file target.arm64' -ex 'target remote :1234' \
    -ex 'break per_slot' -ex continue -ex 'info registers x0 pc' -ex 'x/3i $pc' -ex 'print *c' -ex continue 2>&1 \
    | grep -vE '^$|Reading|libthread_db|warning: (Unable|Could not|BFD)|^For more|^Download'
wait; cat /tmp/q.out

```text
target.arm64: ELF 64-bit LSB pie executable, ARM aarch64
--- run it: qemu-aarch64 with the AArch64 sysroot (-L), stopped until gdb connects (-g)
0x000040000082aa00 in ?? () from /usr/aarch64-linux-gnu/lib/ld-linux-aarch64.so.1
Breakpoint 1 at 0x7fa6eb540918: file target.c, line 9.
Breakpoint 1, per_slot (c=c@entry=0x4000007fb7f0) at target.c:9
9       __attribute__((noinline)) static int per_slot(const struct config *c) { return c->rate / c->divisor; }
x0             0x4000007fb7f0      70368752547824
pc             0x7fa6eb540918      0x7fa6eb540918 <per_slot>
=> 0x7fa6eb540918 <per_slot>:   ldr     w1, [x0]
   0x7fa6eb54091c <per_slot+4>: ldr     w0, [x0, #4]
   0x7fa6eb540920 <per_slot+8>: sdiv    w0, w1, w0
$1 = {rate = 1000, divisor = 0}
[Inferior 1 (process 8729) exited normally]
bad config
per slot: 0
```

- **`qemu-aarch64`** runs an AArch64 Linux binary on an x86-64 host by translating its instructions; `-L` points it at the AArch64 libraries; `-g 1234` starts a gdb stub and waits.
- **`gdb-multiarch`** (or a cross `aarch64-linux-gnu-gdb`) understands AArch64 registers and instructions. Plain x86-64 gdb would not.
- **`set sysroot`** tells gdb where the target's shared libraries are on the host, so it can read their symbols. Without it gdb tries the host's own x86-64 libraries and the backtrace through libc is wrong.
- **The same bug behaved differently.** On x86-64 the division by zero raised `SIGFPE`. On AArch64, `sdiv` by zero returns 0 by definition, so the program printed `per slot: 0` and exited normally. A bug that crashes on the development machine can be silent on the device, and the reverse: test on the target architecture.

---

## 4. Bare metal: a Cortex-M HardFault

### 4.1 The program

A microcontroller has no operating system to print "Segmentation fault". A bad access raises a fault exception; if its specific handler (MemManage, BusFault, UsageFault) is not enabled, the fault escalates to **HardFault**. On exception entry the hardware pushes eight registers on the active stack:

```mermaid
flowchart TB
    subgraph Stack["Stack after exception entry (lowest address first)"]
        R0["SP+0x00: r0"] --> R1["SP+0x04: r1"] --> R2["SP+0x08: r2"] --> R3["SP+0x0C: r3"]
        R3 --> R12["SP+0x10: r12"] --> LR["SP+0x14: lr (return address of the interrupted function)"]
        LR --> PC["SP+0x18: pc (the faulting instruction, for precise faults)"] --> PSR["SP+0x1C: xPSR"]
    end
    EXC["lr in the handler = EXC_RETURN<br/>bit 2: 0 = MSP was in use, 1 = PSP"] --> Stack
```

`fault.c` is a complete bare-metal program for an emulated Cortex-M3 board (QEMU's `mps2-an385`): vector table, startup code that copies `.data` and clears `.bss`, two ways to fault, and a HardFault handler that passes the stacked frame to C.

/* link.ld: code at 0x0 (where the MPS2 AN385 board's memory starts), data and stack in SRAM at 0x20000000 */
MEMORY { FLASH (rx) : ORIGIN = 0x00000000, LENGTH = 256K
         RAM (rwx)  : ORIGIN = 0x20000000, LENGTH = 64K }
SECTIONS {
  .text : { KEEP(*(.vectors)) *(.text*) *(.rodata*) } > FLASH
  .data : { _sdata = .; *(.data*) _edata = .; } > RAM AT > FLASH
  _sidata = LOADADDR(.data);
  .bss  : { _sbss = .; *(.bss*) *(COMMON) _ebss = .; } > RAM
  _stack_top = ORIGIN(RAM) + LENGTH(RAM);
}

/* fault.c: bare-metal Cortex-M3 program that faults, and a HardFault handler that hands the stacked frame to C */
#include <stdint.h>
#define SCB_CFSR  (*(volatile uint32_t *)0xE000ED28)   /* configurable fault status: MemManage, BusFault, UsageFault */
#define SCB_HFSR  (*(volatile uint32_t *)0xE000ED2C)   /* HardFault status: FORCED = escalated from another fault */
#define SCB_BFAR  (*(volatile uint32_t *)0xE000ED38)   /* bus fault address, valid if CFSR.BFARVALID */
struct frame { uint32_t r0, r1, r2, r3, r12, lr, pc, xpsr; };   /* pushed by hardware on exception entry */
volatile int mode = 1;                                            /* 1: bad load, 2: bad function pointer */
volatile uint32_t cfsr, hfsr, bfar;
extern uint32_t _stack_top, _sidata, _sdata, _edata, _sbss, _ebss;
void reset_handler(void);
void hardfault_handler(void);
__attribute__((section(".vectors"), used)) static const void *vectors[] = {
    &_stack_top, reset_handler, 0, hardfault_handler,          /* initial SP, reset, NMI, HardFault */
};
__attribute__((noinline)) void hardfault_c(struct frame *f) {
    cfsr = SCB_CFSR; hfsr = SCB_HFSR; bfar = SCB_BFAR;
    (void)f;
    for (;;) ;                                                    /* a debugger attaches here */
}
__attribute__((naked)) void hardfault_handler(void) {
    __asm volatile("tst lr, #4\n ite eq\n mrseq r0, msp\n mrsne r0, psp\n b hardfault_c\n");   /* which stack? */
}
__attribute__((noinline)) uint32_t read_sensor(volatile uint32_t *reg) { return *reg; }
__attribute__((noinline)) void call(void (*fn)(void)) { fn(); }
__attribute__((aligned(4))) static void tick(void) { }   /* aligned: see the QEMU note in the text */
void reset_handler(void) {
    for (uint32_t *s = &_sidata, *d = &_sdata; d < &_edata; ) *d++ = *s++;   /* startup: copy .data */
    for (uint32_t *d = &_sbss; d < &_ebss; ) *d++ = 0;                          /* and zero .bss */
    if (mode == 1) read_sensor((volatile uint32_t *)0x60000000);                 /* nothing is mapped there */
    else call((void (*)(void))((uint32_t)tick & ~1u));                           /* Thumb bit cleared */
    for (;;) ;
}

The handler is `naked` so the compiler adds no prologue that would move the stack pointer; it tests bit 2 of `lr` (`EXC_RETURN`) to pick the stack that was in use, then branches to `hardfault_c` with that pointer in `r0`.

### 4.2 Catching it

# hardfault.gdb: run with  gdb-multiarch -ex 'set $mode = 1' -x hardfault.gdb fault.elf
target remote :1234
tbreak fault.c:29
continue
set var mode = $mode
break hardfault_c
continue
echo --- the frame the hardware pushed on exception entry\n
print/x *f
echo --- CFSR, HFSR, BFAR\n
x/wx 0xE000ED28
x/wx 0xE000ED2C
x/wx 0xE000ED38
echo --- the faulting instruction, and the stack as gdb unwinds it\n
x/i f->pc
bt

#!/bin/bash
# hardfault.sh: run fault.elf on an emulated Cortex-M3 board, stopped (-S) with a gdb stub (-s, port 1234); fault it twice
arm-none-eabi-gcc -mcpu=cortex-m3 -mthumb -g -O1 -nostdlib -ffreestanding -T link.ld -o fault.elf fault.c
for m in 1 2; do
  echo "=== mode $m: $([ $m = 1 ] && echo 'load from an unmapped address' || echo 'call through a pointer with the Thumb bit clear')"
  qemu-system-arm -M mps2-an385 -nographic -kernel fault.elf -S -s > /dev/null 2>&1 &
  sleep 0.5
  timeout 30 gdb-multiarch -q -batch -ex "set \$mode = $m" -x hardfault.gdb fault.elf 2>&1 | grep -vE '^$|^Temporary breakpoint|^Breakpoint [0-9] at|detached|^reset_handler \(\) at|^2[0-9]\s|^3[0-9]\s'
  kill %1 2>/dev/null; wait 2>/dev/null
done
true

```text
=== mode 1: load from an unmapped address
Breakpoint 2, hardfault_c (f=0x2000ffd8) at fault.c:16
16          cfsr = SCB_CFSR; hfsr = SCB_HFSR; bfar = SCB_BFAR;
--- the frame the hardware pushed on exception entry
$1 = {r0 = 0x60000000, r1 = 0x0, r2 = 0x20000010, r3 = 0x1, r12 = 0x0, lr = 0xaf, pc = 0x44, xpsr = 0x61000000}
--- CFSR, HFSR, BFAR
0xe000ed28:     0x00008200
0xe000ed2c:     0x40000000
0xe000ed38:     0x60000000
--- the faulting instruction, and the stack as gdb unwinds it
   0x44 <read_sensor>:  ldr     r0, [r0, #0]
#0  hardfault_c (f=0x2000ffd8) at fault.c:16
#1  <signal handler called>
#2  read_sensor (reg=reg@entry=0x60000000) at fault.c:23
#3  0x000000ae in reset_handler () at fault.c:29
#4  <signal handler called>
=== mode 2: call through a pointer with the Thumb bit clear
Breakpoint 2, hardfault_c (f=0x2000ffd0) at fault.c:16
16          cfsr = SCB_CFSR; hfsr = SCB_HFSR; bfar = SCB_BFAR;
--- the frame the hardware pushed on exception entry
$1 = {r0 = 0x24, r1 = 0x0, r2 = 0x20000010, r3 = 0x2, r12 = 0x0, lr = 0x4d, pc = 0x24, xpsr = 0x20000000}
--- CFSR, HFSR, BFAR
0xe000ed28:     0x00020000
0xe000ed2c:     0x40000000
0xe000ed38:     0x00000000
--- the faulting instruction, and the stack as gdb unwinds it
   0x24 <tick>: bx      lr
#0  hardfault_c (f=0x2000ffd0) at fault.c:16
#1  <signal handler called>
#2  tick () at fault.c:25
#3  0x0000004c in call (fn=fn@entry=0x24 <tick>) at fault.c:24
#4  0x000000a4 in reset_handler () at fault.c:30
#5  <signal handler called>
```

**Mode 1, a load from an unmapped address:**

- The frame's `pc` is `0x44`, `read_sensor`'s `ldr r0, [r0]`, and `r0` is `0x60000000`: the instruction and the address it used.
- **CFSR** = `0x00008200`: the BusFault byte (bits 8 to 15) holds `PRECISERR` (bit 9: the stacked `pc` is the faulting instruction) and `BFARVALID` (bit 15).
- **BFAR** = `0x60000000`: the address that faulted.
- **HFSR** = `0x40000000`: `FORCED`, a BusFault escalated because its handler was not enabled.
- The stacked `lr` (`0xaf`) is the return address into `reset_handler`, so even without debug information the caller is known.

**Mode 2, a call through a function pointer with bit 0 clear:**

- Cortex-M executes only Thumb code; bit 0 of a branch target must be 1. The indirect call to an address with bit 0 clear switched the core out of Thumb state, so the stacked `xPSR` has bit 24 (T) clear: `0x20000000`.
- The stacked `pc` is `tick`'s address, `0x24`: the fault happened on arriving there, not in the caller.
- **CFSR** = `0x00020000`: `INVSTATE` (bit 17 in the UsageFault half-word), "invalid state", escalated (`FORCED`) for the same reason as before.

gdb's backtrace crossed the exception (`<signal handler called>`) because it understands `EXC_RETURN` values; vendor IDEs show the same as a "fault analyzer". When there is no debugger attached, the handler is where production firmware records these values (frame, CFSR, HFSR, BFAR, MMFAR) into memory that survives reset, and reports them on the next boot: the embedded equivalent of a core dump.

| CFSR bits | Name | Meaning |
|---|---|---|
| 0 to 7 | MMFSR | MemManage (MPU violation): `IACCVIOL`, `DACCVIOL`, `MMARVALID` (address in MMFAR) |
| 8 to 15 | BFSR | BusFault: `IBUSERR`, `PRECISERR`, `IMPRECISERR` (write buffered: `pc` is later than the cause), `BFARVALID` |
| 16 to 31 | UFSR | UsageFault: `UNDEFINSTR`, `INVSTATE`, `INVPC`, `NOCP`, `UNALIGNED`, `DIVBYZERO` |

`IMPRECISERR` deserves a note: a buffered write that fails is reported some instructions later, so the stacked `pc` is not the culprit. Disabling write buffering (`ACTLR.DISDEFWBUF` on a Cortex-M3/M4) makes it precise while debugging.

### 4.3 The same session on a real board

On hardware, a probe (ST-LINK, J-Link, CMSIS-DAP) connects to the chip's debug port, usually **SWD** (two wires: clock and data) or JTAG, and a server on the host turns RSP into probe commands:

```text
openocd -f interface/stlink.cfg -f target/stm32f4x.cfg     # listens for gdb on :3333, telnet on :4444
arm-none-eabi-gdb fault.elf
(gdb) target extended-remote :3333
(gdb) monitor reset halt                                     # commands for OpenOCD itself
(gdb) load                                                   # write the ELF into flash
(gdb) break hardfault_c
(gdb) continue
```

Everything after the connection is section 4.2 unchanged. Differences from QEMU worth knowing:

- **Breakpoints in flash are hardware breakpoints**: the core has a handful (the FPB unit: 6 on a typical Cortex-M3/M4); gdb converts `break` into `Z1` when told the region is flash (`mem` regions or the target's memory map). Run out and `break` fails.
- **Watchpoints** come from the DWT unit (4 on a typical M3/M4).
- **Stopping the core stops only the core**: timers, DMA and peripherals keep running unless the debug freeze bits are set, so stepping through a UART driver can lose bytes.
- **Low-power modes** can drop the debug connection; connect under reset (`reset_config connect_assert_srst`).
- **Semihosting** (`monitor arm semihosting enable`) lets firmware print through the debugger, slowly; SWO/ITM trace is the fast alternative.

---

## 5. The kernel under QEMU

### 5.1 A kernel built for debugging

#!/bin/bash
# mkkernel.sh: a small x86-64 kernel for debugging in QEMU: tinyconfig plus what a shell, a module and gdb need
# run inside a kernel source tree; about 3 minutes on 2 CPUs
make tinyconfig
./scripts/config -e 64BIT -e PRINTK -e PRINTK_TIME -e TTY -e SERIAL_8250 -e SERIAL_8250_CONSOLE \
  -e BLK_DEV_INITRD -e RD_GZIP -e BINFMT_ELF -e BINFMT_SCRIPT -e PROC_FS -e SYSFS -e DEVTMPFS -e DEVTMPFS_MOUNT \
  -e FUTEX -e EPOLL -e SIGNALFD -e TIMERFD -e EVENTFD -e SHMEM -e AIO -e FILE_LOCKING -e MULTIUSER -e POSIX_TIMERS \
  -e BUG -e ELF_CORE -e PCI -e ACPI -e MODULES -e MODULE_UNLOAD -e MAGIC_SYSRQ \
  -e DEBUG_KERNEL -e DEBUG_INFO -e DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -e GDB_SCRIPTS -e KALLSYMS -e KALLSYMS_ALL \
  -e FRAME_POINTER -d RANDOMIZE_BASE -e KGDB -e KGDB_SERIAL_CONSOLE
make olddefconfig
make -j"$(nproc)" bzImage modules scripts_gdb      # scripts_gdb makes vmlinux-gdb.py and the lx- commands

The options that matter for debugging:

| Option | Why |
|---|---|
| `DEBUG_INFO` (DWARF) | Types, lines and variables in `vmlinux`; `bzImage` has none of it |
| `GDB_SCRIPTS` and `make scripts_gdb` | The `lx-*` commands and `$lx_*` functions, in `vmlinux-gdb.py` |
| `FRAME_POINTER` | Reliable backtraces |
| `RANDOMIZE_BASE` off, or `nokaslr` on the command line | `vmlinux`'s addresses match the running kernel |
| `KALLSYMS_ALL` | Symbol names for data too, used by the helpers and in oops messages |
| `KGDB`, `KGDB_SERIAL_CONSOLE` | For section 6 |

The user space is one shell script run as `init` from an initramfs with a static busybox, and a module:

#!/bin/sh
# init: the whole user space of the test VM: mount, report, load the module, run uname, power off
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
echo "init: up, kernel $(uname -r)"
insmod /hello.ko
uname -n
echo "init: done"
poweroff -f

// hello.c: a tiny module with a function worth breaking in
#include <linux/module.h>
#include <linux/init.h>
static int slots = 4;
module_param(slots, int, 0444);
static noinline int hello_per_slot(int total) { return total / slots; }
static int __init hello_init(void)
{
        pr_info("hello: per slot %d\n", hello_per_slot(1000));
        return 0;
}
static void __exit hello_exit(void) { }
module_init(hello_init);
module_exit(hello_exit);
MODULE_LICENSE("GPL");

#!/bin/bash
# mkinitramfs.sh: build the module against the kernel tree, then pack init, a static busybox and hello.ko
K=${K:-/home/claude/kbuild/linux-source-6.8.0}
make -s -C $K M=$PWD/mod modules
rm -rf rootfs && mkdir -p rootfs/{bin,proc,sys,dev}
cp /usr/bin/busybox rootfs/bin/                       # Ubuntu's busybox is statically linked
for a in sh mount echo uname insmod poweroff cat; do ln -sf busybox rootfs/bin/$a; done
cp init rootfs/init && chmod +x rootfs/init && cp mod/hello.ko rootfs/
(cd rootfs && find . | cpio -o -H newc 2>/dev/null | gzip > ../initramfs.gz)
ls -l initramfs.gz | awk '{print "initramfs.gz", $5, "bytes"}'
ls -l $K/vmlinux $K/arch/x86/boot/bzImage | awk '{n=$9; sub(/.*linux-source-6.8.0\//, "", n); print n, $5, "bytes"}'
echo "--- boot it once, without a debugger"
timeout 60 qemu-system-x86_64 -m 256 -nographic -no-reboot -kernel $K/arch/x86/boot/bzImage -initrd initramfs.gz \
    -append "console=ttyS0 nokaslr panic=-1 quiet" 2>&1 | grep -aoE 'init: .*|reboot: Power down'

```text
initramfs.gz 1131517 bytes
arch/x86/boot/bzImage 1598464 bytes
vmlinux 59370808 bytes
--- boot it once, without a debugger
init: up, kernel 6.8.12
init: done
reboot: Power down
```

`vmlinux` is 59 MB, almost all debug information; the bootable `bzImage` is 1.6 MB. That ratio is why the debug file stays on the host.

### 5.2 Debugging it

# kernel.gdb: QEMU's gdb stub stops the virtual CPU; gdb reads vmlinux and the kernel's own gdb scripts
set pagination off
target remote :1234
break do_init_module
continue
echo --- a module is being loaded: let the helpers find its symbols\n
lx-symbols mod
break hello_per_slot
continue
echo --- inside the module\n
bt 5
print slots
print $lx_current().comm
print $lx_current().pid
echo --- the kernel's view, through the lx- helpers\n
lx-lsmod
pipe lx-ps | head -4
pipe lx-ps | tail -2
echo --- run on until init powers the machine off, then read the kernel log from memory\n
break kernel_power_off
continue
pipe lx-dmesg | grep -E 'hello|Linux version' | cut -c1-90
kill

#!/bin/bash
# kernel.sh: boot the kernel in QEMU, stopped at the first instruction (-S) with a gdb stub on :1234 (-s), and debug it
K=${K:-/home/claude/kbuild/linux-source-6.8.0}
qemu-system-x86_64 -m 256 -nographic -no-reboot -s -S -kernel $K/arch/x86/boot/bzImage -initrd initramfs.gz \
    -append "console=ttyS0 nokaslr panic=-1" > /tmp/console.log 2>&1 &
sleep 1
timeout 120 gdb -q -batch -iex "add-auto-load-safe-path $K" -x kernel.gdb $K/vmlinux 2>&1 \
  | grep -vE '^$|^\[Inferior|^warning: (Could not|Unable)'
wait 2>/dev/null; true

```text
0x000000000000fff0 in ?? ()
Breakpoint 1 at 0xffffffff81067c1f: file ./include/linux/slab.h, line 600.
Breakpoint 1, do_init_module (mod=mod@entry=0xffffffffa0002040) at ./include/linux/slab.h:600
600                     return kmalloc_trace(
--- a module is being loaded: let the helpers find its symbols
loading vmlinux
scanning for modules in /home/claude/dbg09/prog/kernel/mod
scanning for modules in /home/claude/dbg09/prog/kernel
loading @0xffffffffa0000000: /home/claude/dbg09/prog/kernel/mod/hello.ko
Breakpoint 2 at 0xffffffffa0000000: file /home/claude/dbg09/prog/kernel/mod/hello.c, line 6.
Breakpoint 2, hello_per_slot (total=1000) at /home/claude/dbg09/prog/kernel/mod/hello.c:6
6       static noinline int hello_per_slot(int total) { return total / slots; }
--- inside the module
#0  hello_per_slot (total=1000) at /home/claude/dbg09/prog/kernel/mod/hello.c:6
#1  0xffffffffa0006009 in ?? ()
#2  0xffffffff810007f8 in do_one_initcall (fn=0xffffffffa0006000) at init/main.c:1220
#3  0xffffffff81067c7a in do_init_module (mod=0xffffffffa0002040, mod@entry=0xffffffffffffffe8) at kernel/module/main.c:2560
#4  0xffffffff81069460 in load_module (info=info@entry=0xffffc9000009fe38, uargs=0x0 <hello_exit>, uargs@entry=0xb2a4f10 "", flags=flags@entry=0) at kernel/module/main.c:3011
$1 = 4
$2 = "insmod\000\000\000\000\000\000\000\000\000"
$3 = 22
--- the kernel's view, through the lx- helpers
Address            Module                  Size  Used by
0xffffffffa0000000 hello                  12288  1
      TASK          PID    COMM
0xffffffff8161e580   0   swapper
0xffff888000176000   1   init
0xffff888000176a80   2   kthreadd
0xffff8880002b2a80  17   kworker/u2:2
0xffff8880006e8000  22   insmod
--- run on until init powers the machine off, then read the kernel log from memory
Breakpoint 3 at 0xffffffff810513e9: file kernel/reboot.c, line 695.
Breakpoint 3, kernel_power_off () at kernel/reboot.c:695
695     {
[    0.000000] Linux version 6.8.12 (root@vm) (gcc (Ubuntu 13.3.0-6ubuntu2~24.04.1) 13.3.0
[    0.730075] hello: loading out-of-tree module taints kernel.
[    0.736162] hello: per slot 250
Kill the program being debugged? (y or n) [answered Y; input not from terminal]
```

- **`-S -s`** started the virtual CPU halted at its reset vector (`0xfff0`, in the BIOS) with a gdb stub on port 1234. QEMU's stub sits outside the guest: stopping it stops the whole machine, nothing in the guest notices, and breakpoints work anywhere, including early boot and interrupt handlers.
- **`-iex add-auto-load-safe-path`** let gdb load the kernel's `vmlinux-gdb.py`; without it the `lx-*` commands do not exist and gdb only prints a warning.
- **`break do_init_module`** stopped while `insmod` loaded the module. **`lx-symbols mod`** found `hello.ko` and loaded its symbols at the address the kernel gave it (`0xffffffffa0000000`), so a breakpoint on `hello_per_slot` worked.
- **Frame #1 is `??`**: `hello_init` is in the module's `.init.text`, loaded separately and freed after initialisation; `lx-symbols` loaded only the main sections here. The frames below it are core kernel code from `vmlinux`.
- **`$lx_current()`** is the task running on this CPU: `insmod`, PID 22. **`lx-lsmod`**, **`lx-ps`** and **`lx-dmesg`** read the kernel's own data structures: the module list, the task list and the log buffer, from memory. `lx-dmesg` works even when the kernel can no longer print, which makes it the first command on a hung kernel.

Other helpers worth knowing: `lx-cmdline`, `lx-version`, `lx-mounts`, `lx-iomem`, `lx-fdtdump` (device tree), `$lx_per_cpu(var, cpu)`, `$container_of(ptr, "type", "member")` and `lx-list-check`. `apropos lx` lists them for the kernel version in use.

---

## 6. kgdb: the debugger inside the kernel

QEMU's stub works because a hypervisor sits under the kernel. On real hardware without a probe, the kernel can host the stub itself: **kgdb**. Its I/O goes over a serial port (`kgdboc`, "kgdb over console") or, with patches or drivers, other transports.

# kgdb.gdb: talk to the kernel's own debugger stub (kgdb) over the second serial port, not to QEMU
set pagination off
target remote :1235
echo --- where kgdbwait stopped the kernel\n
bt 4
echo --- kgdb shows kernel threads and CPUs as gdb threads\n
pipe info threads | head -5
break kernel_power_off
continue
bt 3
detach

#!/bin/bash
# kgdb.sh: boot with kgdb on ttyS1 (QEMU's second serial port, exposed as TCP :1235) and wait for gdb at boot
K=${K:-/home/claude/kbuild/linux-source-6.8.0}
qemu-system-x86_64 -m 256 -display none -no-reboot -kernel $K/arch/x86/boot/bzImage -initrd initramfs.gz \
    -serial file:/tmp/kgdb-console.log -serial tcp::1235,server,nowait \
    -append "console=ttyS0 nokaslr panic=-1 kgdboc=ttyS1,115200 kgdbwait" 2> /dev/null &
Q=$!; sleep 3
timeout 120 gdb -q -batch -iex "add-auto-load-safe-path $K" -x kgdb.gdb $K/vmlinux 2>&1 | grep -vE '^$|^\[Inferior|warning: (Could not|Unable)'
sleep 2; echo "--- the console log around the kgdb stop"
grep -E 'KGDB' /tmp/kgdb-console.log | cut -c1-90
kill $Q 2>/dev/null; wait $Q 2>/dev/null; true

```text
kgdb_breakpoint () at kernel/debug/debug_core.c:1222
1222            wmb(); /* Sync point after breakpoint */
--- where kgdbwait stopped the kernel
#0  kgdb_breakpoint () at kernel/debug/debug_core.c:1222
#1  0xffffffff8107b519 in kgdb_initial_breakpoint () at kernel/debug/debug_core.c:1023
#2  0xffffffff8107c010 in kgdb_register_io_module (new_dbg_io_ops=new_dbg_io_ops@entry=0xffffffff816d50a0 <kgdboc_io_ops>) at kernel/debug/debug_core.c:1160
#3  0xffffffff811a07b5 in configure_kgdboc () at drivers/tty/serial/kgdboc.c:254
--- kgdb shows kernel threads and CPUs as gdb threads
  Id   Target Id                      Frame
  1    Thread 4294967294 (shadowCPU0) kgdb_breakpoint () at kernel/debug/debug_core.c:1222
* 2    Thread 1 (swapper)             kgdb_breakpoint () at kernel/debug/debug_core.c:1222
  3    Thread 2 (kthreadd)            0x0000000000000000 in ?? ()
  4    Thread 3 (pool_workqueue_)     0x0000000000000000 in ?? ()
Breakpoint 1 at 0xffffffff810513e9: file kernel/reboot.c, line 695.
[New Thread 25]
[New Thread 23]
[Switching to Thread 25]
Thread 19 hit Breakpoint 1, kernel_power_off () at kernel/reboot.c:695
695     {
#0  kernel_power_off () at kernel/reboot.c:695
#1  0xffffffff81051569 in __do_sys_reboot (magic1=-18751827, magic2=672274793, cmd=1126301404, arg=0x0) at kernel/reboot.c:772
#2  0xffffffff811f5f04 in do_syscall_x64 (nr=<optimized out>, regs=0xffffc9000009ff58) at arch/x86/entry/common.c:47
--- the console log around the kgdb stop
[    0.467291] KGDB: Registered I/O driver kgdboc
[    0.469749] KGDB: Waiting for connection from remote gdb...
[    7.701379] KGDB: BP remove failed: ffffffff810513e9
```

- **`kgdboc=ttyS1,115200 kgdbwait`** registered kgdb on the second serial port and stopped the kernel as soon as it could, in `kgdb_breakpoint`, called from the code that registers the I/O driver. gdb connected to the serial port (exposed by QEMU as TCP port 1235).
- **Threads are tasks.** kgdb presents each kernel task as a gdb thread, plus a "shadow" thread per CPU. Tasks that are not running show no frame until selected.
- **The breakpoint worked, and removing it failed.** This kernel has `STRICT_KERNEL_RWX`, which maps kernel text read-only. kgdb could insert the breakpoint, but on `detach` the console logged `BP remove failed`: the kgdb documentation recommends turning `STRICT_KERNEL_RWX` off for exactly this reason, or using hardware breakpoints (`hbreak`).
- **Getting in later**: without `kgdbwait`, break into a running kernel with SysRq-G (`echo g > /proc/sysrq-trigger` on the target, or a break on the serial line), or let an oops or panic enter kgdb.

The costs: kgdb needs a serial line that is not also the busy console (or a splitter such as `agent-proxy`), stopping the kernel stops all CPUs and every device timeout keeps running, and the stub itself is kernel code, so a badly broken kernel may not reach it. **kdb**, built with `KGDB_KDB`, is a simpler front end on the console itself (`ps`, `bt`, `dmesg`, `lsmod`) for machines without a second computer.

| | QEMU stub | kgdb | JTAG/SWD probe |
|---|---|---|---|
| Where the stub lives | Hypervisor | Target kernel | Hardware debug unit |
| Early boot, bootloader | Yes, from reset | No: only after kgdb initialises | Yes, from reset |
| Real hardware and drivers | No (emulated devices) | Yes | Yes |
| Needs | `-s -S` | A serial line, `KGDB` options | A probe and the chip's debug port |
| Breakpoints | Anywhere | Software (text must be writable) or `hbreak` | Hardware breakpoints, limited number |
| A dead kernel | Still inspectable | Often unreachable | Still inspectable |

---

## 7. Where this hands over

This tutorial stops at "stop the target and look". Kernel failures that already happened are the subject of K 08:

- **oops and panic messages**: decoding `RIP: ... function+0x1a/0x80`, the call trace and registers, with `scripts/decode_stacktrace.sh` and `addr2line` on `vmlinux` (the kernel version of DBG 04);
- **kdump and `crash`**: capturing a dump of memory on panic and examining it later, the kernel's core file;
- **ftrace, KASAN, KCSAN, lockdep**: the kernel's tracer and its counterparts of ASan, TSan and lock-order checking (DBG 05 and DBG 06 for user space);
- **debugfs** and dynamic debug in drivers (DRV 04).

---

## 8. Common mistakes

- **Host symbols from a different build** than the target binary: lines and variables are wrong and gdb does not warn; compare build IDs.
- **No sysroot, or the wrong one**: backtraces through the target's libc are garbage; gdb reads the host's libraries.
- **Plain gdb for another architecture** instead of `gdb-multiarch` or a cross gdb.
- **Assuming a crash on x86 means a crash on the device**: AArch64 divides by zero silently.
- **A HardFault handler written in C with a prologue**, which moves the stack pointer before you read the frame; use a `naked` handler or read `MSP`/`PSP` in assembly.
- **Reading CFSR after clearing it**, or after a second fault overwrote it; record the registers first, then clear them (they are write-one-to-clear).
- **Trusting the stacked `pc` for an imprecise bus fault.**
- **Software breakpoints in flash**: they need hardware breakpoints, which are few.
- **Forgetting `nokaslr`**, or debugging a kernel without `vmlinux`: gdb's addresses do not match.
- **Expecting module symbols without `lx-symbols`.**
- **kgdb on the only console**, or with read-only kernel text and software breakpoints.

---

## 9. Interview questions

**Q1. How does remote debugging work?**
A stub on or next to the target controls execution and memory; gdb on the host, with the symbols, talks to it with the remote serial protocol over TCP or serial. `gdbserver`, QEMU, kgdb and OpenOCD are all such stubs.

**Q2. Why keep debug symbols on the host?**
The target is short of space and should ship stripped binaries; symbols are large (the lab's `vmlinux` was 59 MB against a 1.6 MB `bzImage`). The host copy must come from exactly the same build: check build IDs.

**Q3. What is a sysroot, and when do you need it?**
A copy of the target's root file system (at least its libraries) on the host; gdb reads shared-library symbols from it. Needed whenever host and target differ in libraries or architecture (`set sysroot`).

**Q4. What does the remote protocol carry?**
ASCII packets `$data#checksum`: feature negotiation (`qSupported`), register description (`target.xml`), memory reads and writes (`m`, `M`), registers (`g`, `G`), breakpoints and watchpoints (`Z0` to `Z4`), resume (`vCont`) and stop replies (`T05`). `set debug remote 1` shows them.

**Q5. How do you debug a program for ARM on an x86 laptop without a board?**
Cross-compile, run it under `qemu-aarch64 -L SYSROOT -g PORT`, connect with `gdb-multiarch`, `set sysroot`. Behaviour can still differ from hardware (timing, peripherals), and even the instruction set differs from x86: division by zero returned 0.

**Q6. A Cortex-M stops in HardFault. What do you do?**
Find which stack was active from `EXC_RETURN` bit 2, read the eight stacked registers (stacked `pc` and `lr`), read CFSR, HFSR, BFAR and MMFAR, decode: `FORCED` means escalation; `PRECISERR` with `BFARVALID` gives the exact address; `INVSTATE` points at a bad function pointer; `IMPRECISERR` means the `pc` is late.

**Q7. What does `HFSR.FORCED` mean?**
A configurable fault (MemManage, BusFault or UsageFault) was escalated to HardFault because its handler was disabled or could not run at the current priority; the real cause is in CFSR.

**Q8. Why would the stacked `pc` not point at the bug?**
Imprecise bus faults (buffered writes) are reported later; a corrupted stack can also produce a garbage frame. Disable write buffering while debugging, and check the stack pointer is sane.

**Q9. What is the difference between JTAG and SWD?**
Both are debug transports to the chip's debug unit; JTAG uses four or five signals and can chain devices, SWD uses two (clock and data) and is the usual choice on Cortex-M; SWO adds a trace output.

**Q10. Why are breakpoints limited on a microcontroller?**
Code runs from flash, which the debugger cannot patch per breakpoint, so it uses the core's hardware comparators (FPB), a handful per core; watchpoints use the DWT unit, also few.

**Q11. How do you debug the Linux kernel with gdb?**
Build with debug information and `GDB_SCRIPTS`, boot under QEMU with `-s -S` (and `nokaslr`), `gdb vmlinux`, `target remote :1234`; use the `lx-*` helpers. On hardware use kgdb over serial or a JTAG probe.

**Q12. How do you set a breakpoint in a module?**
Load its symbols at the address the kernel gave it: `lx-symbols` (also automatic on later module loads) or `add-symbol-file mod.ko ADDR` with the section addresses from `/sys/module/NAME/sections/`; then break as usual. Init code is freed after loading.

**Q13. What do `lx-dmesg`, `lx-ps` and `lx-lsmod` do, and why are they useful?**
They read the kernel's log buffer, task list and module list from memory through Python scripts, so they work while the kernel is stopped or too broken to print.

**Q14. What is kgdb, and what are its limits?**
A gdb stub inside the kernel, usually over a serial port (`kgdboc`); it can stop the kernel at boot (`kgdbwait`), on SysRq-G or on an oops. It needs a spare serial line, cannot debug before it initialises, and software breakpoints need writable kernel text (the lab's breakpoint could not be removed with `STRICT_KERNEL_RWX`).

**Q15. QEMU's stub, kgdb or JTAG: how do you choose?**
QEMU for anything that does not need the real hardware, from the first instruction, at no cost; kgdb for real hardware with a serial line, after boot; JTAG/SWD for bootloaders, early boot, firmware and dead systems on real hardware.

**Q16. Why does the kernel need `nokaslr` for debugging?**
With KASLR the kernel is loaded at a random offset, so the addresses in `vmlinux` do not match; either disable it or tell gdb the offset. User-space ASLR is the same problem (DBG 08).

**Q17. What does stopping a CPU in a debugger do to the rest of the system?**
Peripherals, DMA and timers keep running unless frozen by debug control bits; watchdogs fire; network peers time out. On a kernel, every device timeout keeps counting.

**Q18. How would you investigate a crash on a fleet of access points where you cannot attach a debugger?**
Make the crash leave evidence: user-space core dumps with build IDs sent to a server (DBG 04), kernel `pstore`/ramoops or kdump, firmware fault records in retained memory; symbolise on the host against the exact build.

**Q19. How do you debug before `main` or before the kernel decompresses?**
QEMU `-S` or a probe holding the CPU in reset, a hardware breakpoint at the reset vector or entry point, and `stepi`; symbols for early code may need `add-symbol-file` at physical addresses.

**Q20. How do you see the target's console and the debugger at the same time over one serial line?**
Use a second port for kgdb, or a proxy that splits the line into a console and a debugger connection (`agent-proxy`); on Cortex-M, use semihosting or SWO for output.

---

## 10. Scenarios and where to practise

All programs and scripts are in [`labs/remote_targets/`](labs/remote_targets/README.md). The kernel part needs a kernel source tree and about 3 minutes to build.

**S1. "The daemon on the access point crashes; the image has no gdb and no symbols."**
*Where to practise:* `target.c` with `remote.sh`.
*Approach:* `gdbserver` on the device (or a core file copied off); the exact unstripped build on the host, checked by build ID; the device's sysroot; reproduce and inspect; fix the caller that ignored `parse`'s error.

**S2. "It works on our x86 test servers and fails on the ARM gateway."**
*Where to practise:* `cross.sh`.
*Approach:* run the ARM build under `qemu-aarch64` with `gdb-multiarch`; look for architecture-dependent behaviour (division, alignment, memory ordering from DBG 06, `char` signedness); then test on hardware.

**S3. "The sensor board resets every few hours; the watchdog log says HardFault."**
*Where to practise:* `cm3/fault.c` with `hardfault.sh`.
*Approach:* a handler that records the frame and fault registers in retained RAM; decode CFSR, HFSR, BFAR; map `pc` and `lr` to source with `addr2line` on the ELF; check stack overflow and function pointers.

**S4. "A new driver hangs the kernel during probe."**
*Where to practise:* `kernel/` with `kernel.sh`.
*Approach:* reproduce under QEMU if the device can be emulated; `lx-symbols`, breakpoint in the probe function, step; `lx-dmesg` for the log; on hardware, kgdb or JTAG; then K 08's tools (lockdep, KASAN).

**S5. "Board bring-up: nothing on the serial console after the bootloader."**
*Where to practise:* QEMU `-S -s` from reset.
*Approach:* JTAG/SWD probe, halt, read `pc`; hardware breakpoint at the kernel entry; check the device tree and memory map; read the log buffer from memory (`lx-dmesg`) even if the console never came up.

**S6. "We need to debug a production kernel on a remote machine with only a serial console."**
*Where to practise:* `kgdb.sh`.
*Approach:* `kgdboc` on the serial port (shared through `agent-proxy`), enter with SysRq-G, hardware breakpoints, keep sessions short; prefer kdump for crashes.

**S7. "Breakpoints in our firmware stop working after the fourth."**
*Where to practise:* section 4.3.
*Approach:* hardware breakpoint limit in flash; delete unused ones; use watchpoints sparingly; for more, run the code from RAM while debugging or use the probe's flash breakpoint feature where offered.

---

## 11. Strong answers (outlines)

**S1.** (1) Stub or core; (2) exact symbols; (3) sysroot; (4) fix the error path.
**S2.** (1) Emulate with a stub; (2) architecture differences; (3) hardware test.
**S3.** (1) Record the frame; (2) decode the registers; (3) map to source; (4) stack and pointers.
**S4.** (1) Emulate; (2) module symbols; (3) log from memory; (4) hardware stubs; (5) kernel checkers.
**S5.** (1) Probe and halt; (2) entry breakpoint; (3) memory map; (4) log from memory.
**S6.** (1) kgdboc and a splitter; (2) SysRq-G; (3) hardware breakpoints; (4) kdump.
**S7.** (1) FPB limit; (2) prune; (3) RAM or probe features.

---

## 12. Cheat sheet

```text
GDBSERVER   target: gdbserver :2345 PROG ARGS | gdbserver --attach :2345 PID | gdbserver --multi :2345
            host:   gdb PROG.debug ; set sysroot TARGET_ROOT ; target remote HOST:2345 (extended-remote with --multi)
            set debug remote 1 ; monitor CMD (stub-specific)
CROSS       qemu-aarch64 -L /usr/aarch64-linux-gnu -g 1234 PROG ; gdb-multiarch PROG ; set sysroot /usr/aarch64-linux-gnu
CORTEX-M    stub: qemu-system-arm -M mps2-an385 -kernel F.elf -S -s | openocd ... (:3333) ; target extended-remote :3333
            monitor reset halt ; load ; hbreak ; frame: r0 r1 r2 r3 r12 lr pc xpsr at MSP/PSP (EXC_RETURN bit 2)
            CFSR 0xE000ED28 (MM[7:0] BF[15:8] UF[31:16]) ; HFSR 0xE000ED2C (FORCED bit 30) ; MMFAR 0xE000ED34 ; BFAR 0xE000ED38
            PRECISERR+BFARVALID = exact address ; IMPRECISERR = pc is late ; INVSTATE = Thumb bit 0 ; write 1 to clear
KERNEL      config: DEBUG_INFO GDB_SCRIPTS FRAME_POINTER KALLSYMS_ALL, RANDOMIZE_BASE off or nokaslr ; make scripts_gdb
            qemu-system-x86_64 -kernel bzImage -initrd I -append "console=ttyS0 nokaslr" -s -S
            gdb -iex 'add-auto-load-safe-path SRC' vmlinux ; target remote :1234
            lx-symbols [MODDIR] ; lx-dmesg ; lx-ps ; lx-lsmod ; lx-cmdline ; p $lx_current().comm ; apropos lx
KGDB        CONFIG_KGDB KGDB_SERIAL_CONSOLE ; kgdboc=ttyS1,115200 [kgdbwait] ; echo g > /proc/sysrq-trigger
            gdb vmlinux ; target remote /dev/ttyUSB0 (set serial baud 115200) ; hbreak with read-only text
```

| Target | Stub | Host command |
|---|---|---|
| Linux process, same or other machine | `gdbserver` | `gdb PROG` + `target remote` |
| Other architecture, no hardware | `qemu-ARCH -g` | `gdb-multiarch` + sysroot |
| Bare-metal firmware, no hardware | `qemu-system-arm -s -S` | `gdb-multiarch F.elf` |
| Bare-metal firmware on a board | OpenOCD, J-Link, ST-LINK server | `target extended-remote :3333` |
| Kernel in a VM | QEMU `-s -S` | `gdb vmlinux` + `lx-*` |
| Kernel on hardware | kgdb or a JTAG probe | `gdb vmlinux` over serial or the probe |

---

## 13. Sources and caveats

**Sources used**, read in search summaries only (check the pages before quoting):

- **The kernel documentation "Debugging kernel and modules via gdb"** (6.x): `CONFIG_GDB_SCRIPTS` with `DEBUG_INFO_REDUCED` off and `FRAME_POINTER` on, `make scripts_gdb`, `nokaslr`, QEMU `-s`, `add-auto-load-safe-path`, `lx-symbols` loading module symbols and setting pending breakpoints, and the list of `lx-` commands.
- **The kernel documentation "Using kgdb, kdb and the kernel debugger internals"**: two machines, the `vmlinux` file on the host, the recommended `.config` (`STRICT_KERNEL_RWX` off because it prevents software breakpoints, `FRAME_POINTER`, `KGDB`, `KGDB_SERIAL_CONSOLE`), `kgdboc` syntax, `kgdbwait` requiring kgdboc built in, SysRq-G and debugger proxies.
- **SEGGER, Memfault, ST, NXP and other Cortex-M fault guides**: HardFault as the catch-all, the eight-word stacked frame, `EXC_RETURN` bit 2 choosing MSP or PSP, HFSR `FORCED` (bit 30) and `VECTTBL`, CFSR as MMFSR, BFSR and UFSR, `PRECISERR`, `BFARVALID`, `INVSTATE` as `0x00020000`, register addresses, write-one-to-clear.
- **The OpenOCD manual, "GDB and OpenOCD"**, and pyOCD's gdbserver notes: port 3333, `target extended-remote`, `monitor reset halt`, `load`.

**Run fresh for this tutorial** on a 2-CPU Linux 6.18 VM with gdb 15.1, `gdb-multiarch`, `gdbserver`, QEMU 8.2, `aarch64-linux-gnu-gcc` and `arm-none-eabi-gcc` 13:

- every program and script shown, and every output;
- a 6.8.12 kernel built from Ubuntu's `linux-source` package with `mkkernel.sh` (about 3 minutes), booted in QEMU without KVM;
- the QEMU-stub kernel session with `lx-symbols` and a module breakpoint;
- the kgdb session over an emulated serial port.

Addresses, PIDs and process IDs in packets change from run to run.

**QEMU is not silicon.** Two things observed only in emulation, and kept visible:

- the first version of mode 2 called a function at an address that was a multiple of 2 but not of 4; QEMU then reported `UNALIGNED` (`0x01000000`) instead of `INVSTATE`, apparently checking the program counter's alignment for the non-Thumb state first. With `tick` aligned to 4 bytes it reported `INVSTATE`, which is what the Armv7-M documentation describes for a branch with bit 0 clear. Check on hardware before relying on the exact bits;
- loads from some unmapped addresses (`0x40100000`) returned without a fault on this board model, because QEMU maps unimplemented peripheral regions as dummy devices; `0x60000000` faulted.

**From memory, check before quoting:**

- the FPB and DWT counts (6 and 4) as typical for Cortex-M3/M4;
- `ACTLR.DISDEFWBUF` for making bus faults precise;
- `reset_config connect_assert_srst`, semihosting and SWO details;
- the `lx-` helpers other than those run (`lx-cmdline`, `lx-mounts`, `lx-iomem`, `lx-fdtdump`, `lx-list-check`);
- that `lx-symbols` skips `.init.text` (consistent with the `??` frame);
- `agent-proxy` and kdb commands;
- `pstore`/ramoops.

**Not run, and why:**

- OpenOCD, SWD, J-Link and ST-LINK: no board or probe;
- kgdb on real hardware, and over a shared console with `agent-proxy`;
- kernel debugging with KVM: no `/dev/kvm` in this VM (TCG emulation was fast enough for this small kernel);
- `gdbserver` on a separate machine: both ends ran on one VM, connected over TCP on localhost, which exercises the same protocol.

Earlier and later: [DBG 08](08_record_replay_and_hard_bugs.md); DBG 10 (debugging interview scenarios) closes the [debugging plan](00_plan.md).
