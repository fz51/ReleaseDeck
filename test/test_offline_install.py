"""Only temporary homes, locally built zipapps, no SSH or live services."""

import hashlib
import json
import os
from pathlib import Path
import secrets
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile


def encode(data):
    return json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(data):
    return sha(encode(data))


HERE = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform.startswith("linux") and os.geteuid() != 0,
                     "普通 Linux 账号专用离线安装测试")
class OfflineRelease(unittest.TestCase):
    def setUp(self):
        import pwd
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cwd = Path(self.tmp.name)
        self.home = self.cwd / "home"
        self.home.mkdir(mode=0o700)
        self.script = self.cwd / "checked.pyz"
        self.builder = [sys.executable, "-I", str(HERE / "tools/offline/build.py")]
        self.env = dict(HOME=str(self.home), PATH="/usr/bin:/bin", LANG="C.UTF-8")
        self.build(self.script)
        self.user = pwd.getpwuid(os.geteuid()).pw_name
        self.scope = "生产 · 华北"
        self.payload = self.cwd / "release.rdbundle"
        self.ticket = self.cwd / "plan.json"
        self.issue("v1")

    def build(self, path):
        subprocess.run(self.builder + [str(path)], cwd=self.cwd, env=self.env, check=True,
                       capture_output=True, timeout=10)

    def issue(self, version, *, bad_zip=False, keep_api=False):
        manifest = dict(schema=1, project="商品", projectId="a" * 32, version=version, items=[])
        self.plan = dict(schema="ReleaseDeck.offline.v1", id=secrets.token_hex(16),
                         project=manifest["project"], projectId=manifest["projectId"],
                         stage="生产", stageId="d" * 32, site="华北", siteId="f" * 32,
                         protected=True, user=self.user, address="isolated.test:22", steps=[])
        payload = b""
        for i, name in enumerate(("api", "web", "edge")):
            v = "v1" if not i and keep_api else version
            data = (name + v).encode()
            payload += data
            manifest["items"].append(dict(name=name, fileName="main.zip" if i == 1 and bad_zip else "main",
                                          version=v, sha256=sha(data), size=len(data),
                                          dependsOn=[] if not i else [manifest["items"][-1]["name"]],
                                          compatibility="服务兼容检查", template="static"))
            self.plan["steps"].append(dict(name=name, instance="", instanceId=digest(["instance", name]),
                                           target=digest(["商品", "生产", name]), template="static",
                                           root="~/isolated/" + name, unit="", healthUrl="", verifyVersion=False))
        header = encode(manifest)
        self.payload.write_bytes(b"RDB1" + struct.pack(">I", len(header)) +
                                 hashlib.sha256(header).digest() + header + payload)
        self.plan["manifest"] = sha(header)
        self.sign_plan()

    def sign_plan(self):
        # This is the public plan digest. It grants no publisher identity.
        rows = [self.plan[k] for k in ("manifest", "stageId", "siteId")]
        for s in self.plan["steps"]:
            rows.append([s["target"], self.plan["address"], s["root"], s["unit"], s["healthUrl"]]
                        + ([True] if s["verifyVersion"] else []))
        self.plan["plan"] = digest(rows)

    def call_cli(self, action, success=True, *, review=None, confirm=None, fingerprint=None, raw=None):
        blob = raw if raw is not None else encode(self.plan)
        self.ticket.write_bytes(blob)
        command = [sys.executable, "-I", str(self.script), action,
                   "--plan", str(self.ticket), "--bundle", str(self.payload),
                   "--sha256", fingerprint or sha(blob)]
        if review is not None:
            command += ["--review", review, "--confirm", confirm or self.scope]
        p = subprocess.run(command, cwd=self.cwd, env=self.env, capture_output=True, timeout=15)
        self.assertEqual(p.stderr, b"")
        data = json.loads(p.stdout)
        self.assertIs(data["ok"], success, data)
        self.assertEqual(p.returncode, 0 if success else 1, data)
        return data

    def apply(self):
        preview = self.call_cli("preflight")
        return self.call_cli("deploy", review=preview["review"])

    def state(self, name):
        return (self.home / "isolated" / name / ".releasedeck.json").read_bytes()

    def test_tool_is_reproducible_pins_runner_and_does_not_overwrite(self):
        other = self.cwd / "another.pyz"
        self.build(other)
        self.assertEqual(other.read_bytes(), self.script.read_bytes())
        with zipfile.ZipFile(other) as z:
            self.assertEqual(z.read("runner.py"), (HERE / "assets/runner.py").read_bytes())
        with self.assertRaises(subprocess.CalledProcessError):
            self.build(other)
        self.assertEqual(other.read_bytes(), self.script.read_bytes())

    def test_reject_wrong_operator_unsafe_paths_units_addresses_and_stale_plan(self):
        for key, value in [("user", "other-test-operator"), ("protected", False), ("extra", "secret")]:
            self.issue("v1")
            self.plan[key] = value
            self.call_cli("preflight", False)
        for field, value in [("root", "~/../a"), ("root", "~/isolated/web/inside"),
                             ("root", "~/.releasedeck-inbox/b"), ("root", "~/bad\npath"),
                             ("unit", "--help"), ("healthUrl", "http://server.test:8/health"),
                             ("healthUrl", "http://127.0.0.1:8080/../private"),
                             ("verifyVersion", True), ("template", "shell")]:
            with self.subTest(field=field, value=value):
                self.issue("v1")
                self.plan["steps"][0][field] = value
                self.sign_plan()
                self.call_cli("preflight", False)
        self.issue("v1")
        self.plan["steps"].reverse()
        self.sign_plan()
        self.call_cli("preflight", False)
        self.issue("v1")
        self.plan["steps"][0]["root"] = "~/different"
        self.call_cli("preflight", False)
        self.call_cli("preflight", False, raw=b'{"id":"extra",' + encode(self.plan)[1:])
        self.assertEqual(list(self.home.iterdir()), [])

    def test_no_write_on_digest_preview_or_confirmation_mismatch(self):
        self.call_cli("preflight", False, fingerprint="0" * 64)
        result = self.call_cli("preflight")
        self.assertEqual([s["state"] for s in result["steps"]], ["ready"] * 3)
        self.call_cli("deploy", False)
        self.call_cli("deploy", False, review="0" * 64)
        self.call_cli("deploy", False, review=result["review"], confirm="生产")
        self.payload.write_bytes(self.payload.read_bytes() + b"!")
        self.call_cli("deploy", False, review=result["review"])
        self.assertEqual(list(self.home.iterdir()), [])

    def test_home_or_inbox_links_block_installation(self):
        outside = self.cwd / "outside"
        outside.mkdir(mode=0o700)
        for name in ["isolated", ".releasedeck-inbox"]:
            link = self.home / name
            link.symlink_to(outside)
            self.call_cli("preflight", False)
            link.unlink()
        self.assertEqual(list(outside.iterdir()), [])

    def test_exact_reverse_rollback_preserves_unrelated_files_and_rejects_replay(self):
        self.apply()
        self.call_cli("rollback-preview", False)
        self.issue("v2")
        result = self.apply()
        self.assertEqual([s["state"] for s in result["steps"]], ["changed"] * 3)
        self.call_cli("preflight", False)
        release = self.call_cli("rollback-preview")
        self.assertEqual(release["order"], result["order"][::-1])
        self.call_cli("rollback", False, review=release["review"], confirm="生产")
        self.assertTrue(all(s["current"] == "v2" for s in self.call_cli("status")["steps"]))
        self.call_cli("rollback", review=release["review"])
        self.assertTrue(all(s["current"] == "v1" and s["state"] == "rolled_back"
                            for s in self.call_cli("status")["steps"]))
        self.call_cli("rollback", False, review=release["review"])
        self.assertEqual(list((self.home / ".releasedeck-inbox").iterdir()), [])

    def test_aba_previous_review_cannot_be_reused_after_another_batch(self):
        self.apply()
        self.issue("v3")
        early = self.call_cli("preflight")["review"]
        original = self.plan, self.payload.read_bytes()
        self.issue("v2")
        self.apply()
        review = self.call_cli("rollback-preview")["review"]
        self.call_cli("rollback", review=review)
        self.plan, payload = original
        self.payload.write_bytes(payload)
        snapshot = self.state("api")
        self.call_cli("deploy", False, review=early)
        self.assertEqual(self.state("api"), snapshot)
        self.assertNotEqual(early, self.call_cli("preflight")["review"])

    def test_partial_failure_stops_and_never_rolls_back_an_unexecuted_instance(self):
        self.apply()
        last = self.state("edge")
        self.issue("v2", bad_zip=True)
        review = self.call_cli("preflight")["review"]
        stopped = self.call_cli("deploy", False, review=review)
        self.assertEqual([s["state"] for s in stopped["steps"]], ["changed", "failed", "not_run"])
        self.assertEqual(self.call_cli("status")["outcome"], "partial")
        reverse = self.call_cli("rollback-preview")
        self.assertEqual(reverse["order"], [self.plan["steps"][0]["target"]])
        self.call_cli("rollback", review=reverse["review"])
        self.assertEqual(self.state("edge"), last)
        self.assertEqual(list((self.home / ".releasedeck-inbox").iterdir()), [])

    def test_forged_previous_files_stop_entire_rollback_before_first_step(self):
        self.apply()
        self.issue("v2")
        self.apply()
        review = self.call_cli("rollback-preview")["review"]
        previous = self.home / "isolated/api/releases/v1/main"
        previous.write_bytes(b"changed-after-preview")
        last = self.state("edge")
        self.call_cli("rollback", False, review=review)
        self.assertEqual(self.state("edge"), last)
        self.assertTrue(all(s["current"] == "v2" for s in self.call_cli("status")["steps"]))

    def test_identical_package_is_an_explicit_noop(self):
        self.apply()
        previous = self.state("api")
        self.issue("v1")
        result = self.call_cli("preflight")
        self.assertEqual(result["order"], [])
        self.assertEqual([s["state"] for s in result["steps"]], ["unchanged"] * 3)
        self.call_cli("deploy", review=result["review"])
        self.assertEqual(self.state("api"), previous)

    def test_status_does_not_trust_a_recorded_hash_for_skipped_instances(self):
        self.apply()
        self.issue("v1")
        record = self.call_cli("status")
        self.assertEqual(record["outcome"], "unchanged")
        (self.home / "isolated/web/current/main").write_bytes(b"drift")
        report = self.call_cli("status", False)
        self.assertEqual(report["steps"][1]["state"], "pending")
        self.assertEqual(report["outcome"], "unverified")

    def test_transitive_unchanged_dependency_is_verified_before_last_dispatch(self):
        from http.server import BaseHTTPRequestHandler, HTTPServer
        import threading

        root = self.home / "isolated"

        class Check(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                if (root / "web/current").resolve().name == "v2":
                    (root / "api/current/main").write_bytes(b"changed-on-site")
                self.send_response(200)
                self.end_headers()

        with HTTPServer(("127.0.0.1", 0), Check) as server:
            loop = threading.Thread(target=server.serve_forever, daemon=True)
            loop.start()
            try:
                web = "http://127.0.0.1:%d/health" % server.server_port
                self.plan["steps"][1]["healthUrl"] = web
                self.sign_plan()
                self.apply()
                previous = self.state("edge")
                self.issue("v2", keep_api=True)
                self.plan["steps"][1]["healthUrl"] = web
                self.sign_plan()
                review = self.call_cli("preflight")["review"]
                report = self.call_cli("deploy", False, review=review)
                self.assertEqual(report["outcome"], "unverified")
                self.assertEqual([s["state"] for s in report["steps"]], ["pending", "changed", "not_run"])
                self.assertEqual(self.state("edge"), previous)
            finally:
                server.shutdown()
                loop.join(timeout=5)

    def test_different_home_cannot_replay_first_install_review(self):
        review = self.call_cli("preflight")["review"]
        alternate = self.cwd / "alternate"
        alternate.mkdir(mode=0o700)
        self.env["HOME"] = str(alternate)
        self.call_cli("deploy", False, review=review)
        self.assertEqual(list(alternate.iterdir()), [])
