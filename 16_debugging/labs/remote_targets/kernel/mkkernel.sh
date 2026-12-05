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
