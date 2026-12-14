# GCam guest image

Self-contained guest image for the GCam IPA variant: slim Debian
rootfs (fix11) with ATL, its runtime deps, python3, the camera
test APK and `gcam-agent.py` baked in. Nothing is apt-installed or
transferred by hand on the device.

Build: `.github/workflows/build-gcam-image.yml` on
`ubuntu-24.04-arm` runs `bake-gcam-image.sh`, which loop-mounts
the slim image, grows it to 2GiB, chroot-installs the runtime
packages, extracts ATL to `/opt/atl`, installs the agent and
`gcam.service`, shrinks the filesystem to used + 256MiB and
gzips it. The artifact is `gcam-rootfs.ext4.gz` with sha256 files
for the gz and the raw ext4.

Inputs are release assets on the `gcam-assets-1` prerelease of
this repo (slim image, ATL tarball, `gcamtest.apk`), verified
against `SHA256SUMS` here. The slim image there is byte-identical
to the fix11 release asset (`b8d2de9a...`); it was re-uploaded
because the original release lives on the suspended account.
No Google APK is bundled anywhere in this pipeline; the user's
GCam APK reaches the guest at runtime through the agent.

Agent (`gcam.service`, enabled, python3 stdlib only): starts the
HTTP server on guest `127.0.0.1:8080` immediately, then probes
`/dev/video*` and runs the camera test APK, appending timestamped
output to `/var/log/gcam.log`.

- `GET /log` — log tail
- `GET /status` — JSON: probe/test state, markers, APK presence
- `POST /apk` — raw APK body, saved to `/var/lib/gcam/gcam.apk`
  and launched via `run-apk.sh`
- `POST /run-test` — rerun probe + camera test

Runs are serialized, so a bundled APK sent while the boot test is
still running launches right after it.
