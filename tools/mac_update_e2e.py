"""Run real Sparkle/XPC transactions on a macOS runner, outside the shipping build."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import secrets
import subprocess as sp
import tempfile
import threading
import time

from mac_feed import ZIP, XML, feed

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "macos/Runner"
TARGET = "v0.1.0-preview-10"


def run(*cmd, **kwargs):
    sp.run(cmd, check=True, **kwargs)


class Endpoint(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/event/"):
            self.server.events.append(self.path.split("/")[-1])
            payload = b"ok"
        elif self.path in self.server.assets:
            payload = self.server.assets[self.path]
            self.server.requested.add(self.path)
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/xml" if self.path.endswith(".xml") else "application/octet-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, fmt, *args):
        pass


def framework(work):
    spec = json.loads((ROOT / "macos/Sparkle.podspec.json").read_text())
    bundle = work / "sparkle.zip"
    run("curl", "--fail", "--silent", "--show-error", "--location", "--retry", "3",
        "--proto", "=https", spec["source"]["http"], "-o", bundle)
    assert hashlib.sha256(bundle.read_bytes()).hexdigest() == spec["source"]["sha256"]
    run("ditto", "-x", "-k", bundle, work / "sparkle")
    folder = work / "sparkle/Sparkle.xcframework/macos-arm64_x86_64"
    for build in (41, 42):
        run("xcrun", "clang", "-fobjc-arc", "-fmodules", "-mmacosx-version-min=13.0",
            "-I", RUNNER, "-F", folder, "-framework", "Cocoa", "-framework", "Security",
            "-framework", "Sparkle", "-Wl,-rpath,@executable_path/../Frameworks",
            "-DBUILD=" + str(build), RUNNER / "RDUpdater.m", ROOT / "tools/mac_fixture.m",
            "-o", work / str(build))
    return folder / "Sparkle.framework"


def application(work, fw, folder, app_id, build, key, mode, origin, size):
    app = folder / "Fixture.app"
    contents = app / "Contents"
    binary = contents / "MacOS/Fixture"
    binary.parent.mkdir(parents=True)
    run("ditto", work / str(build), binary)
    run("ditto", fw, contents / "Frameworks/Sparkle.framework")
    config = plistlib.loads((RUNNER / "Info.plist").read_bytes())
    info = {k: v for k, v in config.items() if k.startswith("SU")}
    info.update(CFBundleExecutable="Fixture", CFBundleName="Fixture", CFBundleIdentifier=app_id,
                CFBundlePackageType="APPL", CFBundleVersion=str(build), CFBundleShortVersionString="0.1.0",
                RDReleaseTag="v0.1.0-preview.9" if build == 41 else TARGET,
                SUPublicEDKey=key, TestMode=mode, TestOrigin=origin, TestSize=size,
                NSAppTransportSecurity={"NSAllowsLocalNetworking": True})
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    entitlements = (RUNNER / "Release.entitlements").read_text().replace("$(PRODUCT_BUNDLE_IDENTIFIER)", app_id)
    ent = folder / "app.entitlements"
    ent.write_text(entitlements)
    run("codesign", "--force", "--sign", "-", "--entitlements", ent, app)
    run("codesign", "--verify", "--strict", "--deep", app)
    return app


def exercise(work, fw, mode):
    root = work / mode
    root.mkdir()
    identifier = "dev.releasedeck.test.a" + secrets.token_hex(6)
    # A single-use seed is piped to sign_update. Never touch a login keychain
    # or put key material in argv, logs, the checkout or a retained archive.
    keys = sp.check_output(["xcrun", "swift", "-e", """
import CryptoKit
import Foundation
let k = Curve25519.Signing.PrivateKey()
print(k.rawRepresentation.base64EncodedString())
print(k.publicKey.rawRepresentation.base64EncodedString())
"""]).splitlines()
    assert len(keys) == 2 and len(base64.b64decode(keys[0])) == 32

    def sign(*args):
        return sp.check_output([work / "sparkle/bin/sign_update", "--ed-key-file", "-", *args],
                               input=keys[0] + b"\n", stderr=sp.STDOUT).decode().strip()

    with ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
        origin = f"http://127.0.0.1:{server.server_port}/"
        next_app = application(work, fw, root / "new", identifier, 42, keys[1].decode(), mode, origin, 0)
        archive, xml = root / ZIP, root / XML
        run("ditto", "-c", "-k", "--keepParent", next_app, archive)
        # Do not leave Launch Services a second runnable copy.
        next_app.rename(next_app.with_suffix(".source"))
        size = archive.stat().st_size
        signature = sign("-p", archive)
        sign("--verify", archive, signature)
        xml.write_bytes(feed(origin, TARGET, 40 if mode == "older" else 42, size, signature))
        sign(xml)
        sign("--verify", xml)
        package, manifest = archive.read_bytes(), xml.read_bytes()
        if mode == "bad-feed":
            manifest = manifest.replace(b"<title>ReleaseDeck</title>", b"<title>ReleaseFake</title>")
            assert manifest != xml.read_bytes()
        if mode == "bad-zip":
            package = bytes([package[0] ^ 1]) + package[1:]
        prefix = "/" + TARGET + "/"
        server.assets = {prefix + ZIP: package, prefix + XML: manifest}
        server.events, server.requested = [], set()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        app = application(work, fw, root / "installed", identifier, 41, keys[1].decode(), mode, origin, size)
        binary = app / "Contents/MacOS/Fixture"
        original = binary.read_bytes()
        print(f"Running {mode} (uid {os.getuid()})", flush=True)
        with sp.Popen([binary]) as proc:
            try:
                proc.wait(timeout=65)
            finally:
                if proc.poll() is None:
                    proc.terminate()
        assert proc.returncode == 0, proc.returncode
        success = mode in ("restart", "quit")
        if success:
            until = time.monotonic() + 45
            while time.monotonic() < until:
                if binary.exists() and binary.read_bytes() != original and (
                        mode == "quit" or "relaunched" in server.events):
                    break
                time.sleep(0.3)
            if mode == "quit" and binary.exists() and binary.read_bytes() != original:
                # User opens the newly installed application after a normal exit.
                time.sleep(2)
                assert "relaunched" not in server.events
                run(binary, timeout=15)
        else:
            time.sleep(2)
        server.shutdown()
        print(mode, server.events, sorted(server.requested), flush=True)
        assert "guarded" in server.events and prefix + XML in server.requested
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        assert info["CFBundleVersion"] == ("42" if success else "41")
        assert (binary.read_bytes() != original) == success
        if success:
            assert "prepared" in server.events and "relaunched" in server.events
        elif mode == "cancel":
            assert "prepared" in server.events and "cancelled" in server.events
        else:
            assert "prepared" not in server.events and "relaunched" not in server.events
            assert (prefix + ZIP in server.requested) == (mode == "bad-zip")
            assert set(server.events) & {"rejected", "incompatible", "failed"}
        run("codesign", "--verify", "--strict", "--deep", app)
        print("PASS", mode, info["CFBundleVersion"], flush=True)


if __name__ == "__main__":
    if os.getuid() == 0 or not __debug__:
        raise SystemExit("Run the verification as an unprivileged user with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="rd-sparkle-", dir=Path.home()) as tmp:
        work = Path(tmp)
        fw = framework(work)
        for case in ("older", "bad-feed", "bad-zip", "restart", "quit", "cancel"):
            exercise(work, fw, case)
