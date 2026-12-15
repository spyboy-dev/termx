#!/bin/bash
# patch-rootfs-fix12.sh — remove the USB tooling fix11 added: the
# usbip/usbutils/adb/fastboot preinstall and the tx-usbip-attach
# service. Stock iOS refuses USB host opens (probe verdict
# enumerated-no-open, 2026-12-15), so the guest half has nothing
# to attach. Mirrors configure-rootfs-slim.sh, which no longer
# installs any of it. DNS hardening from fix11 stays.
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")"
ROOTFS="$PWD/rootfs-slim"
export TMPDIR="$PWD/tmp"
mkdir -p "$TMPDIR"

# binfmt qemu-aarch64 (same as build-rootfs-slim.sh setup_binfmt).
mkdir -p /proc/sys/fs/binfmt_misc
mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  cat /usr/lib/binfmt.d/qemu-aarch64.conf > /proc/sys/fs/binfmt_misc/register
fi
chroot "$ROOTFS" /bin/uname -m | grep -q aarch64 || { echo "FATAL: qemu-aarch64 binfmt is not working" >&2; exit 1; }
echo "   binfmt qemu-aarch64 OK"

echo "== apt-get remove adb fastboot usbip usbutils (inside chroot)"
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/apt-get remove --purge -y \
  adb fastboot usbip usbutils || true
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/apt-get autoremove --purge -y || true
TMPDIR=/tmp chroot "$ROOTFS" /usr/bin/apt-get clean

echo "== remove tx-usbip-attach service and USB config"
rm -f "$ROOTFS/etc/systemd/system/tx-usbip-attach.service" \
      "$ROOTFS/etc/systemd/system/multi-user.target.wants/tx-usbip-attach.service" \
      "$ROOTFS/usr/local/bin/tx-usbip-attach" \
      "$ROOTFS/etc/default/tx-usbip" \
      "$ROOTFS/etc/udev/rules.d/99-termx-usb.rules"
# termx leaves plugdev/dialout (only USB tooling needed them).
TMPDIR=/tmp chroot "$ROOTFS" /usr/sbin/deluser termx plugdev >/dev/null 2>&1 || true
TMPDIR=/tmp chroot "$ROOTFS" /usr/sbin/deluser termx dialout >/dev/null 2>&1 || true

echo "== verify removal"
for f in usr/bin/adb usr/bin/fastboot usr/sbin/usbip usr/bin/lsusb \
         etc/systemd/system/tx-usbip-attach.service; do
  [ ! -e "$ROOTFS/$f" ] || { echo "FATAL: $f still in tree" >&2; exit 1; }
done
# DNS hardening from fix11 must survive untouched.
grep -q "10.0.2.3" "$ROOTFS/etc/resolv.conf" || { echo "FATAL: resolv.conf lost DNS hardening" >&2; exit 1; }
[ -e "$ROOTFS/etc/tmpfiles.d/termx-resolv.conf" ] || { echo "FATAL: termx-resolv tmpfiles missing" >&2; exit 1; }
echo "   USB tooling gone, DNS hardening intact"
