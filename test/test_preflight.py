"""项目发布前的只读预检、批次执行与断线核对。仅使用临时目录和模拟服务。"""

import fcntl
from email.message import Message
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock
import uuid

if __package__:
    from .test_runner import runner
else:
    from test_runner import runner


class PreflightTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "apps" / "web"
        self.inbox = self.home / ".releasedeck-inbox"
        env = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        env.start()
        self.addCleanup(env.stop)
        self.batch = {"id": uuid.uuid4().hex, "manifest": "a" * 64, "index": 0}

    def send(self, action="status", **args):
        req = {"action": action, "target": "web", "root": "~/apps/web", **args}
        try:
            return runner.run(req)
        except Exception as exc:
            return {"ok": False, "error": runner.describe(exc)}

    def check(self, version="v1", size=64, **args):
        return self.send(preflight=True, version=version, artifactBytes=size, **args)

    def upload(self, version="v1", expected="", **args):
        self.inbox.mkdir(mode=0o700, exist_ok=True)
        path = self.inbox / (uuid.uuid4().hex + ".part")
        path.write_bytes(version.encode())
        return {"action": "deploy", "version": version, "expected": expected,
                "file": "app.jar", "upload": str(path.relative_to(self.home)),
                "sha256": hashlib.sha256(version.encode()).hexdigest(),
                "requestId": uuid.uuid4().hex, **args}

    def assertBlocked(self, result):
        report = result["preflight"]
        self.assertFalse(report["ready"], result)
        self.assertTrue(any(row["state"] == "fail" for row in report["checks"]), result)

    def test_preflight_preserves_status_and_does_not_create_paths(self):
        plain = self.send()
        with mock.patch.object(runner, "probe") as probe:
            result = self.check(healthUrl="http://localhost/ready")
            probe.assert_not_called()
        report = result.pop("preflight")
        self.assertEqual(result, plain)
        self.assertTrue(report["ready"], report)
        self.assertEqual(list(self.home.iterdir()), [])
        self.assertTrue(any(c["state"] == "warn" and "HTTP" in c["label"] for c in report["checks"]))
        self.assertNotEqual(report, self.check()["preflight"])
        for item in report["checks"]:
            self.assertTrue(item["label"] and item["detail"])
            self.assertIn(item["state"], ("ok", "warn", "fail"))

    def test_bad_inputs_disk_permissions_and_invalid_parent(self):
        for size in (0, -1, True, 1.25, "10", runner.MAX_UNPACKED + 1):
            self.assertBlocked(self.check(size=size))
        self.assertBlocked(self.check("../v1"))
        with mock.patch.object(runner.sys, "version_info", (3, 8, 18)):
            self.assertBlocked(self.check())
        with mock.patch.object(runner.shutil, "disk_usage", return_value=mock.Mock(free=99)):
            # 收件箱与部署目录同卷，需要同时容纳上传文件和校验副本。
            self.assertBlocked(self.check(size=50))
        with mock.patch.object(runner.os, "access", return_value=False):
            self.assertBlocked(self.check())
        self.root.parent.write_text("not a directory")
        self.assertBlocked(self.check())
        self.assertEqual(self.root.parent.read_text(), "not a directory")

    def test_binding_version_integrity_and_lock(self):
        self.assertTrue(self.send(**self.upload())["ok"])
        marker = self.root / runner.STATE_FILE
        original = marker.read_bytes()
        other = self.check("v2", target="other")
        self.assertBlocked(other)
        self.assertNotIn("history", other)
        self.assertBlocked(self.check())
        self.assertTrue(self.check("v2")["preflight"]["ready"])
        lock = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            busy = self.check("v2")
            self.assertTrue(busy["busy"])
            self.assertBlocked(busy)
        finally:
            os.close(lock)
        (self.root / "current/app.jar").write_bytes(b"mutated")
        self.assertBlocked(self.check("v2"))
        (self.root / "current").unlink()
        pending = self.check("v2")
        self.assertTrue(pending["pending"])
        self.assertBlocked(pending)
        self.assertEqual(marker.read_bytes(), original)

    def test_identical_artifact_is_skippable_only_when_tree_and_version_match(self):
        first = self.send(**self.upload())
        digest = first["sha256"]
        report = self.check(artifactSha256=digest)
        self.assertTrue(report["preflight"]["ready"], report)
        self.assertEqual(report["revision"], first["revision"])
        for invalid in (None, "", "x" * 64, "0" * 64):
            self.assertBlocked(self.check(artifactSha256=invalid))
        self.assertBlocked(self.check("v2", artifactSha256="malformed"))
        second = self.send(**self.upload("v2", "v1"))
        self.assertBlocked(self.check(artifactSha256=digest))
        (self.root / "current/app.jar").write_text("other")
        corrupted = self.check("v2", artifactSha256=second["sha256"])
        self.assertBlocked(corrupted)
        self.assertEqual(self.send()["history"], second["history"])

    def test_systemd_show_only_and_no_restart_permission_claim(self):
        with mock.patch.object(runner.subprocess, "run") as command:
            command.side_effect = FileNotFoundError()
            self.assertBlocked(self.check(unit="web"))
            command.side_effect = None
            for load, active in (("not-found", "inactive"), ("loaded", "active"), ("loaded", "inactive")):
                fields = f"LoadState={load}\nActiveState={active}"
                command.return_value = subprocess.CompletedProcess([], 0, stdout=fields)
                report = self.check(unit="web")["preflight"]
                self.assertEqual(report["ready"], load == "loaded" and active == "inactive", report)
            self.assertIn("重启权限", json.dumps(report, ensure_ascii=False))
            for call in command.call_args_list:
                self.assertEqual(call.args[0][:2], ["systemctl", "show"])

    def test_unhealthy_target_and_address_mismatch_block_batch_deploy(self):
        url = "http://localhost/ready"
        with mock.patch.object(runner, "activate", return_value="http"):
            first = self.send(**self.upload(healthUrl=url))
        with mock.patch.object(runner, "probe", return_value=True) as probe:
            for invalid in ("", "http://localhost:secret/ready", "http://localhost/secret"):
                result = self.check("v2", healthUrl=invalid)
                self.assertBlocked(result)
                self.assertNotIn("secret", json.dumps(result))
            probe.assert_not_called()
            good = self.check("v2", healthUrl=url)
            self.assertTrue(good["preflight"]["ready"])
            probe.assert_called_once_with("", url)
            probe.return_value = False
            bad = self.check("v2", healthUrl=url)
            self.assertTrue(bad["ok"])
            self.assertEqual(bad["runtime"], "unhealthy")
            self.assertBlocked(bad)
            self.assertTrue(any("HTTP" in c["label"] and c["state"] == "fail"
                                for c in bad["preflight"]["checks"]))
            req = self.upload("v2", "v1", expectedRevision=good["revision"], batch=self.batch, healthUrl=url)
            with mock.patch.object(runner, "activate") as activate:
                self.assertFalse(self.send(**req)["ok"])
                activate.assert_not_called()
        self.assertEqual(self.send()["history"], first["history"])

    def test_invalid_batch_or_missing_revision_never_takes_ownership(self):
        invalid = [None, [], {}, dict(self.batch, id="bad"), dict(self.batch, manifest="q" * 64),
                   dict(self.batch, extra=True), dict(self.batch, index=-1), dict(self.batch, index=True)]
        for batch in invalid:
            self.assertFalse(self.send(**self.upload(batch=batch, expectedRevision=""))["ok"])
        self.assertFalse(self.send(**self.upload(batch=self.batch))["ok"])
        self.assertFalse(self.send(**self.upload(preflight=True))["ok"])
        self.assertFalse(self.root.exists())

    def _respond(self, *values, status=200):
        response = mock.MagicMock()
        headers = Message()
        for value in values:
            headers["X-Release-Version"] = value
        response.__enter__.return_value.status = status
        response.__enter__.return_value.headers = headers
        return response

    def test_version_requires_url_and_boolean_before_first_write(self):
        self.assertBlocked(self.check(verifyVersion=True))
        for invalid in (1, "false", None, [], True):
            self.assertFalse(self.send(**self.upload(verifyVersion=invalid))["ok"])
        self.assertFalse(self.root.exists())
        config = dict(verifyVersion=True, healthUrl="http://localhost/health")
        with mock.patch.object(runner.urllib.request, "build_opener") as builder:
            blank = self.check(**config)
            self.assertTrue(blank["preflight"]["ready"])
            self.assertFalse(blank["versionBound"])
            builder.assert_not_called()

    def test_version_header_exact_match_and_no_value_disclosure(self):
        config = dict(verifyVersion=True, healthUrl="http://localhost/health")
        with mock.patch.object(runner.urllib.request, "build_opener") as builder, \
                mock.patch.object(runner, "HEALTH_TIMEOUT", 0):
            get = builder.return_value.open
            get.return_value = self._respond("v1", status=204)
            first = self.send(**self.upload(**config))
            self.assertEqual(first["history"][0]["verified"], "http_version")
            marker = self.root / runner.STATE_FILE
            original = marker.read_bytes()
            self.assertEqual(json.loads(original)["schema"], 2)
            self.assertEqual(self.check("v2", **config)["runtime"], "version_ok")
            for headers in ((), ("V1",), ("v1 ",), ("v1", "v1"), ("v1, v1",), ("private-value",)):
                get.return_value = self._respond(*headers)
                result = self.check("v2", **config)
                self.assertEqual(result["runtime"], "version_mismatch")
                self.assertBlocked(result)
                self.assertNotIn("private-value", json.dumps(result))
            denied = self.send(**self.upload("v2", "v1", expectedRevision=first["revision"],
                                             batch=self.batch, **config))
            self.assertFalse(denied["ok"])
            self.assertEqual(marker.read_bytes(), original)
            get.return_value = self._respond("v1", status=503)
            self.assertEqual(self.send(**config)["runtime"], "unhealthy")
            get.reset_mock()
            disabled = self.check("v2", healthUrl=config["healthUrl"])
            self.assertEqual(disabled["runtime"], "version_required")
            self.assertBlocked(disabled)
            self.assertFalse(self.send(**self.upload("v2", "v1", healthUrl=config["healthUrl"]))["ok"])
            get.assert_not_called()
            self.assertEqual(marker.read_bytes(), original)

    def test_upgrade_recovery_uses_legacy_policy_until_success(self):
        url = "http://localhost/health"
        strict = dict(healthUrl=url, verifyVersion=True)
        with mock.patch.object(runner.urllib.request, "build_opener") as builder, \
                mock.patch.object(runner, "HEALTH_TIMEOUT", 0):
            get = builder.return_value.open
            get.return_value = self._respond()
            req = self.upload(healthUrl=url)
            first = self.send(**req)
            self.assertTrue(first["ok"])
            self.assertTrue(self.send(**dict(req, verifyVersion=False))["replayed"])
            self.assertFalse(self.send(**dict(req, verifyVersion=True))["ok"])
            self.assertBlocked(self.check(artifactSha256=req["sha256"], **strict))
            current = self.check("v2", **strict)
            self.assertEqual(current["runtime"], "http_ok")
            self.assertFalse(current["versionBound"])
            self.assertTrue(current["preflight"]["ready"])
            bad = self.upload("v2", "v1", **strict)
            failed = self.send(**bad)
            self.assertFalse(failed["ok"])
            self.assertTrue(failed["history"][0]["restored"])
            self.assertFalse(failed["pending"])
            self.assertTrue(self.send(**bad)["replayed"])
            self.assertFalse(self.send(**dict(bad, verifyVersion=False))["ok"])
            marker = self.root / runner.STATE_FILE
            self.assertEqual(json.loads(marker.read_bytes())["schema"], 1)
            get.return_value = self._respond("v3")
            self.assertTrue(self.send(**self.upload("v3", "v1", **strict))["ok"])
            self.assertTrue(self.send(**strict)["versionBound"])
            self.assertEqual(json.loads(marker.read_bytes())["schema"], 2)
            back = dict(action="rollback", version="v1", expected="v3", requestId=uuid.uuid4().hex)
            self.assertFalse(self.send(**back, healthUrl=url)["ok"])
            get.side_effect = [self._respond(), self._respond("v3")]
            rejected = self.send(**back, **strict)
            self.assertFalse(rejected["ok"])
            self.assertTrue(rejected["history"][0]["restored"])
            self.assertEqual(rejected["current"], "v3")

    def test_wrong_header_during_recovery_keeps_operation_pending(self):
        config = dict(verifyVersion=True, healthUrl="http://localhost/health")
        with mock.patch.object(runner.urllib.request, "build_opener") as builder, \
                mock.patch.object(runner, "HEALTH_TIMEOUT", 0):
            builder.return_value.open.side_effect = [
                self._respond("v1"), self._respond("wrong-value"), self._respond("different")]
            self.assertTrue(self.send(**self.upload(**config))["ok"])
            failed = self.send(**self.upload("v2", "v1", **config))
            self.assertFalse(failed["ok"])
            self.assertTrue(failed["pending"])
            self.assertFalse(failed["history"][0]["restored"])
            self.assertTrue(self.send(**config)["pending"])
            self.assertNotIn("wrong-value", json.dumps(failed))
            self.assertNotIn("different", json.dumps(failed))

    def test_header_can_settle_during_startup_and_only_binds_this_target(self):
        url = "http://localhost/health"
        strict = dict(verifyVersion=True, healthUrl=url)
        with mock.patch.object(runner.urllib.request, "build_opener") as builder, \
                mock.patch.object(runner.time, "sleep") as sleep:
            get = builder.return_value.open
            get.side_effect = [self._respond("old"), self._respond("v1")]
            first = self.send(**self.upload(**strict))
            self.assertTrue(first["ok"], first)
            sleep.assert_called_once_with(1)
            self.assertEqual(first["history"][0]["verified"], "http_version")
            get.side_effect = None
            get.return_value = self._respond()
            other = dict(root="~/other", target="other", healthUrl="http://localhost/other")
            self.assertTrue(self.send(**self.upload(**other))["ok"])
            self.assertEqual(self.send(**other)["runtime"], "http_ok")
            self.assertEqual(json.loads((self.home / "other" / runner.STATE_FILE).read_bytes())["schema"], 1)
            marker = self.root / runner.STATE_FILE
            bound = json.loads(marker.read_bytes())
            self.assertEqual(bound["schema"], 2)
            # 标记字段与格式版本矛盾时停止，不能把它当成旧格式而跳过核验。
            for state in (dict(bound, schema=1), dict(bound, verifyVersion=False)):
                marker.write_text(json.dumps(state), encoding="utf-8")
                self.assertFalse(self.send(**strict)["ok"])

    def test_batch_reconcile_checks_actual_current_files(self):
        req = self.upload(batch=self.batch, expectedRevision="")
        self.assertTrue(self.send(**req)["ok"])
        self.assertTrue(self.send(lookupRequestId=req["requestId"])["ok"])
        (self.root / "current" / "app.jar").write_bytes(b"changed")
        result = self.send(lookupRequestId=req["requestId"])
        self.assertFalse(result["ok"])
        self.assertIn("文件有变动", result["error"])
        # 文件有漂移时，仍允许不带批次核对的常规状态和日志诊断。
        self.assertTrue(self.send()["ok"])
        self.assertTrue(self.send("logs", lookupRequestId=req["requestId"])["ok"])

    def test_batch_replay_and_exact_lookup_after_rollback(self):
        first = self.send(**self.upload())
        req = self.upload("v2", "v1", expectedRevision=first["revision"], batch=self.batch)
        second = self.send(**req)
        self.assertTrue(second["ok"], second)
        self.assertEqual(second["history"][0]["batch"], self.batch)
        self.assertTrue(self.send(**req)["replayed"])
        for changes in (dict(index=1), dict(manifest="b" * 64), dict(id="1" * 32)):
            self.assertFalse(self.send(**dict(req, batch=dict(self.batch, **changes)))["ok"])
        back = dict(action="rollback", version="v1", expected="v2", expectedRevision=second["revision"],
                    requestId=uuid.uuid4().hex, batch=self.batch)
        rolled = self.send(**back)
        self.assertTrue(rolled["ok"], rolled)
        self.assertTrue(self.send(**back)["replayed"])
        self.assertEqual(rolled["history"][0]["batch"], self.batch)
        result = self.send(lookupRequestId=req["requestId"])
        self.assertEqual(result["current"], "v1")
        entry = result["queriedChange"]
        self.assertEqual(entry["version"], "v2")
        self.assertEqual(entry["from"], "v1")
        self.assertEqual(entry["verified"], "files")
        self.assertEqual(entry["sha256"], req["sha256"])
        self.assertEqual(entry["batch"], self.batch)
        self.assertNotIn("signature", entry)
        self.assertEqual(len(result["history"]), 3)

    def test_batch_rollback_requires_original_latest_deploy_and_exact_versions(self):
        first = self.send(**self.upload())
        second = self.send(**self.upload("v2", "v1", batch=self.batch, expectedRevision=first["revision"]))
        back = dict(action="rollback", version="v1", expected="v2",
                    expectedRevision=second["revision"], requestId=uuid.uuid4().hex)
        for batch in (dict(self.batch, index=1), dict(self.batch, manifest="b" * 64),
                      dict(self.batch, id=uuid.uuid4().hex)):
            self.assertFalse(self.send(**back, batch=batch)["ok"])
        self.assertFalse(self.send(**dict(back, version="other"), batch=self.batch)["ok"])
        self.assertEqual(self.send()["history"], second["history"])
        # 另一客户端从 v2 到 v1 再到 v2，即使重新取了最新修订，也不能用旧批次回退。
        one = self.send(**dict(back, requestId=uuid.uuid4().hex))
        two = self.send("rollback", version="v2", expected="v1", expectedRevision=one["revision"],
                        requestId=uuid.uuid4().hex)
        self.assertEqual((two["current"], two["previous"]), ("v2", "v1"))
        stale = self.send(**dict(back, expectedRevision=two["revision"]), batch=self.batch)
        self.assertFalse(stale["ok"], stale)
        self.assertEqual(self.send()["history"], two["history"])

    def test_failed_batch_is_traceable_and_invalidates_preflight(self):
        first = self.send(**self.upload())
        confirmed = self.check("v2")
        req = self.upload("v2", "v1", expectedRevision=confirmed["revision"], batch=self.batch)
        with mock.patch.object(runner, "activate", side_effect=[ValueError("检查失败"), "files"]):
            failed = self.send(**req)
        self.assertFalse(failed["ok"])
        self.assertEqual(failed["current"], first["current"])
        self.assertTrue(self.send(**req)["replayed"])
        entry = self.send("logs", lookupRequestId=req["requestId"])["queriedChange"]
        self.assertEqual(entry["batch"], self.batch)
        self.assertFalse(entry["ok"])
        self.assertTrue(entry["restored"])
        self.assertBlocked(self.check("v2"))
        other = dict(self.batch, id=uuid.uuid4().hex)
        stale = self.send(**self.upload("v3", "v1", expectedRevision=confirmed["revision"], batch=other))
        self.assertFalse(stale["ok"])
        self.assertIn("重新确认", stale["error"])
        self.assertEqual(self.send()["history"], failed["history"])


if __name__ == "__main__":
    unittest.main()
