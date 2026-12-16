# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
import io
import json
import os
import plistlib
import stat
import struct
import sys
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path
from unittest.mock import Mock, patch

from setup_status import publish

spec = importlib.util.spec_from_file_location("web_panel", Path(__file__).with_name("web-panel.py"))
panel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(panel)


def ipa(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for name, value in files.items():
            info = zipfile.ZipInfo(name)
            info.external_attr = (stat.S_IFLNK | 0o777 if isinstance(value, str) else 0o755) << 16
            archive.writestr(info, value)
    data.seek(0)
    return data


class SetupTests(unittest.TestCase):
    def test_download_progress(self):
        spec = importlib.util.spec_from_file_location("fetch", Path(__file__).with_name("fetch-firmware.py"))
        fetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fetch)
        plan = [
            dict(name="Firmware/tree", basename="tree", usize=8, csize=4),
            dict(name="system", basename="system", usize=6, csize=6, method=0,
                 data=100, crc=zlib.crc32(b"abcdef")),
        ]
        response = io.BytesIO(b"cdef")
        response.status = 206
        response.headers = {"Content-Range": "bytes 102-105/200"}
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "tree").write_bytes(b"expanded")
            Path(tmp, "system.part").write_bytes(b"ab")
            with (
                patch.object(sys, "argv", ["fetch", "--out", tmp]),
                patch.object(fetch, "parse_zip_plan", return_value=plan),
                patch.object(fetch.urllib.request, "urlopen", return_value=response) as request,
                patch.object(fetch.time, "monotonic", return_value=1.0),
                patch.object(fetch, "publish") as report,
                patch("builtins.print"),
            ):
                self.assertEqual(fetch.main(), 0)
            self.assertEqual(request.call_args.args[0].get_header("Range"), "bytes=102-105")
            self.assertEqual(Path(tmp, "system").read_bytes(), b"abcdef")
            self.assertEqual([call.kwargs for call in report.call_args_list], [
                dict(done=4, total=10, detail="Firmware/tree"),
                dict(done=10, total=10, detail="system"),
            ])

    def test_tail_range_is_explicit(self):
        spec = importlib.util.spec_from_file_location("fetch", Path(__file__).with_name("fetch-firmware.py"))
        fetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fetch)
        probe = io.BytesIO(b"P")
        probe.status = 206
        probe.headers = {"Content-Range": "bytes 0-0/1000"}
        tail = io.BytesIO(b"Z" * 10)
        tail.status = 206
        tail.headers = {"Content-Range": "bytes 990-999/1000"}
        with patch.object(fetch.urllib.request, "urlopen", side_effect=[probe, tail]) as request:
            data = fetch.http_range("https://example.invalid/os.ipsw", 0, tail=10)
        self.assertEqual(data, b"Z" * 10)
        ranges = [call.args[0].get_header("Range") for call in request.call_args_list]
        self.assertEqual(ranges, ["bytes=0-0", "bytes=990-999"])

    def test_setup(self):
        bridge = panel.PanelBridge("127.0.0.1", 27042)
        handler = panel.make_handler(bridge, None)

        def get():
            sock = Mock()
            sock.makefile.return_value = io.BytesIO(b"GET /api/setup HTTP/1.0\r\n\r\n")
            handler(sock, ("127.0.0.1", 1234), None)
            response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
            self.assertTrue(response.startswith(b"HTTP/1.1 200"))
            return json.loads(response.split(b"\r\n\r\n", 1)[1])

        with tempfile.TemporaryDirectory() as tmp, patch.dict(
            os.environ, IDROID_SETUP_STATUS=str(Path(tmp) / "setup.json")
        ):
            self.assertEqual(get(), {"stage": "boot", "ready": False})
            progress = dict(done=5_000_000_000, total=10_000_000_000, detail="system")
            publish("download", "iPhone14,7", True, **progress)
            self.assertEqual(get(), dict(progress, stage="download", device="iPhone14,7",
                                         firstRun=True, ready=False))
            publish("boot", "iPhone14,7", False)
            bridge.connected = True
            self.assertFalse(get()["ready"])
            bridge.frames = 1
            self.assertEqual(get(), dict(stage="boot", device="iPhone14,7", firstRun=False, ready=True))
            bridge.connected = False
            self.assertFalse(get()["ready"])


def macho(cryptid):
    """Synthetic mach_header_64 followed by LC_ENCRYPTION_INFO_64."""
    header = struct.pack("<8I", 0xFEEDFACF, 0x100000C, 0, 2, 1, 24, 0, 0)
    return header + struct.pack("<6I", 0x2C, 24, 0, 0, cryptid, 0)


def macho32(cryptid):
    header = struct.pack("<7I", 0xFEEDFACE, 12, 0, 2, 1, 20, 0)
    return header + struct.pack("<5I", 0x21, 20, 0, 0, cryptid)


def fat_macho(first, second, wide=False):
    """Wrap two synthetic slices in a big-endian universal header."""
    fmt = ">IIQQ8x" if wide else ">IIII4x"
    offset = 8 + 2 * struct.calcsize(fmt)
    header = struct.pack(">II", 0xCAFEBABF if wide else 0xCAFEBABE, 2)
    header += struct.pack(fmt, 12, 0, offset, len(first))
    header += struct.pack(fmt, 0x100000C, 0, offset + len(first), len(second))
    return header + first + second


class InstallTests(unittest.TestCase):
    encrypted_message = ("This app is encrypted by the App Store and cannot run in Carryseed. "
                         "Install an unencrypted (decrypted or self-built) .ipa.")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)
        self.app = self.out / "Payload/X.app"

    def test_extract(self):
        data = ipa({
            "Payload/X.app/Info.plist": plistlib.dumps({"CFBundleIdentifier": "dev.test.x"},
                                                      fmt=plistlib.FMT_BINARY),
            "Payload/X.app/X": b"binary",
            "Payload/X.app/sub/link": "../X",
            "Payload/._X.app": b"",
            "Payload/X.app/__MACOSX/file": b"",
            "ignored": b"",
        })
        self.assertEqual(panel.extract_ipa(data, self.out), ("X.app", "dev.test.x"))
        self.assertEqual((self.app / "X").stat().st_mode & 0o777, 0o755)
        self.assertTrue((self.app / "sub/link").is_symlink())
        self.assertEqual((self.app / "sub/link").read_bytes(), b"binary")
        self.assertFalse((self.app / "__MACOSX").exists())
        self.assertFalse((self.out / "ignored").exists())

    def test_encrypted_main(self):
        data = ipa({"Payload/X.app/Info.plist": plistlib.dumps({"CFBundleExecutable": "Runner"}),
                    "Payload/X.app/Runner": macho(1)})
        with self.assertRaises(panel.EncryptedIPA) as error:
            panel.extract_ipa(data, self.out)
        self.assertEqual(str(error.exception), self.encrypted_message)

    def test_encrypted_nested_code(self):
        for path in ("Frameworks/X.framework/X", "PlugIns/Widget.appex/Widget"):
            with self.subTest(path=path):
                data = ipa({"Payload/X.app/X": macho(0), "Payload/X.app/" + path: macho(1)})
                with self.assertRaises(panel.EncryptedIPA) as error:
                    panel.extract_ipa(data, self.out / path)
                self.assertEqual(str(error.exception), self.encrypted_message + " Encrypted: " + path)

    def test_encrypted_fat_slice(self):
        for wide in (False, True):
            with self.subTest(wide=wide), self.assertRaises(panel.EncryptedIPA):
                binary = fat_macho(macho32(0), macho(1), wide)
                panel.extract_ipa(ipa({"Payload/X.app/X": binary}), self.out / str(wide))

    def test_encrypted_32_bit(self):
        with self.assertRaises(panel.EncryptedIPA):
            panel.extract_ipa(ipa({"Payload/X.app/X": macho32(1)}), self.out)

    def test_truncated_macho(self):
        # The next slice's magic must not be read as the missing cryptid.
        short = fat_macho(macho32(0)[:-4], macho(0), wide=True)
        data = ipa({"Payload/X.app/X": macho(1)[:-1],
                    "Payload/X.app/Frameworks/bad": b"garbage",
                    "Payload/X.app/Frameworks/short": short,
                    "Payload/X.app/Frameworks/past-end": fat_macho(macho32(0), macho(1))[:-1]})
        self.assertEqual(panel.extract_ipa(data, self.out), ("X.app", None))

    def test_encrypted_upload(self):
        body = ipa({"Payload/X.app/X": macho(1)}).getvalue()
        sock = Mock()
        sock.makefile.return_value = io.BytesIO(
            b"POST /api/install HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\n"
            + f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        with patch.object(panel, "DATA", self.out):
            panel.make_handler(None, None)(sock, ("127.0.0.1", 1234), None)
            self.assertEqual(list(panel.inbox().iterdir()), [])
        response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
        self.assertTrue(response.startswith(b"HTTP/1.1 400"))
        self.assertEqual(json.loads(response.split(b"\r\n\r\n", 1)[1]), {"error": self.encrypted_message})

    def test_tracked_install(self):
        data = ipa({"Payload/X.app/Info.plist": plistlib.dumps({"CFBundleIdentifier": "dev.test.x"}),
                    "Payload/X.app/X": macho(0)})
        with patch.object(panel, "DATA", self.out):
            inbox = panel.inbox()
            inbox.mkdir(parents=True)
            os.mkfifo(inbox / ".wake")  # No reader until the guest boots.
            job = panel.queue_ipa(data, len(data.getvalue()))
            entry = job["entry"]
            self.assertEqual(job["bundle"], "dev.test.x")
            self.assertTrue((inbox / entry / "Payload/X.app").is_dir())
            self.assertTrue((self.out / "root/private/var/idroid/install-jobs" / entry).is_file())
            self.assertEqual(panel.install_result(entry), {"state": "pending"})
            receipt = inbox / ".results" / entry
            receipt.parent.mkdir()
            receipt.write_text("registering\n")
            self.assertFalse(panel.install_result(entry)["done"])
            receipt.write_text("invalid\nfirst\nsecond")
            self.assertEqual(panel.install_result(entry),
                             {"state": "invalid", "detail": "first\nsecond", "done": True})

    def test_traversal(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"Payload/X.app/X": b"", "Payload/../../bad": b""}), self.out)

    def test_unsafe_links(self):
        data = ipa({"Payload/X.app/X": b"", "Payload/X.app/abs": "/etc/passwd",
                    "Payload/X.app/chain": "escape", "Payload/X.app/escape": "../outside",
                    "Payload/outside": b""})
        panel.extract_ipa(data, self.out)
        self.assertEqual(list(self.app.iterdir()), [self.app / "X"])

    def test_two_apps(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"Payload/X.app/X": b"", "Payload/Y.app/Y": b""}), self.out)

    def test_no_payload(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"X.app/X": b""}), self.out)



class TimeZoneTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "root"
        (self.root / "usr/share/zoneinfo.default/Europe").mkdir(parents=True)
        (self.root / "usr/share/zoneinfo.default/Europe/Paris").write_bytes(b"TZif")
        for d in ("private/var/db/timezone", "private/etc"):
            (self.root / d).mkdir(parents=True)
        (self.root / "private/var/db/timezone/localtime").symlink_to("/var/db/timezone/zoneinfo/UTC")
        self.saved = Path(self.tmp.name) / "timezone"

    def tearDown(self):
        self.tmp.cleanup()

    def test_sets_both_links_and_saves(self):
        self.assertTrue(panel.set_time_zone("Europe/Paris", self.root, self.saved))
        for link in ("private/var/db/timezone/localtime", "private/etc/localtime"):
            self.assertEqual(os.readlink(self.root / link), "/var/db/timezone/zoneinfo/Europe/Paris")
        self.assertEqual(self.saved.read_text(), "Europe/Paris\n")
        self.assertFalse(panel.set_time_zone("Europe/Paris", self.root, self.saved))

    def test_rejects_unknown_and_bad_names(self):
        for zone in ("Mars/Olympus", "../etc", "Europe/../../x", "", None, "a b"):
            with self.assertRaises(ValueError):
                panel.set_time_zone(zone, self.root, self.saved)
        self.assertFalse(self.saved.exists())

    def test_no_reader_is_not_announced(self):
        fifo = Path(self.tmp.name) / "fifo"
        os.mkfifo(fifo)
        self.assertFalse(panel.announce_time_zone(fifo))

class OpenAppTests(unittest.TestCase):
    def test_writes_one_line_to_a_reader(self):
        with tempfile.TemporaryDirectory() as d:
            fifo = Path(d) / "fifo"
            os.mkfifo(fifo)
            self.assertFalse(panel.open_app("com.apple.calculator", fifo))
            r = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            try:
                self.assertTrue(panel.open_app("com.apple.calculator", fifo))
                self.assertEqual(os.read(r, 100), b"com.apple.calculator\n")
            finally:
                os.close(r)

    def test_rejects_other_lines(self):
        for bundle in ("", "-timezone", "-location 1 2 3", "a\nb", "a b", None, 3, "x" * 201):
            with self.assertRaises(ValueError):
                panel.open_app(bundle, "/nonexistent")


class InstalledAppTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "root"
        self.apps = self.root / "private/var/containers/Bundle/Application"
        self.fifo = Path(temp.name) / "fifo"
        os.mkfifo(self.fifo)

    def add_app(self, path, bundle, fmt=plistlib.FMT_XML, **fields):
        app = self.apps / path
        app.mkdir(parents=True)
        info = dict(CFBundleIdentifier=bundle, **fields)
        (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=fmt))
        return app

    def test_installed_apps(self):
        self.assertEqual(panel.installed_apps(self.root), [])
        app = self.add_app("A/X.app", "com.example.app", plistlib.FMT_BINARY,
                           CFBundleDisplayName="Zulu", CFBundleName="X",
                           CFBundleShortVersionString="1.2", CFBundleVersion="42")
        self.add_app("B/Y.app", "com.example.y", CFBundleName="alpha", CFBundleVersion=3)
        self.add_app("C/One.app", "com.example.one")
        self.add_app("C/Two.app", "com.example.two")
        (self.apps / "D").symlink_to(app.parent)
        (self.apps / "E/Broken.app").mkdir(parents=True)
        (self.apps / "E/Broken.app/Info.plist").write_bytes(b"broken")
        (self.apps / "F").mkdir()
        (self.apps / "F/Link.app").symlink_to(app)
        (self.apps / "G/Link.app").mkdir(parents=True)
        (self.apps / "G/Link.app/Info.plist").symlink_to(app / "Info.plist")
        self.add_app("H/Large.app", "com.example.large", extra="x" * (1024 * 1024))
        self.add_app("I/Invalid.app", 123)
        self.assertEqual(panel.installed_apps(self.root), [
            dict(bundle="com.example.y", name="alpha", version="", build=""),
            dict(bundle="com.example.app", name="Zulu", version="1.2", build="42"),
        ])

    def test_uninstall(self):
        self.add_app("A/Example.app", "com.example.app")
        self.assertEqual(panel.installed_apps(self.root)[0]["name"], "Example")
        self.assertFalse(panel.uninstall_app("com.example.app", self.fifo, self.root))
        r = os.open(self.fifo, os.O_RDONLY | os.O_NONBLOCK)
        try:
            self.assertTrue(panel.uninstall_app("com.example.app", self.fifo, self.root))
            self.assertEqual(os.read(r, 100), b"-uninstall com.example.app\n")
        finally:
            os.close(r)

    def test_rejects_uninstall(self):
        self.add_app(self.root / "Applications/System.app", "com.apple.system")
        self.apps.parent.parent.mkdir(parents=True)
        self.apps.parent.symlink_to(self.root / "Applications")
        self.add_app(self.root / "Applications/Application/A/System.app", "com.apple.system")
        with self.assertRaisesRegex(ValueError, "not an installed app"):
            panel.uninstall_app("com.apple.system", self.fifo, self.root)
        for bundle in ("", "-timezone", "a\nb", "a b", None, 3, "x" * 201):
            with self.assertRaisesRegex(ValueError, "expected a bundle identifier"):
                panel.uninstall_app(bundle, self.fifo, self.root)

    def test_app_routes(self):
        self.add_app("A/Example.app", "com.example.app")
        handler = panel.make_handler(None, None)

        def request(route, status, bundle=None, origin="localhost"):
            body = json.dumps({"bundle": bundle}).encode() if bundle else b""
            sock = Mock()
            sock.makefile.return_value = io.BytesIO(
                f"{route} HTTP/1.0\r\nHost: localhost\r\nOrigin: http://{origin}\r\n"
                f"Content-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
            handler(sock, ("127.0.0.1", 1234), None)
            response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
            self.assertTrue(response.startswith(f"HTTP/1.1 {status} ".encode()))
            if status == 200:
                return json.loads(response.split(b"\r\n\r\n", 1)[1])

        with patch.object(panel, "DATA", self.root.parent):
            self.assertEqual(request("GET /api/apps", 200), {"apps": panel.installed_apps(self.root)})
            self.assertEqual(request("POST /api/uninstall", 200, "com.example.app"), {"queued": False})
            request("POST /api/uninstall", 400, "com.example.unknown")
            request("POST /api/uninstall", 403, "com.example.app", "other.example")


class LocationTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = Path(self.dir.name)
        self.ready = d / "home-ready"
        self.fifo = d / "open-app.fifo"
        os.mkfifo(self.fifo)
        self.location = panel.Location(d / "location", self.fifo, self.ready)

    def tearDown(self):
        self.dir.cleanup()

    def reader(self):
        return os.open(self.fifo, os.O_RDONLY | os.O_NONBLOCK)

    def test_parse(self):
        self.assertEqual(panel.Location.parse({"latitude": -33.86, "longitude": 151.2, "accuracy": 20}),
                         {"latitude": -33.86, "longitude": 151.2, "accuracy": 20.0})
        self.assertIsNone(panel.Location.parse({"off": True}))
        for bad in ({"latitude": 91, "longitude": 0}, {"latitude": 0}, {"latitude": "x", "longitude": 1},
                    {"latitude": 0, "longitude": 0, "accuracy": 0}, []):
            with self.assertRaises(ValueError):
                panel.Location.parse(bad)
        self.assertEqual(panel.Location.line(None), b"-location off\n")
        self.assertEqual(panel.Location.line({"latitude": 1.5, "longitude": -2, "accuracy": 10}),
                         b"-location 1.5000000 -2.0000000 10.0\n")

    def test_saved_without_guest(self):
        result = self.location.set({"latitude": 10, "longitude": 20})
        self.assertFalse(result["delivered"])
        self.assertEqual(json.loads((Path(self.dir.name) / "location").read_text())["latitude"], 10)

    def test_given_once_per_boot(self):
        fd = self.reader()
        try:
            self.ready.write_text("1")
            self.assertTrue(self.location.set({"latitude": 10, "longitude": 20, "accuracy": 5})["delivered"])
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
            boot = self.location._boot()
            self.assertEqual(self.location.given, boot)
            # A new boot makes home-ready anew: the watcher gives the saved position again.
            self.ready.unlink()
            self.ready.write_text("2")
            os.utime(self.ready, ns=(1, 1))
            with patch.object(panel.time, "sleep", side_effect=StopIteration):
                with self.assertRaises(StopIteration):
                    self.location.watch()
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
        finally:
            os.close(fd)

    def test_enable_location_services(self):
        root = Path(self.dir.name) / "root"
        path = root / "private/var/mobile/Library/Preferences/com.apple.locationd.plist"
        self.assertTrue(panel.enable_location_services(root))
        self.assertTrue(plistlib.loads(path.read_bytes())["LocationServicesEnabledIn8.0"])
        path.write_bytes(plistlib.dumps({"LocationServicesEnabledIn8.0": False, "Other": 1}))
        self.assertFalse(panel.enable_location_services(root))
        self.assertFalse(plistlib.loads(path.read_bytes())["LocationServicesEnabledIn8.0"])


if __name__ == "__main__":
    unittest.main()
