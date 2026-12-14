#!/bin/bash
# Launch an APK through ATL in the TermX guest, headless.
#
# Usage: bash run-apk.sh <apk> [timeout-seconds]
#
# Works for the camera test APK and later the user-supplied GCam
# APK (stays on device). Synthetic camera is never enabled here:
# ATL_CAMERA_SYNTHETIC is explicitly unset so the real V4L2 nodes
# are used. Log goes to ~/atl-run.log and stdout.
set -uo pipefail

APK="${1:-}"
TIMEOUT="${2:-120}"
LOG="$HOME/atl-run.log"

if [ -z "$APK" ] || [ ! -f "$APK" ]; then
	echo "FAIL: pass an APK path: bash run-apk.sh <apk> [timeout]"
	exit 1
fi
if [ ! -x /opt/atl/bin/android-translation-layer ]; then
	echo "FAIL: ATL not installed; run guest/install-atl.sh first"
	exit 1
fi

export LD_LIBRARY_PATH="/opt/atl/lib:/opt/atl/lib/aarch64-linux-gnu:/opt/atl/lib/art:/opt/atl/lib/aarch64-linux-gnu/java/dex/android_translation_layer/natives:/opt/atl/lib/java/dex/art/natives"
export PATH="/opt/atl/bin:$PATH"
export HOME="${HOME:-/root}"
export ANDROID_APP_DATA_DIR="${ANDROID_APP_DATA_DIR:-$HOME/.atl-data}"
mkdir -p "$ANDROID_APP_DATA_DIR"
export GDK_BACKEND=x11
export LIBGL_ALWAYS_SOFTWARE=1
unset ATL_CAMERA_SYNTHETIC

echo "== launching $APK (timeout ${TIMEOUT}s) ==" | tee "$LOG"
bash "$(dirname "$0")/v4l2-probe.sh" >>"$LOG" 2>&1 || true

timeout "$TIMEOUT" xvfb-run -a -s "-screen 0 1080x1920x24" \
	android-translation-layer "$APK" >>"$LOG" 2>&1
CODE=$?
echo "exit code: $CODE (124 = timeout, app stayed running)" | tee -a "$LOG"
echo "== markers =="
grep -E "CAMTEST_MARKER|AtlCamera|V4L2" "$LOG" || echo "no markers in log"
echo "full log: $LOG"
