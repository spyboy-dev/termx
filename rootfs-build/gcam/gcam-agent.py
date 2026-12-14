#!/usr/bin/env python3
# GCam guest agent: baked into the guest image, run by gcam.service.
# Stdlib only. On boot: probe V4L2 nodes, run the camera test APK.
# HTTP on 127.0.0.1:8080 (forwarded to the phone by the app's
# localhost proxy):
#   GET  /log       tail of /var/log/gcam.log (text)
#   GET  /status    JSON: probe/test state, markers, apk presence
#   POST /apk       raw APK body -> /var/lib/gcam/gcam.apk, launched
#   POST /run-test  rerun probe + camera test APK
# Runs are serialized; the HTTP server starts before any test runs.
import io
import lzma
import json
import os
import tarfile
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG_PATH = "/var/log/gcam.log"
LIB_DIR = "/usr/local/lib/gcam"
STATE_DIR = "/var/lib/gcam"
TEST_APK = os.path.join(LIB_DIR, "gcamtest.apk")
USER_APK = os.path.join(STATE_DIR, "gcam.apk")
TEST_TIMEOUT = 90
APK_TIMEOUT = 600

_lock = threading.Lock()
_log_lock = threading.Lock()
_state = {
    "started": None,
    "probe_done": False,
    "test_done": False,
    "test_exit": None,
    "running": None,
    "last_run": None,
}


def log(msg):
    line = "%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg)
    with _log_lock:
        try:
            with open(LOG_PATH, "a") as f:
                f.write(line)
        except OSError:
            pass
    print(line, end="", flush=True)


def run_logged(argv, timeout):
    """Run argv, appending timestamped output lines to the log."""
    log("$ " + " ".join(argv))
    env = dict(os.environ, HOME="/root")
    try:
        proc = subprocess.Popen(
            argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", env=env)
    except OSError as e:
        log("FAIL: spawn %s: %s" % (argv[0], e))
        return -1
    timer = threading.Timer(timeout, proc.kill)
    timer.start()
    try:
        for line in proc.stdout:
            log(line.rstrip("\n"))
        proc.wait()
    finally:
        timer.cancel()
    log("exit %d: %s" % (proc.returncode, " ".join(argv)))
    return proc.returncode


def camera_test():
    with _lock:
        _state["running"] = "camera-test"
        try:
            run_logged(["bash", os.path.join(LIB_DIR, "v4l2-probe.sh")], 60)
            _state["probe_done"] = True
            code = run_logged(
                ["bash", os.path.join(LIB_DIR, "run-apk.sh"),
                 TEST_APK, str(TEST_TIMEOUT)], TEST_TIMEOUT + 60)
            _state["test_done"] = True
            _state["test_exit"] = code
            _state["last_run"] = "camera-test"
        finally:
            _state["running"] = None


def launch_apk(path):
    with _lock:
        _state["running"] = "apk"
        try:
            code = run_logged(
                ["bash", os.path.join(LIB_DIR, "run-apk.sh"),
                 path, str(APK_TIMEOUT)], APK_TIMEOUT + 60)
            _state["last_run"] = "apk exit=%d" % code
        finally:
            _state["running"] = None


def log_tail(max_bytes=262144):
    try:
        with open(LOG_PATH, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def status():
    tail = log_tail(1048576)
    markers = [ln for ln in tail.splitlines()
               if "CAMTEST_MARKER" in ln or "V4L2_PROBE" in ln][-20:]
    return {
        "started": _state["started"],
        "probe_done": _state["probe_done"],
        "test_done": _state["test_done"],
        "test_exit": _state["test_exit"],
        "running": _state["running"],
        "last_run": _state["last_run"],
        "markers": markers,
        "camera_test_passed": "CAMTEST_MARKER DONE ok" in tail,
        "gcam_apk_present": os.path.isfile(USER_APK),
        "split_apks": sorted(os.listdir(os.path.join(STATE_DIR, "splits")))
        if os.path.isdir(os.path.join(STATE_DIR, "splits")) else [],
        "gcam_apk_bytes": os.path.getsize(USER_APK)
        if os.path.isfile(USER_APK) else 0,
        "test_apk_present": os.path.isfile(TEST_APK),
        "atl_present": os.access(
            "/opt/atl/bin/android-translation-layer", os.X_OK),
        "video_nodes": sorted(
            "/dev/" + n for n in os.listdir("/dev")
            if n.startswith("video")) if os.path.isdir("/dev") else [],
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body, ctype="text/plain; charset=utf-8"):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/log":
            self._send(200, log_tail() or "gcam agent up, log empty\n")
        elif self.path == "/status":
            self._send(200, json.dumps(status(), indent=2),
                       "application/json")
        elif self.path == "/":
            self._send(200, "gcam agent: GET /log /status, "
                            "POST /apk /run-test\n")
        else:
            self._send(404, "not found\n")

    def do_POST(self):
        if self.path == "/run-test":
            threading.Thread(target=camera_test, daemon=True).start()
            self._send(202, "camera test queued\n")
        elif self.path == "/splits":
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0:
                self._send(400, "empty body, send splits tar.gz\n")
                return
            data = b""
            remaining = length
            while remaining > 0:
                chunk = self.rfile.read(min(1 << 20, remaining))
                if not chunk:
                    break
                data += chunk
                remaining -= len(chunk)
            if remaining > 0:
                self._send(400, "short body\n")
                return
            dest = os.path.join(STATE_DIR, "splits")
            os.makedirs(dest, exist_ok=True)
            names = []
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
                for member in tar.getmembers():
                    base = os.path.basename(member.name)
                    if not base.endswith(".apk") or not member.isfile():
                        continue
                    member.name = base
                    tar.extract(member, dest)
                    names.append(base)
            log("received %d split APKs -> %s" % (len(names), dest))
            self._send(202, "splits received (%d)\n" % len(names))
        elif self.path == "/apk-xz":
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0:
                self._send(400, "empty body, send xz APK\n")
                return
            os.makedirs(STATE_DIR, exist_ok=True)
            tmp = USER_APK + ".part"
            remaining = length
            written = 0
            decomp = lzma.LZMADecompressor()
            with open(tmp, "wb") as f:
                while remaining > 0:
                    chunk = self.rfile.read(min(1 << 20, remaining))
                    if not chunk:
                        break
                    remaining -= len(chunk)
                    out = decomp.decompress(chunk)
                    f.write(out)
                    written += len(out)
            if remaining > 0 or not decomp.eof:
                self._send(400, "short or corrupt xz body\n")
                return
            os.replace(tmp, USER_APK)
            log("received xz APK: %d -> %d bytes -> %s"
                % (length, written, USER_APK))
            threading.Thread(target=launch_apk, args=(USER_APK,),
                             daemon=True).start()
            self._send(202, "apk received (%d bytes), launching\n" % written)
        elif self.path == "/apk":
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0:
                self._send(400, "empty body, send raw APK\n")
                return
            os.makedirs(STATE_DIR, exist_ok=True)
            tmp = USER_APK + ".part"
            remaining = length
            with open(tmp, "wb") as f:
                while remaining > 0:
                    chunk = self.rfile.read(min(1 << 20, remaining))
                    if not chunk:
                        break
                    f.write(chunk)
                    remaining -= len(chunk)
            if remaining > 0:
                self._send(400, "short body: %d bytes missing\n" % remaining)
                return
            os.replace(tmp, USER_APK)
            log("received APK: %d bytes -> %s" % (length, USER_APK))
            threading.Thread(target=launch_apk, args=(USER_APK,),
                             daemon=True).start()
            self._send(202, "apk received (%d bytes), launching\n" % length)
        else:
            self._send(404, "not found\n")


def main():
    os.makedirs(STATE_DIR, exist_ok=True)
    os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
    _state["started"] = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    log("gcam agent starting, atl=%s test_apk=%s"
        % (status()["atl_present"], status()["test_apk_present"]))
    # Server first: /log must answer while the boot test is running.
    server = ThreadingHTTPServer(("127.0.0.1", 8080), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log("gcam agent listening on 127.0.0.1:8080")
    threading.Thread(target=camera_test, daemon=True).start()
    threading.Event().wait()


if __name__ == "__main__":
    main()
