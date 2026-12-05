# Remote targets lab (DBG 09)

Programs and scripts for [DBG 09: Remote, embedded and kernel debugging](../../09_remote_embedded_and_kernel_debugging.md).

Packages (Ubuntu 24.04): `gdbserver gdb-multiarch qemu-system-x86 qemu-system-arm qemu-user gcc-aarch64-linux-gnu gcc-arm-none-eabi busybox-static linux-source flex bison libelf-dev bc libssl-dev cpio`.

## Files

| File | What it is | Section |
|---|---|---|
| `target.c`, `remote.sh` | A stripped program under `gdbserver`, symbols on the host, and the remote protocol. Build: `gcc -g -O1 -o target.debug target.c && objcopy --strip-debug --strip-unneeded target.debug target` | 2 |
| `cross.sh` | The same program for AArch64 under `qemu-aarch64 -g` with `gdb-multiarch` | 3 |
| `cm3/link.ld`, `cm3/fault.c`, `cm3/hardfault.gdb`, `cm3/hardfault.sh` | Bare-metal Cortex-M3 (QEMU `mps2-an385`): two HardFaults, the stacked frame and CFSR, HFSR, BFAR | 4 |
| `kernel/mkkernel.sh` | Configure and build a small debuggable x86-64 kernel (run inside a kernel source tree) | 5.1 |
| `kernel/init`, `kernel/mod/`, `kernel/mkinitramfs.sh` | The initramfs: a static busybox, an `init` script and a module | 5.1 |
| `kernel/kernel.gdb`, `kernel/kernel.sh` | The kernel under QEMU's stub, `lx-symbols`, a breakpoint in the module, `lx-ps`, `lx-dmesg` | 5.2 |
| `kernel/kgdb.gdb`, `kernel/kgdb.sh` | The same kernel with kgdb on its second serial port and `kgdbwait` | 6 |

The kernel scripts take the source tree from `K` (for example `K=~/src/linux ./kernel.sh`).

## Notes

- The tutorial's Cortex-M fault codes come from QEMU, which differs from silicon in places; see "QEMU is not silicon" in the tutorial.
- `kgdb.sh` leaves a breakpoint that the kernel cannot remove (read-only kernel text); that is part of the lesson.
