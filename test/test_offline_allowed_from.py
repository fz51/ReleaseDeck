"""离线升级起点约束。仅使用测试项目包、临时用户目录和本机回环服务。"""

import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import threading
import unittest

if __package__:
    from . import test_offline_bundle as fixtures, test_offline_install as installer
else:
    import test_offline_bundle as fixtures, test_offline_install as installer


class AllowedFromManifest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "test.rdbundle"

    def test_mixed_services_and_ordered_case_sensitive_versions_bind_the_digest(self):
        versions = ["V1", "v1", "a" * 64] + [f"v{i}" for i in range(2, 15)]
        web = fixtures.entry("web", b"ui", ["api"], allowedFrom=versions)
        manifest = fixtures.manifest([web, fixtures.entry()], schema=2)
        body = fixtures.compact(manifest)
        self.path.write_bytes(fixtures.packed(manifest, b"uiartifact"))
        with fixtures.Bundle(self.path) as bundle:
            self.assertEqual(bundle.digest, hashlib.sha256(body).hexdigest())
            self.assertEqual(bundle.items, [fixtures.entry(), web])
            bundle.items[1]["allowedFrom"].clear()
            self.assertEqual(bundle.manifest, manifest)
            original = bundle.digest
        versions.reverse()
        self.path.write_bytes(fixtures.packed(manifest, b"uiartifact"))
        with fixtures.Bundle(self.path) as bundle:
            self.assertNotEqual(bundle.digest, original)
            self.assertEqual(bundle.items[1]["allowedFrom"], versions)

    def test_invalid_or_downgraded_rules_are_rejected_with_a_correct_checksum(self):
        def header(values, schema=2):
            return fixtures.compact(fixtures.manifest([fixtures.entry(allowedFrom=values)], schema=schema))

        valid = header(["v1"])
        invalid = [
            header(["v1"], 1), fixtures.compact(fixtures.manifest(schema=2)),
            valid.replace(b'"template":"static","allowedFrom":["v1"]',
                          b'"allowedFrom":["v1"],"template":"static"'),
            valid.replace(b'"allowedFrom":', b'"allowedFrom":["v2"],"allowedFrom":'),
        ]
        for bad in (None, [], ["v1", "v1"], ["v..1"], ["a" * 65], ["../v1"], ["v1 "],
                    ["*"], [""], "v1", False, [1], [True], [None], [["v1"]],
                    [f"v{i}" for i in range(17)]):
            invalid.append(header(bad))
        for body in invalid:
            with self.subTest(body=body):
                self.path.write_bytes(fixtures.packed(body=body))
                with self.assertRaises(ValueError):
                    with fixtures.Bundle(self.path):
                        self.fail("accepted invalid upgrade policy")


@unittest.skipUnless(sys.platform.startswith("linux") and os.geteuid() != 0,
                     "普通 Linux 账号专用离线安装测试")
class OfflineUpgrade(unittest.TestCase):
    def setUp(self):
        self.cli = installer.OfflineRelease()
        self.addCleanup(self.cli.doCleanups)
        self.cli.setUp()

    def policy(self, **versions):
        cli = self.cli
        raw = cli.payload.read_bytes()
        end = 40 + struct.unpack(">I", raw[4:8])[0]
        manifest = json.loads(raw[40:end])
        manifest["schema"] = 2
        for item in manifest["items"]:
            if item["name"] in versions:
                item["allowedFrom"] = versions[item["name"]]
        cli.payload.write_bytes(fixtures.packed(manifest, raw[end:]))
        cli.plan["manifest"] = installer.digest(manifest)
        cli.sign_plan()

    def test_empty_installation_or_wrong_case_blocks_the_entire_batch(self):
        c = self.cli
        self.policy(edge=["v0"])
        for action, review in (("preflight", None), ("deploy", "0" * 64)):
            report = c.call_cli(action, False, review=review)
            self.assertEqual(report["outcome"], "blocked")
            self.assertNotIn("review", report)
            self.assertEqual([s["state"] for s in report["steps"]], ["ready", "ready", "blocked"])
            last = report["steps"][-1]
            self.assertEqual(last["allowedFrom"], ["v0"])
            self.assertIn("尚未安装", last["error"])
            self.assertEqual(last["checks"][-1]["state"], "fail")
            self.assertEqual(list(c.home.iterdir()), [])
        c.issue("v1")
        c.apply()
        c.issue("v2")
        self.policy(edge=["V1"])
        previous = c.state("api")
        report = c.call_cli("preflight", False)
        self.assertIn("大小写", report["steps"][2]["error"])
        self.assertEqual(c.state("api"), previous)

    def test_same_service_checks_each_instance_independently(self):
        c = self.cli
        c.apply()
        c.issue("v2")
        self.policy(web=["v1"])
        steps = c.plan["steps"]
        replica = dict(steps[1], root="~/isolated/web2", instanceId="f" * 64,
                       instance="web2", target=installer.digest("web2"))
        steps.insert(2, replica)
        c.sign_plan()
        result = c.call_cli("preflight", False)
        self.assertEqual([s["state"] for s in result["steps"]],
                         ["ready", "ready", "blocked", "ready"])
        self.assertIn("尚未安装", result["steps"][2]["error"])
        self.assertFalse((c.home / "isolated/web2").exists())

    def test_skip_verified_unchanged_then_upgrade_and_reverse_only_changed_instances(self):
        c = self.cli
        c.apply()
        c.issue("v2", keep_api=True)
        self.policy(api=["v0"], web=["v1"], edge=["V1", "v1"])
        before = c.state("api")
        preview = c.call_cli("preflight")
        self.assertEqual([s["state"] for s in preview["steps"]], ["unchanged", "ready", "ready"])
        self.assertIn("无需升级", preview["steps"][0]["checks"][-1]["detail"])
        result = c.call_cli("deploy", review=preview["review"])
        self.assertEqual(result["outcome"], "deployed")
        self.assertEqual(c.call_cli("status")["outcome"], "deployed")
        c.call_cli("deploy", False, review=preview["review"])
        reverse = c.call_cli("rollback-preview")
        self.assertEqual(reverse["order"], result["order"][::-1])
        c.call_cli("rollback", review=reverse["review"])
        self.assertEqual([s["current"] for s in c.call_cli("status")["steps"]], ["v1"] * 3)
        self.assertEqual(c.state("api"), before)

    def test_policy_change_requires_matching_ticket_and_new_approval(self):
        c = self.cli
        c.apply()
        c.issue("v2")
        self.policy(web=["v1"])
        review = c.call_cli("preflight")["review"]
        ticket = installer.encode(c.plan)
        self.policy(web=["v1", "v0"])
        c.call_cli("preflight", False, raw=ticket)
        self.assertNotEqual(c.call_cli("preflight")["review"], review)
        c.call_cli("deploy", False, review=review)
        self.assertTrue(all(s["current"] == "v1" for s in c.call_cli("status")["steps"]))

    def test_last_instance_changes_after_staging_but_before_dispatch(self):
        c = self.cli
        alternate = c.cwd / "other"
        alternate.mkdir(mode=0o700)
        c.env["HOME"] = str(alternate)
        c.issue("v3")
        c.apply()
        c.env["HOME"] = str(c.home)
        root = c.home / "isolated"
        inbox = c.home / ".releasedeck-inbox"
        swapped = threading.Event()

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                # The last step rechecks its HTTP dependency *after* copying its own bytes.
                if not swapped.is_set() and any(p.read_bytes() == b"edgev2" for p in inbox.glob("*.part")):
                    (root / "edge").rename(c.home / "old-edge")
                    (alternate / "isolated/edge").rename(root / "edge")
                    swapped.set()
                self.send_response(200)
                self.end_headers()

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            loop = threading.Thread(target=server.serve_forever, daemon=True)
            loop.start()
            try:
                for version in ("v1", "v2"):
                    c.issue(version)
                    c.plan["steps"][1]["healthUrl"] = f"http://127.0.0.1:{server.server_port}/health"
                    c.sign_plan()
                    if version == "v1":
                        c.apply()
                self.policy(edge=["v1"])
                review = c.call_cli("preflight")["review"]
                result = c.call_cli("deploy", False, review=review)
                self.assertTrue(swapped.is_set())
                self.assertEqual(result["outcome"], "partial")
                self.assertEqual([s["state"] for s in result["steps"]], ["changed", "changed", "not_run"])
                self.assertIn("升级起点", result["steps"][2]["error"])
                self.assertEqual(result["steps"][2]["current"], "v3")
                self.assertEqual(list(inbox.iterdir()), [])
                self.assertFalse((root / "edge/releases/v2").exists())
                self.assertEqual(c.call_cli("status")["steps"][2]["state"], "absent")
            finally:
                server.shutdown()
                loop.join(timeout=5)
