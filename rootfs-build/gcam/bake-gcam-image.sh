#!/bin/bash
# Bake the GCam guest image: slim rootfs + ATL + runtime deps +
# gcam agent, everything inside one ext4. Runs on an arm64 Linux
# runner as root (loop mount + chroot apt). Inputs in $1 (default
# ./gcam-assets): slim .ext4.gz, ATL tarball, gcamtest.apk,
# checksums verified against SHA256SUMS next to this script.
# Output: $2/gcam-rootfs.ext4.gz + .sha256 (default ./gcam-out).
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
umask 022

HERE="$(cd "$(dirname "$0")" && pwd)"
ASSETS="${1:-./gcam-assets}"
OUT="${2:-./gcam-out}"
WORK="$(mktemp -d)"
MNT="$WORK/mnt"
IMG="$WORK/gcam-rootfs.ext4"
mkdir -p "$MNT" "$OUT"

cleanup() {
	for d in dev/pts dev proc sys run; do
		mountpoint -q "$MNT/$d" && umount "$MNT/$d" || true
	done
	mountpoint -q "$MNT" && umount "$MNT" || true
}
trap cleanup EXIT

echo "== verify inputs =="
(cd "$ASSETS" && sha256sum -c "$HERE/SHA256SUMS")
ls -lh "$ASSETS"

echo "== decompress slim image, grow to 1536MiB =="
gzip -dc "$ASSETS/termx-debian-trixie-arm64-slim.ext4.gz" > "$IMG"
ls -lh "$IMG"
e2fsck -fy "$IMG" || true
truncate -s 1536M "$IMG"
resize2fs "$IMG"
mount -o loop "$IMG" "$MNT"
df -h "$MNT"

echo "== chroot apt: ATL runtime deps + python3 =="
# Headless ATL runtime list (gcam-ios run 49188941605, ~120MiB):
# no WebKitGTK, libportal, speech-dispatcher or OpenXR. Plus python3.
RUNTIME_PKGS="libasound2t64 libavcodec61 libswscale8 libcap2 libdrm2 \
libglib2.0-0t64 libgtk-4-1 libgudev-1.0-0 \
libsqlite3-0 libsecret-1-0 libfontconfig1 \
libvulkan1 libegl1 libgl1 libwayland-client0 libxkbcommon0 libelf1t64 \
libunwind8 libdw1t64 liblz4-1 libwebp7 libbsd0 libarchive13t64 libzstd1 \
zlib1g libpng16-16t64 libjpeg62-turbo libexpat1 libffi8 libpcre2-8-0 \
libssl3t64 libicu76 liblzma5 libncurses6 libtinfo6 libselinux1 libsepol2 \
libxml2 libuuid1 libbz2-1.0 libbrotli1 libsnappy1v5 libprotobuf32t64 \
libfmt10 libdouble-conversion3 libre2-11 libutf8proc3 libevent-2.1-7t64 \
libcurl4t64 libfreetype6 libharfbuzz0b libnuma1 libreadline8t64 \
libavformat61 libavutil59 libswresample5 libgraphene-1.0-0 libcairo2 \
libpango-1.0-0 libgdk-pixbuf-2.0-0 libgstreamer1.0-0 libvixl5 \
xvfb xauth dbus dbus-x11 fonts-dejavu-core v4l-utils python3"

cp /etc/resolv.conf "$MNT/etc/resolv.conf.bake"
mount --bind /dev "$MNT/dev"
mount --bind /dev/pts "$MNT/dev/pts"
mount -t proc proc "$MNT/proc"
mount -t sysfs sys "$MNT/sys"
mount -t tmpfs tmpfs "$MNT/run"
# policy-rc.d: no service starts inside the chroot.
printf '#!/bin/sh\nexit 101\n' > "$MNT/usr/sbin/policy-rc.d"
chmod +x "$MNT/usr/sbin/policy-rc.d"
chroot "$MNT" apt-get update
# shellcheck disable=SC2086
chroot "$MNT" apt-get install -y --no-install-recommends $RUNTIME_PKGS
chroot "$MNT" apt-get clean
rm -f "$MNT/usr/sbin/policy-rc.d"
rm -rf "$MNT/var/lib/apt/lists"/*
echo "== slim: docs, locales, man, caches =="
du -sh "$MNT/usr/share/doc" "$MNT/usr/share/locale" "$MNT/usr/share/man" 2>/dev/null || true
rm -rf "$MNT/usr/share/doc"/* "$MNT/usr/share/man"/* "$MNT/usr/share/info"/* \
	"$MNT/usr/share/locale"/* "$MNT/var/cache/apt"/* "$MNT/usr/include" \
	"$MNT/usr/lib/aarch64-linux-gnu/"*.a "$MNT/usr/share/gtk-doc" \
	"$MNT/usr/share/gir-1.0" "$MNT/usr/share/vala" 2>/dev/null || true
find "$MNT/usr" -name '*.pyc' -delete 2>/dev/null || true
df -h "$MNT"
# Restore the guest's own resolv.conf (fix11 static DNS, mode 644).
mv "$MNT/etc/resolv.conf.bake" "$MNT/etc/resolv.conf"
chmod 644 "$MNT/etc/resolv.conf"

echo "== extract ATL to /opt/atl =="
# Extract + strip outside the image first: unstripped ATL is 442M,
# stripped 50M, and the image never has to hold the fat copy.
mkdir -p "$WORK/atl-stage"
tar -xzf "$ASSETS/atl-arm64-debian-trixie.tar.gz" -C "$WORK/atl-stage"
test -x "$WORK/atl-stage/atl/bin/android-translation-layer"
# ATL derives its dex dir from libart.so and expects
# lib/java/dex/android_translation_layer; meson put it under the
# multiarch libdir. Symlink bridges the two (install-atl.sh).
du -sh "$WORK/atl-stage/atl"

echo "== strip ATL binaries =="
find "$WORK/atl-stage/atl" -type f \( -name '*.so' -o -perm /111 \) -print0 |
	while IFS= read -r -d '' f; do
		if head -c4 "$f" | grep -q "$(printf '\177ELF')"; then
			strip --strip-unneeded "$f" 2>/dev/null || true
		fi
	done
du -sh "$WORK/atl-stage/atl"
cp -a "$WORK/atl-stage/atl" "$MNT/opt/atl"
mkdir -p "$MNT/opt/atl/lib/java/dex"
ln -sfn /opt/atl/lib/aarch64-linux-gnu/java/dex/android_translation_layer \
	"$MNT/opt/atl/lib/java/dex/android_translation_layer"
test -f "$MNT/opt/atl/lib/aarch64-linux-gnu/java/dex/android_translation_layer/api-impl.jar"
du -sh "$MNT/opt/atl"

echo "== install agent, scripts, test apk, service =="
install -d -m 755 "$MNT/usr/local/lib/gcam" "$MNT/var/lib/gcam"
install -m 755 "$HERE/gcam-agent.py" "$MNT/usr/local/lib/gcam/"
install -m 755 "$HERE/run-apk.sh" "$HERE/v4l2-probe.sh" \
	"$MNT/usr/local/lib/gcam/"
install -m 644 "$ASSETS/gcamtest.apk" "$MNT/usr/local/lib/gcam/"
install -m 644 "$HERE/gcam.service" "$MNT/etc/systemd/system/"
ln -sfn /etc/systemd/system/gcam.service \
	"$MNT/etc/systemd/system/multi-user.target.wants/gcam.service"
python3 -m py_compile "$HERE/gcam-agent.py"
ls -lh "$MNT/usr/local/lib/gcam/"
ls -l "$MNT/etc/systemd/system/multi-user.target.wants/gcam.service"

echo "== ldd check inside chroot =="
chroot "$MNT" /bin/bash -c '
	export LD_LIBRARY_PATH=/opt/atl/lib:/opt/atl/lib/aarch64-linux-gnu:/opt/atl/lib/art:/opt/atl/lib/aarch64-linux-gnu/java/dex/android_translation_layer/natives:/opt/atl/lib/java/dex/art/natives
	missing=0
	for f in /opt/atl/bin/android-translation-layer \
		/opt/atl/lib/aarch64-linux-gnu/java/dex/android_translation_layer/natives/libtranslation_layer_main.so \
		/opt/atl/lib/art/libart.so; do
		echo "-- $f"
		if ldd "$f" 2>/dev/null | grep "not found"; then missing=1;
		else echo "  none missing"; fi
	done
	python3 --version
	exit $missing'

df -h "$MNT"
du -sh "$MNT" 2>/dev/null || true

echo "== unmount, shrink, gzip =="
cleanup
trap - EXIT
e2fsck -fy "$IMG" || true
# Shrink to used + 64MiB headroom for logs/APK state, 4MiB aligned.
USED_KB="$(dumpe2fs -h "$IMG" 2>/dev/null | awk -F: '/Block count/{bc=$2} /Free blocks/{fb=$2} /Block size/{bs=$2} END{print (bc-fb)*bs/1024}')"
TARGET_KB=$(( (USED_KB + 65536 + 4095) / 4096 * 4096 ))
echo "used ${USED_KB}KiB, target ${TARGET_KB}KiB"
if ! resize2fs "$IMG" "${TARGET_KB}K"; then
	echo "target below resize minimum, shrinking to minimum + headroom"
	resize2fs -M "$IMG"
	MIN_BYTES="$(stat -c %s "$IMG")"
	# resize2fs -M may leave the file longer than the filesystem;
	# read the real fs size from the superblock.
	BLOCKS="$(dumpe2fs -h "$IMG" 2>/dev/null | awk -F: '/Block count/{print $2}' | tr -d ' ')"
	BS="$(dumpe2fs -h "$IMG" 2>/dev/null | awk -F: '/Block size/{print $2}' | tr -d ' ')"
	MIN_BYTES=$((BLOCKS * BS))
	TARGET_KB=$(( (MIN_BYTES / 1024 + 65536 + 4095) / 4096 * 4096 ))
	echo "minimum ${MIN_BYTES} bytes, target ${TARGET_KB}KiB"
	truncate -s "${TARGET_KB}K" "$IMG"
	resize2fs "$IMG"
fi
truncate -s "${TARGET_KB}K" "$IMG"
ls -lh "$IMG"
# Zero free blocks so deleted package data does not bloat the gz.
e2fsck -fy "$IMG" || true
zerofree "$IMG" || echo "zerofree unavailable, gz will carry free-block data"
gzip -9 -c "$IMG" > "$OUT/gcam-rootfs.ext4.gz"
(cd "$OUT" && sha256sum gcam-rootfs.ext4.gz > gcam-rootfs.ext4.gz.sha256)
sha256sum "$IMG" | tee "$OUT/gcam-rootfs.ext4.sha256"
stat -c '%n %s bytes' "$IMG" "$OUT/gcam-rootfs.ext4.gz"
cat "$OUT/gcam-rootfs.ext4.gz.sha256"
echo "== bake ok =="
