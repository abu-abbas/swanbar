#!/bin/sh
# Run inside the Alpine build container. The initramfs runs directly in QEMU.
set -eu
set -o pipefail
apk add --no-cache busybox-extras cpio iproute2 kmod linux-virt=6.18.67-r0 strongswan=5.9.14-r3
cp /src/vpn-gateway-init.sh /init
chmod 755 /init

cp /boot/vmlinuz-virt /out/kernel
cd /
find init bin etc lib sbin usr var -xdev ! -path etc/ssl/certs/ca-certificates.crt -print0 \
  | cpio --null -o -H newc --quiet | gzip -1 > /out/initramfs.gz
cd /out
sha256sum kernel initramfs.gz > SHA256SUMS
