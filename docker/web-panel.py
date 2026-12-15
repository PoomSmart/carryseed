#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Lightweight interactive web viewer for ikernel's panel link (port 27042)."""

import argparse
import errno
import io
import json
import os
import plistlib
import re
import secrets
import shutil
import socket
import stat
import struct
import tempfile
import threading
import time
import zipfile
import zlib
from contextlib import ExitStack, contextmanager
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from xml.parsers.expat import ExpatError

FRAME, POWER, TOUCH, KEY = 0x42464449, 0x57504449, 0x43544449, 0x594B4449

HTML_PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Carryseed (Docker)</title>
<style>
  * { box-sizing: border-box; user-select: none; -webkit-user-select: none; }
  body {
    margin: 0; background: #111; color: #eee; font-family: system-ui, -apple-system, sans-serif;
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    min-height: 100vh; gap: 12px;
  }
  #stage {
    position: relative; background: #000; border-radius: 28px; overflow: hidden;
    box-shadow: 0 20px 60px rgba(0,0,0,0.7), 0 0 0 2px #333;
    max-height: 86vh; display: flex; align-items: center; justify-content: center;
  }
  #screen {
    display: block; max-height: 86vh; max-width: 92vw; width: auto; height: auto;
    touch-action: none; cursor: pointer;
  }
  #status {
    position: absolute; inset: 0; display: flex; align-items: center; justify-content: center;
    background: rgba(0,0,0,0.75); font-size: 15px; padding: 24px; text-align: center;
  }
  .bar { display: flex; gap: 8px; flex-wrap: wrap; justify-content: center; align-items: center; }
  button, #battery {
    background: #222; color: #eee; border: 1px solid #444; border-radius: 8px;
    padding: 8px 14px; font-size: 13px; cursor: pointer;
  }
  button:hover { background: #333; }
  #battery { display: flex; align-items: center; gap: 8px; padding: 5px 10px; color-scheme: dark; }
  #battery label { display: flex; align-items: center; gap: 4px; }
  #level { width: 100px; }
  #percent { width: 4ch; text-align: right; font-variant-numeric: tabular-nums; }
  .meta { font-size: 12px; color: #888; }
</style>
</head>
<body>
  <div id="stage">
    <img id="screen" src="/stream.mjpg" alt="iOS screen" draggable="false">
    <div id="status">Booting iOS... waiting for backboardd framebuffer</div>
  </div>
  <div class="bar">
    <button onclick="homeSwipe()">Home Swipe</button>
    <button onclick="sendKey('power')">Wake / Power</button>
    <button onclick="sendKey('volup')">Vol +</button>
    <button onclick="sendKey('voldown')">Vol -</button>
    <button onclick="controlCenter()">Control Center</button>
    <div id="battery">
      <label>Battery <input id="level" type="range" min="0" max="100" disabled>
        <output id="percent" for="level">—</output></label>
      <label><input id="charging" type="checkbox" disabled> Charging</label>
      <span id="batteryStatus" role="status"></span>
    </div>
  </div>
  <div class="bar">
    <label>Install IPA <input type="file" id="ipa" accept=".ipa"></label>
    <span id="installStatus" role="status"></span>
  </div>
  <div class="meta" id="meta">Connecting...</div>
<script>
const img = document.getElementById('screen');
const statusEl = document.getElementById('status');
const metaEl = document.getElementById('meta');
const level = document.getElementById('level');
const percent = document.getElementById('percent');
const charging = document.getElementById('charging');
const batteryStatus = document.getElementById('batteryStatus');
let batteryRevision = 0;

const ipa = document.getElementById('ipa');
const installStatus = document.getElementById('installStatus');
ipa.onchange = async () => {
  const file = ipa.files[0];
  if (!file) return;
  ipa.disabled = true;
  try {
    installStatus.textContent = 'Uploading…';
    const response = await fetch('/api/install?name=' + encodeURIComponent(file.name), {
      method: 'POST', headers: {'Content-Type': 'application/octet-stream'}, body: file
    });
    const job = await response.json();
    if (!response.ok) throw new Error(job.error);
    const deadline = Date.now() + 60000;
    do {
      const poll = await fetch('/api/install/' + job.entry);
      const result = await poll.json();
      if (!poll.ok) throw new Error(result.error);
      installStatus.textContent = job.app + ': ' + result.state + (result.detail ? ' — ' + result.detail : '');
      if (result.done) return;
      await new Promise(resolve => setTimeout(resolve, 1000));
    } while (Date.now() < deadline);
    installStatus.textContent += ' (timed out waiting for installer)';
  } catch (error) {
    installStatus.textContent = error.message;
  } finally {
    ipa.disabled = false;
    ipa.value = '';
  }
};

async function batteryRequest(changes) {
  const revision = ++batteryRevision;
  if (changes) level.disabled = charging.disabled = true;
  try {
    const response = await fetch('/api/battery', changes && {
      method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(changes)
    });
    if (!response.ok) throw new Error();
    const state = await response.json();
    if (revision !== batteryRevision || level.matches(':active')) return;
    level.value = state.percent;
    percent.value = state.percent + '%';
    charging.checked = state.charging;
    batteryStatus.textContent = state.connected ? '' : 'Waiting for guest';
  } catch (_) {
    if (revision === batteryRevision) batteryStatus.textContent = changes ? 'Save failed' : 'Unavailable';
  } finally {
    if (revision === batteryRevision) level.disabled = charging.disabled = false;
  }
}
level.oninput = () => { percent.value = level.value + '%'; };
level.onchange = () => batteryRequest({percent: level.valueAsNumber});
charging.onchange = () => batteryRequest({charging: charging.checked});
batteryRequest();
// Pick up changes from Carryseed Settings without interrupting a drag or save.
setInterval(() => {
  if (!document.hidden && !level.disabled && !level.matches(':active')) batteryRequest();
}, 3000);

let down = false;
const sendQueue = [];
let flushing = false;

function coords(e) {
  const r = img.getBoundingClientRect();
  return [
    Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)),
    Math.min(1, Math.max(0, (e.clientY - r.top) / r.height)),
  ];
}

async function flushQueue() {
  if (flushing) return;
  flushing = true;
  try {
    while (sendQueue.length > 0) {
      const item = sendQueue.shift();
      try {
        await fetch(item.path, {
          method: 'POST',
          headers: {'Content-Type': 'application/json'},
          body: JSON.stringify(item.body),
        });
      } catch (_) {}
    }
  } finally {
    flushing = false;
  }
}

function post(path, body) {
  // Coalesce consecutive move events already queued while keeping down/up/cancel strictly ordered.
  if (
    path === '/api/touch' &&
    body.phase === 1 &&
    sendQueue.length > 0 &&
    sendQueue[sendQueue.length - 1].path === '/api/touch' &&
    sendQueue[sendQueue.length - 1].body.phase === 1
  ) {
    sendQueue[sendQueue.length - 1].body = body;
  } else {
    sendQueue.push({path, body});
  }
  flushQueue();
}

img.addEventListener('pointerdown', (e) => {
  e.preventDefault();
  img.setPointerCapture(e.pointerId);
  down = true;
  const [x, y] = coords(e);
  post('/api/touch', {phase: 0, x, y});
});
img.addEventListener('pointermove', (e) => {
  if (!down) return;
  const [x, y] = coords(e);
  post('/api/touch', {phase: 1, x, y});
});
function endPointer(e) {
  if (!down) return;
  down = false;
  const [x, y] = coords(e);
  post('/api/touch', {phase: 2, x, y});
}
img.addEventListener('pointerup', endPointer);
img.addEventListener('pointercancel', endPointer);

function sendKey(name) { post('/api/key', {name}); }
function homeSwipe() { post('/api/swipe', {x0: 0.5, y0: 0.995, x1: 0.5, y1: 0.4, duration: 0.25}); }
function controlCenter() { post('/api/swipe', {x0: 0.85, y0: 0.0, x1: 0.85, y1: 0.45, duration: 0.25}); }

async function pollStatus() {
  try {
    const r = await fetch('/api/status');
    const s = await r.json();
    if (s.frames > 0) {
      statusEl.style.display = 'none';
      metaEl.textContent = `Connected | ${s.width}x${s.height} | frame #${s.frames} | panel ${s.power ? 'on' : 'off'}`;
    } else {
      statusEl.style.display = 'flex';
      statusEl.textContent = s.connected
        ? 'Connected to panel link; waiting for first iOS frame...'
        : 'Booting iOS... waiting for backboardd panel link (port 27042)';
      metaEl.textContent = s.connected ? 'Waiting for first frame...' : 'Waiting for backboardd...';
    }
  } catch (e) {}
  setTimeout(pollStatus, 1000);
}
pollStatus();
</script>
</body>
</html>
"""

KEY_CODES = {
    "power": (0x0C, 0x30),
    "volup": (0x0C, 0xE9),
    "voldown": (0x0C, 0xEA),
    "home": (0x0C, 0x40),
}


def packages_state(data=None):
    """What iOS was started with in Settings > Packages (docker/entrypoint.sh), and ikernel's
    safe mode notice, if SpringBoard is running without tweaks."""
    data = Path(data or os.environ.get("IDROID_DATA", "/data"))
    try:
        state = json.loads((data / "packages.json").read_text())
    except (OSError, ValueError):
        state = {}
    try:
        safe = (data / "root/private/var/idroid/safe-mode.txt").read_text(errors="replace")[:1024]
    except OSError:
        safe = None
    return {
        "sileo": bool(state.get("sileo")),
        "tweaks": bool(state.get("tweaks")),
        "error": state.get("error") or None,
        "safeMode": safe,
    }

def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(min(1 << 20, n - len(buf)))
        if not chunk:
            raise EOFError("panel link closed")
        buf += chunk
    return bytes(buf)


class Battery:
    def __init__(self, path: Path | None):
        self.path = path
        self.lock = threading.Lock()
        self.sock = None
        self.state = {"percent": 100, "charging": True}
        if path and path.exists():
            try:
                saved = json.loads(path.read_text())
                self.validate(saved)
                self.state.update(saved)
            except (OSError, ValueError) as e:
                print(f"[web-panel] cannot load {path}: {e}", flush=True)
            return

        try:
            percent = int(os.getenv("IDROID_BATTERY_PERCENT", "100"))
            charging = os.getenv("IDROID_BATTERY_CHARGING", "true").strip().lower()
            if charging not in ("true", "false", "1", "0"):
                raise ValueError("invalid IDROID_BATTERY_CHARGING")
            self.update({"percent": percent, "charging": charging in ("true", "1")})
        except (ValueError, OSError) as e:
            print(f"[web-panel] cannot initialize battery: {e}", flush=True)

    @staticmethod
    def validate(data):
        if not isinstance(data, dict) or not data or data.keys() - {"percent", "charging"}:
            raise ValueError("expected percent or charging")
        if "percent" in data and (type(data["percent"]) is not int or not 0 <= data["percent"] <= 100):
            raise ValueError("percent must be an integer from 0 to 100")
        if "charging" in data and type(data["charging"]) is not bool:
            raise ValueError("charging must be a boolean")

    def snapshot(self):
        with self.lock:
            return dict(self.state, connected=self.sock is not None)

    def update(self, changes):
        self.validate(changes)
        with self.lock:
            state = self.state | changes
            if self.path:
                tmp = self.path.with_suffix(".tmp")
                tmp.write_text(json.dumps(state))
                tmp.replace(self.path)
            self.state = state
            if self.sock:
                try:
                    self.sock.sendall(self._record())
                except OSError:
                    self.sock = None  # The watcher will reconnect and replay the latest state.
            return dict(state, connected=self.sock is not None)

    def _record(self):
        # kernel/hostlink.h and BatteryLink.java: Android status, AC bit, tenths
        # of a degree C, mV, signed mA. Let ikernel infer mAh from design capacity.
        percent = self.state["percent"]
        plugged = self.state["charging"]
        status = (5 if percent == 100 else 2) if plugged else 3
        current = {2: 1000, 5: 0, 3: -300}[status]
        return struct.pack("<4s9i", b"IDBT", percent, status, int(plugged), 1,
                           250, 3400 + 8 * percent, current, -1, -1)

    def feed(self, address):
        # ikernel listens and waits only two seconds before starting guest processes.
        while True:
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                    sock.settimeout(0.25)
                    sock.connect(address)
                    with self.lock:
                        sock.sendall(self._record())
                        self.sock = sock
                    # ikernel never writes. EOF signals a restart even with no edits.
                    while True:
                        try:
                            if not sock.recv(1):
                                break
                        except TimeoutError:
                            with self.lock:
                                if self.sock is None:
                                    break
            except OSError:
                pass
            finally:
                with self.lock:
                    self.sock = None
            time.sleep(0.05)


class PanelBridge:
    def __init__(self, host: str, port: int):
        self.host = host
        self.port = port
        self.lock = threading.Lock()
        self.cond = threading.Condition(self.lock)
        self.sock: socket.socket | None = None
        self.send_lock = threading.Lock()
        self.input_lock = threading.Lock()
        self.connected = False
        self.power = True
        self.width = 0
        self.height = 0
        self.frames = 0
        self.jpeg: bytes | None = None

    def start(self) -> None:
        t = threading.Thread(target=self._loop, daemon=True)
        t.start()

    def _loop(self) -> None:
        from PIL import Image

        while True:
            s = None
            try:
                s = socket.create_connection((self.host, self.port), timeout=5.0)
                s.settimeout(None)
                with self.lock:
                    self.sock = s
                    self.frames = 0
                    self.jpeg = None
                    self.connected = True
                while True:
                    magic, a, b, c = struct.unpack("<4I", recv_exact(s, 16))
                    if magic == FRAME:
                        rgba = recv_exact(s, a * b * 4)
                        img = Image.frombytes("RGBA", (a, b), rgba).convert("RGB")
                        # Scale down slightly if huge to keep MJPEG responsive
                        if a > 720:
                            nh = int(b * 720 / a)
                            img = img.resize((720, nh), Image.Resampling.BILINEAR)
                        out = io.BytesIO()
                        img.save(out, format="JPEG", quality=82)
                        jpg = out.getvalue()
                        with self.cond:
                            self.width = a
                            self.height = b
                            self.frames += 1
                            self.jpeg = jpg
                            self.cond.notify_all()
                    elif magic == POWER:
                        with self.lock:
                            self.power = bool(a)
            except Exception:
                with self.lock:
                    self.connected = False
                    self.sock = None
                if s is not None:
                    try:
                        s.close()
                    except Exception:
                        pass
                time.sleep(1.0)

    def send_raw(self, data: bytes) -> bool:
        with self.lock:
            s = self.sock
        if s is None:
            return False
        try:
            with self.send_lock:
                s.sendall(data)
            return True
        except Exception:
            return False

    def _send_touch(self, phase: int, x: float, y: float, finger: int = 1) -> bool:
        return self.send_raw(struct.pack("<IIIff", TOUCH, finger, phase, float(x), float(y)))

    def touch(self, phase: int, x: float, y: float, finger: int = 1) -> bool:
        with self.input_lock:
            return self._send_touch(phase, x, y, finger)

    def key(self, name: str) -> bool:
        if name not in KEY_CODES:
            return False
        page, usage = KEY_CODES[name]
        with self.input_lock:
            ok = self.send_raw(struct.pack("<IIIII", KEY, page, usage, 1, 0))
            if not ok:
                return False
            time.sleep(0.06)
            return self.send_raw(struct.pack("<IIIII", KEY, page, usage, 0, 0))

    def swipe(self, x0: float, y0: float, x1: float, y1: float, duration: float = 0.25) -> None:
        duration = max(0.02, min(float(duration), 5.0))
        steps = max(2, int(duration * 60))
        with self.input_lock:
            if not self._send_touch(0, x0, y0):
                return
            for i in range(1, steps + 1):
                t = i / steps
                time.sleep(duration / steps)
                self._send_touch(1, x0 + (x1 - x0) * t, y0 + (y1 - y0) * t)
            self._send_touch(2, x1, y1)


DATA = Path("/data")
MAX_UPLOAD = 4 * 1024**3


class EncryptedIPA(ValueError):
    """The guest cannot launch App Store-encrypted code."""

    def __init__(self, path=None):
        message = ("This app is encrypted by the App Store and cannot run in Carryseed. "
                   "Install an unencrypted (decrypted or self-built) .ipa.")
        super().__init__(message if path is None else f"{message} Encrypted: {path}")


def _read_fields(f, offset, end, fmt):
    """Keep each fixed-size read inside its file, slice or load command."""
    size = struct.calcsize(fmt)
    if offset < 0 or offset + size > end:
        raise struct.error("Truncated Mach-O")
    f.seek(offset)
    return struct.unpack(fmt, f.read(size))


def _encrypted_slice(f, start, end):
    """Read only the public Mach-O header and load command fields needed for cryptid."""
    magic, = _read_fields(f, start, end, "<I")
    header_size = {0xFEEDFACE: 28, 0xFEEDFACF: 32}.get(magic)
    if not header_size:
        return False
    count, size = _read_fields(f, start + 16, end, "<II")
    pos = start + header_size
    commands_end = pos + size
    if commands_end > end or count > size // 8:
        return False
    for _ in range(count):
        cmd, length = _read_fields(f, pos, commands_end, "<II")
        if length < 8 or pos + length > commands_end:
            return False
        # LC_ENCRYPTION_INFO and LC_ENCRYPTION_INFO_64 share the cryptid offset.
        if cmd in (0x21, 0x2C):
            cryptid, = _read_fields(f, pos + 16, pos + length, "<I")
            if cryptid:
                return True
        pos += length
    return False


def _macho_slices(f, end):
    """Yield file ranges without allocating a table based on an untrusted count."""
    magic, = _read_fields(f, 0, end, ">I")
    # Universal binaries use big-endian fat_arch or fat_arch_64 records.
    fmt = {0xCAFEBABE: ">8xII4x", 0xCAFEBABF: ">8xQQ8x"}.get(magic)
    if fmt is None:
        yield 0, end
        return
    count, = _read_fields(f, 4, end, ">I")
    stride = struct.calcsize(fmt)
    table_end = 8 + count * stride
    if table_end > end:
        return
    for pos in range(8, table_end, stride):
        start, size = _read_fields(f, pos, end, fmt)
        if table_end <= start and start + size <= end:
            yield start, start + size


def _encrypted_macho(path):
    """Check every architecture. Leave unrelated files and malformed binaries to the guest."""
    if not path.is_file():
        return False
    with path.open("rb") as f:
        end = os.fstat(f.fileno()).st_size
        if end < 8:  # Too short for even a fat header.
            return False
        for start, limit in _macho_slices(f, end):
            try:
                if _encrypted_slice(f, start, limit):
                    return True
            except struct.error:
                continue  # A truncated slice says nothing about the next architecture.
    return False


def _check_encryption(app, executable):
    # CFBundleExecutable is an untrusted filename, never a path outside the bundle.
    if (not isinstance(executable, str) or executable in ("", ".", "..")
            or "/" in executable or "\0" in executable):
        executable = app.stem
    if _encrypted_macho(app / executable):
        raise EncryptedIPA()
    for folder in ("Frameworks", "PlugIns"):
        for path in (app / folder).rglob("*"):
            if _encrypted_macho(path):
                raise EncryptedIPA(path.relative_to(app))


def extract_ipa(source, out: Path):
    """Extract into an empty staging directory. Never write through archive links."""
    links = []
    with zipfile.ZipFile(source) as archive:
        for info in archive.infolist():
            if not info.filename.startswith("Payload/"):
                continue
            parts = Path(info.filename).parts
            if ".." in parts or "\0" in info.orig_filename:
                raise ValueError("Unsafe IPA path")
            if any(p.startswith("._") or p == "__MACOSX" for p in parts):
                continue
            dest = out.joinpath(*parts)
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                if len(parts) > 2 and parts[1].endswith(".app") and info.file_size <= 4096:
                    target = os.fsdecode(archive.read(info))
                    if target and "\0" not in target and not os.path.isabs(target):
                        links.append((dest, target))
            elif info.is_dir():
                dest.mkdir(parents=True, exist_ok=True)
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(info) as src, dest.open("xb") as dst:
                    shutil.copyfileobj(src, dst, 1024 * 1024)
                if mode & 0o777:
                    dest.chmod(mode & 0o777)

    apps = list((out / "Payload").glob("*.app"))
    if len(apps) != 1 or not apps[0].is_dir():
        raise ValueError("Expected exactly one Payload/*.app directory")
    app = apps[0]
    for dest, _ in links:
        dest.parent.mkdir(parents=True, exist_ok=True)
    for dest, target in links:
        dest.symlink_to(target)
    # Check the complete link graph, including forward references and cycles.
    root = app.resolve()
    for dest, _ in links:
        try:
            if dest.resolve(strict=True).is_relative_to(root):
                continue
        except (OSError, RuntimeError):
            pass
        dest.unlink()

    bundle = executable = None
    try:
        with (app / "Info.plist").open("rb") as f:
            metadata = plistlib.load(f)
        if isinstance(metadata, dict):
            executable = metadata.get("CFBundleExecutable")
            if isinstance(metadata.get("CFBundleIdentifier"), str):
                bundle = metadata["CFBundleIdentifier"]
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError):
        pass  # The guest validates the bundle and reports any installation error.
    _check_encryption(app, executable)
    return app.name, bundle


ZONE_NAME = re.compile(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*")


def set_time_zone(zone, root=None, saved=None):
    """Point the guest's zone links at zone, as iOS Settings does (/var/db/timezone/localtime,
    a link into /var/db/timezone/zoneinfo), and keep the choice in saved for the next boot
    (docker/entrypoint.sh). Returns whether the links changed. The Android app does the same
    at every boot (app/.../GuestFiles.java timeZone)."""
    root = root or DATA / "root"
    saved = saved or DATA / "timezone"
    if not isinstance(zone, str) or len(zone) > 64 or not ZONE_NAME.fullmatch(zone) or ".." in zone:
        raise ValueError("bad time zone name")
    if not (root / "usr/share/zoneinfo.default" / zone).is_file():
        raise ValueError("the firmware has no zone " + zone)
    target = "/var/db/timezone/zoneinfo/" + zone
    changed = False
    for link in (root / "private/var/db/timezone/localtime", root / "private/etc/localtime"):
        if link.parent.is_dir() and not (link.is_symlink() and os.readlink(link) == target):
            fresh = link.with_name(link.name + ".new")
            fresh.unlink(missing_ok=True)
            fresh.symlink_to(target)
            fresh.replace(link)
            changed = True
    tmp = saved.with_name(saved.name + ".new")
    tmp.write_text(zone + "\n")
    tmp.replace(saved)
    return changed


@contextmanager
def _app_dir(*parts, parent=None):
    # Keep each directory pinned while inspecting its children, even during an install.
    with ExitStack() as stack:
        for part in parts:
            parent = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            stack.callback(os.close, parent)
        yield parent


def _container_app(container):
    with os.scandir(container) as entries:
        apps = [e.name for e in entries if e.name.endswith(".app") and e.is_dir(follow_symlinks=False)]
    if len(apps) != 1:
        return None
    with _app_dir(apps[0], parent=container) as app:
        fd = os.open("Info.plist", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=app)
        with os.fdopen(fd, "rb") as f:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 1024 * 1024:
                return None
            info = plistlib.loads(f.read(1024 * 1024))
    if not isinstance(info, dict):
        return None

    def string(key):
        value = info.get(key)
        return value if isinstance(value, str) else ""

    bundle = string("CFBundleIdentifier")
    if not bundle:
        return None
    name = string("CFBundleDisplayName") or string("CFBundleName") or Path(apps[0]).stem
    return dict(bundle=bundle, name=name, version=string("CFBundleShortVersionString"),
                build=string("CFBundleVersion"))


def installed_apps(root=None):
    """Only user bundle containers are eligible for uninstall."""
    base = (root or DATA / "root", "private", "var", "containers", "Bundle", "Application")
    apps = []
    try:
        with _app_dir(*base) as directory, os.scandir(directory) as entries:
            for entry in entries:
                try:
                    if not entry.is_dir(follow_symlinks=False):
                        continue
                    with _app_dir(entry.name, parent=directory) as container:
                        app = _container_app(container)
                    if app:
                        apps.append(app)
                except Exception:
                    # A malformed plist or disappearing container must not hide other apps.
                    continue
    except OSError:
        return []
    return sorted(apps, key=lambda app: app["name"].casefold())


def _validate_bundle(bundle):
    if not isinstance(bundle, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]{0,199}", bundle):
        raise ValueError("expected a bundle identifier")


def _send_app_command(line, fifo):
    try:
        fd = os.open(fifo or DATA / "open-app.fifo", os.O_WRONLY | os.O_NONBLOCK)
    except OSError:
        return False
    try:
        os.write(fd, line)
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def open_app(bundle, fifo=None):
    """Ask the running guest (idroid-installd) to open the app with this bundle identifier.
    False when nothing reads the FIFO (iOS is not up yet)."""
    _validate_bundle(bundle)
    return _send_app_command(bundle.encode() + b"\n", fifo)


def uninstall_app(bundle, fifo=None, root=None):
    _validate_bundle(bundle)
    if not any(app["bundle"] == bundle for app in installed_apps(root)):
        raise ValueError("not an installed app")
    return _send_app_command(b"-uninstall " + bundle.encode() + b"\n", fifo)


def announce_time_zone(fifo=None):
    """Tell the running guest (idroid-installd) to post the time zone notifications. Without a
    reader (the guest is not up), the zone applies at its next boot."""
    try:
        fd = os.open(fifo or DATA / "open-app.fifo", os.O_WRONLY | os.O_NONBLOCK)
    except OSError:
        return False
    try:
        os.write(fd, b"-timezone\n")
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


class Location:
    """The phone's position, from the Mac app (POST /api/location): saved in /data/location and
    given to the guest's idroid-installd, which hands it to locationd as a simulated location
    (guest/installer). locationd forgets it when iOS restarts, so it goes again after every
    boot: each new Home Screen (SpringBoard's home-ready file, made anew at each boot) gets it
    once."""

    def __init__(self, saved=None, fifo=None, ready=None):
        self.saved = saved or DATA / "location"
        self.fifo = fifo or DATA / "open-app.fifo"
        self.ready = ready or DATA / "root/private/var/idroid/home-ready"
        self.lock = threading.Lock()
        self.given = None  # the boot (home-ready's inode and time) that has the saved state

    @staticmethod
    def parse(data):
        """A position (latitude, longitude: degrees; accuracy: metres) or None for none."""
        if not isinstance(data, dict):
            raise ValueError("expected an object")
        if data.get("off") is True:
            return None
        try:
            lat, lon = float(data["latitude"]), float(data["longitude"])
            acc = float(data.get("accuracy", 65))
        except (KeyError, TypeError, ValueError):
            raise ValueError("latitude and longitude are numbers")
        if not (-90 <= lat <= 90 and -180 <= lon <= 180 and 0 < acc < 100000):
            raise ValueError("position out of range")
        return {"latitude": lat, "longitude": lon, "accuracy": acc}

    @staticmethod
    def line(state):
        if state is None:
            return b"-location off\n"
        return ("-location %.7f %.7f %.1f\n" % (state["latitude"], state["longitude"],
                                                  state["accuracy"])).encode()

    def _boot(self):
        try:
            st = self.ready.stat()
        except OSError:
            return None
        return (st.st_ino, st.st_mtime_ns)

    def _load(self):
        try:
            text = self.saved.read_text()
        except FileNotFoundError:
            return False, None
        return True, self.parse(json.loads(text))

    def _give(self, state):
        """Write the line to the running guest; False when it is not up."""
        try:
            fd = os.open(self.fifo, os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            return False
        try:
            os.write(fd, self.line(state))
            return True
        except OSError:
            return False
        finally:
            os.close(fd)

    def set(self, data):
        state = self.parse(data)
        with self.lock:
            tmp = self.saved.with_name(self.saved.name + ".new")
            tmp.write_text(json.dumps(state if state else {"off": True}) + "\n")
            tmp.replace(self.saved)
            boot = self._boot()
            given = boot is not None and self._give(state)
            self.given = boot if given else None
        return {"location": state, "delivered": given}

    def watch(self, period=5):
        while True:
            try:
                with self.lock:
                    boot = self._boot()
                    if boot is not None and boot != self.given:
                        have, state = self._load()
                        if not have or self._give(state):
                            self.given = boot
            except (OSError, ValueError):
                pass
            time.sleep(period)


def enable_location_services(root=None):
    """Turn Location Services on where nobody has chosen (Settings writes the key when they are
    switched, so an "off" stays off): the Mac gives the phone a position."""
    path = (root or DATA / "root") / "private/var/mobile/Library/Preferences/com.apple.locationd.plist"
    try:
        prefs = plistlib.loads(path.read_bytes())
    except FileNotFoundError:
        prefs = {}
    if "LocationServicesEnabledIn8.0" in prefs:
        return False
    prefs["LocationServicesEnabledIn8.0"] = True
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".new")
    tmp.write_bytes(plistlib.dumps(prefs, fmt=plistlib.FMT_BINARY))
    os.chmod(tmp, 0o600)
    tmp.replace(path)
    return True


def inbox():
    return DATA / "root/private/var/mobile/Media/iDroidInbox"


def queue_ipa(source, size):
    directory = inbox()
    jobs = DATA / "root/private/var/idroid/install-jobs"
    directory.mkdir(parents=True, exist_ok=True)
    jobs.mkdir(parents=True, exist_ok=True)
    entry = f"{time.time_ns()}-{secrets.token_hex(8)}"
    part = directory / (entry + ".part")
    job = jobs / entry
    part.mkdir(mode=0o700)
    try:
        app, bundle = extract_ipa(source, part)
        # trackedInstall checks for this regular file before writing any receipts.
        with job.open("x") as f:
            f.write(f"{' '.join(app.splitlines())}\n{size}\nwaiting\n")
        part.rename(directory / entry)
    except Exception:
        shutil.rmtree(part, ignore_errors=True)
        job.unlink(missing_ok=True)
        raise

    try:
        fd = os.open(directory / ".wake", os.O_WRONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        try:
            if stat.S_ISFIFO(os.fstat(fd).st_mode):
                os.write(fd, b"x")
        finally:
            os.close(fd)
    except OSError as e:
        # Already published. The daemon scans at startup even without a wake.
        if e.errno not in (errno.ENOENT, errno.ENXIO):
            print(f"[web-panel] cannot wake installer: {e}", flush=True)
    return {"entry": entry, "app": app, "bundle": bundle}


def install_result(entry):
    results = inbox() / ".results"
    try:
        directory = os.open(results, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fd = os.open(entry, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=directory)
        finally:
            os.close(directory)
        with os.fdopen(fd, encoding="utf-8") as receipt:
            state, _, detail = receipt.read(65536).partition("\n")
    except FileNotFoundError:
        return {"state": "pending"}
    return {"state": state, "detail": detail,
            "done": state in ("installed", "invalid", "failed", "restored")}


def _host_matches(url_header: str, host_header: str) -> bool:
    parsed = urlparse(url_header)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return False
    return parsed.netloc.lower() == host_header.strip().lower()


def make_handler(bridge: PanelBridge, battery: Battery, location: "Location" = None):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass

        def _same_origin_ok(self, content_type="application/json") -> bool:
            host = self.headers.get("Host", "").strip()
            if not host:
                return False
            sec_fetch_site = self.headers.get("Sec-Fetch-Site")
            if sec_fetch_site is not None and sec_fetch_site.strip().lower() != "same-origin":
                return False
            origin = self.headers.get("Origin")
            if origin is not None:
                if origin.strip().lower() == "null" or not _host_matches(origin, host):
                    return False
            else:
                referer = self.headers.get("Referer")
                if referer is not None and not _host_matches(referer, host):
                    return False
            ctype = self.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
            if ctype != content_type:
                return False
            return True

        def _json(self, state, status=HTTPStatus.OK):
            payload = json.dumps(state).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_GET(self):
            if self.path in ("/", "/index.html"):
                body = HTML_PAGE.encode("utf-8")
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif re.fullmatch(r"/api/install/[0-9]+-[0-9a-f]{16}", self.path):
                try:
                    self._json(install_result(self.path.rsplit("/", 1)[1]))
                except (OSError, UnicodeError):
                    self._json({"error": "Cannot read receipt"}, HTTPStatus.INTERNAL_SERVER_ERROR)
            elif self.path == "/api/apps":
                self._json({"apps": installed_apps()})
            elif self.path == "/api/battery":
                self._json(battery.snapshot())
            elif self.path == "/api/packages":
                self._json(packages_state())
            elif self.path == "/api/setup":
                path = Path(os.environ.get("IDROID_SETUP_STATUS", "/data/setup.json"))
                try:
                    status = json.loads(path.read_text())
                except (OSError, ValueError):
                    status = {"stage": "boot"}
                with bridge.lock:
                    ready = bridge.connected and bridge.frames > 0
                self._json(dict(status, ready=ready))
            elif self.path == "/api/status":
                with bridge.lock:
                    payload = json.dumps(
                        {
                            "connected": bridge.connected,
                            "power": bridge.power,
                            "width": bridge.width,
                            "height": bridge.height,
                            "frames": bridge.frames,
                        }
                    ).encode("utf-8")
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            elif self.path == "/frame.jpg":
                with bridge.lock:
                    jpg = bridge.jpeg
                if not jpg:
                    self.send_error(HTTPStatus.SERVICE_UNAVAILABLE, "no frame yet")
                    return
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(jpg)))
                self.end_headers()
                self.wfile.write(jpg)
            elif self.path == "/stream.mjpg":
                self.close_connection = True
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Connection", "close")
                self.end_headers()
                last_seq = -1
                try:
                    while True:
                        with bridge.cond:
                            while bridge.frames == last_seq or bridge.jpeg is None:
                                bridge.cond.wait(timeout=2.0)
                            jpg = bridge.jpeg
                            last_seq = bridge.frames
                        self.wfile.write(
                            b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: "
                            + str(len(jpg)).encode()
                            + b"\r\n\r\n"
                            + jpg
                            + b"\r\n"
                        )
                        self.wfile.flush()
                except Exception:
                    pass
            else:
                self.send_error(HTTPStatus.NOT_FOUND)

        def _install(self):
            self.close_connection = True  # An early rejection leaves unread body bytes.
            if not self._same_origin_ok("application/octet-stream"):
                self._json({"error": "Expected same-origin binary upload"}, HTTPStatus.FORBIDDEN)
                return
            lengths = self.headers.get_all("Content-Length", [])
            if (self.headers.get("Transfer-Encoding") or len(lengths) != 1
                    or not re.fullmatch(r"[0-9]{1,20}", lengths[0])):
                self._json({"error": "Expected Content-Length"}, HTTPStatus.LENGTH_REQUIRED)
                return
            size = int(lengths[0])
            if size > MAX_UPLOAD:
                self._json({"error": "IPA exceeds 4 GiB"}, HTTPStatus.REQUEST_ENTITY_TOO_LARGE)
                return
            try:
                with tempfile.TemporaryFile(dir=DATA) as upload:
                    remaining = size
                    while remaining:
                        chunk = self.rfile.read(min(remaining, 1024 * 1024))
                        if not chunk:
                            raise ValueError("Incomplete upload")
                        upload.write(chunk)
                        remaining -= len(chunk)
                    upload.seek(0)
                    result = queue_ipa(upload, size)
            except EncryptedIPA as e:
                self._json({"error": str(e)}, HTTPStatus.BAD_REQUEST)
                return
            except (ValueError, zipfile.BadZipFile, RuntimeError, EOFError, zlib.error,
                    FileExistsError, NotADirectoryError, IsADirectoryError) as e:
                self._json({"error": f"Invalid IPA: {e}"}, HTTPStatus.BAD_REQUEST)
                return
            except OSError as e:
                print(f"[web-panel] install failed: {e}", flush=True)
                self._json({"error": "Cannot stage IPA"}, HTTPStatus.INTERNAL_SERVER_ERROR)
                return
            name = parse_qs(urlparse(self.path).query).get("name", [result["app"]])[0]
            print(f"[web-panel] queued {name!r} as {result['entry']}", flush=True)
            self._json(result)

        def do_POST(self):
            if self.path.partition("?")[0] == "/api/install":
                self._install()
                return
            if not self._same_origin_ok():
                self.send_error(HTTPStatus.FORBIDDEN, "cross-origin or non-JSON control request rejected")
                return
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n) if n > 0 else b"{}"
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                self.send_error(HTTPStatus.BAD_REQUEST)
                return
            if self.path == "/api/battery":
                try:
                    state = battery.update(data)
                except ValueError as e:
                    self.send_error(HTTPStatus.BAD_REQUEST, str(e))
                    return
                except OSError:
                    self.send_error(HTTPStatus.INTERNAL_SERVER_ERROR, "could not save battery settings")
                    return
                self._json(state)
                return
            if self.path == "/api/timezone":
                # A 400 stops the Mac client's retries. Zone data arrives during setup.
                if not (DATA / "root/private/var/.data-volume").is_file():
                    self.send_error(HTTPStatus.SERVICE_UNAVAILABLE, "waiting for iOS")
                    return
                try:
                    changed = set_time_zone(data.get("zone"))
                except ValueError as e:
                    self.send_error(HTTPStatus.BAD_REQUEST, str(e))
                    return
                except OSError:
                    self.send_error(HTTPStatus.INTERNAL_SERVER_ERROR, "could not set the time zone")
                    return
                self._json({"zone": data.get("zone"), "changed": changed,
                            "announced": changed and announce_time_zone()})
                return
            if self.path == "/api/open":
                try:
                    self._json({"opened": open_app(data.get("bundle"))})
                except ValueError as e:
                    self.send_error(HTTPStatus.BAD_REQUEST, str(e))
                return
            if self.path == "/api/uninstall":
                try:
                    bundle = data.get("bundle") if isinstance(data, dict) else None
                    self._json({"queued": uninstall_app(bundle)})
                except ValueError as e:
                    self.send_error(HTTPStatus.BAD_REQUEST, str(e))
                return
            if self.path == "/api/location":
                if location is None:
                    self.send_error(HTTPStatus.NOT_FOUND)
                    return
                try:
                    self._json(location.set(data))
                except ValueError as e:
                    self.send_error(HTTPStatus.BAD_REQUEST, str(e))
                except OSError:
                    self.send_error(HTTPStatus.INTERNAL_SERVER_ERROR, "could not save the location")
                return
            if self.path == "/api/touch":
                bridge.touch(int(data.get("phase", 0)), float(data.get("x", 0.5)), float(data.get("y", 0.5)))
            elif self.path == "/api/key":
                bridge.key(str(data.get("name", "")))
            elif self.path == "/api/swipe":
                bridge.swipe(
                    float(data.get("x0", 0.5)),
                    float(data.get("y0", 0.99)),
                    float(data.get("x1", 0.5)),
                    float(data.get("y1", 0.4)),
                    float(data.get("duration", 0.25)),
                )
            else:
                self.send_error(HTTPStatus.NOT_FOUND)
                return
            self.send_response(HTTPStatus.NO_CONTENT)
            self.send_header("Content-Length", "0")
            self.end_headers()

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--panel-host", default="127.0.0.1")
    ap.add_argument("--panel-port", type=int, default=27042)
    ap.add_argument("--listen-host", default="0.0.0.0")
    ap.add_argument("--listen-port", type=int, default=8080)
    ap.add_argument("--battery-socket")
    ap.add_argument("--battery-state", type=Path)
    args = ap.parse_args()

    battery = Battery(args.battery_state)
    if args.battery_socket:
        threading.Thread(target=battery.feed, args=(args.battery_socket,), daemon=True).start()
    bridge = PanelBridge(args.panel_host, args.panel_port)
    bridge.start()
    location = Location()
    threading.Thread(target=location.watch, daemon=True).start()
    srv = ThreadingHTTPServer((args.listen_host, args.listen_port), make_handler(bridge, battery, location))
    print(f"[web-panel] listening on http://{args.listen_host}:{args.listen_port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
