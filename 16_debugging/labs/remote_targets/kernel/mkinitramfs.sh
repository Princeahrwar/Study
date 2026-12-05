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
