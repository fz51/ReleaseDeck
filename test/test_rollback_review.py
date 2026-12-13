"""只读回退核对。所有发布和文件操作都在临时 HOME 内完成。"""

import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import uuid

if __package__:
    from .test_runner import bundle, runner
else:
    from test_runner import bundle, runner


class RollbackReviewTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        env = mock.patch.dict(os.environ, HOME=str(self.home))
        env.start()
        self.addCleanup(env.stop)
        self.root = self.home / "app"
        self.inbox = self.home / ".releasedeck-inbox"
        self.inbox.mkdir(mode=0o700)
        self.marker = self.root / runner.STATE_FILE
        self.previous = self.root / "releases/v1"
        self.current = self.root / "releases/v2"

    def request(self, action="status", **fields):
        req = dict({"root": "~/app", "target": "test", "action": action}, **fields)
        try:
            return runner.run(req)
        except Exception as exc:
            return {"ok": False, "error": runner.describe(exc)}

    def deploy(self, version, data, name, **fields):
        upload = self.inbox / (uuid.uuid4().hex + ".part")
        upload.write_bytes(data)
        result = self.request("deploy", version=version, file=name, requestId=uuid.uuid4().hex,
                              upload=str(upload.relative_to(self.home)),
                              sha256=hashlib.sha256(data).hexdigest(), **fields)
        self.assertTrue(result["ok"], result)
        return result

    def setup_versions(self):
        self.zip = bundle(("site/index.html", b"old"), ("site/app.js", b"code"))
        first = self.deploy("v1", self.zip, "site.zip", expected="")
        self.latest = self.deploy("v2", b"new", "app.jar", expected="v1",
                                  expectedRevision=first["revision"],
                                  batch={"id": uuid.uuid4().hex, "manifest": "a" * 64, "index": 0})

    def denied(self, reason, **fields):
        result = self.request(verifyRollback=True, **fields)
        self.assertFalse(result["ok"], result)
        self.assertNotIn("rollbackReview", result)
        self.assertIn(reason, result["error"])
        self.assertNotIn(str(self.home), result["error"])
        self.assertNotIn("CANARY", result["error"])

    def test_read_only_review_hashes_both_once_and_returns_original_zip_identity(self):
        self.setup_versions()
        revision = self.latest["revision"]
        original = self.marker.read_bytes()
        with mock.patch.object(runner, "tree_hash", wraps=runner.tree_hash) as hashes, \
                mock.patch.object(runner, "save_state") as save, \
                mock.patch.object(runner, "switch") as switch, \
                mock.patch.object(runner, "activate") as activate, \
                mock.patch.object(runner.subprocess, "run") as command, \
                mock.patch.object(runner.urllib.request, "build_opener") as http:
            review = self.request(verifyRollback=True, lookupRequestId=revision)
            self.assertTrue(review["ok"], review)
            self.assertEqual(review["rollbackReview"], {
                "version": "v1", "sha256": hashlib.sha256(self.zip).hexdigest(), "revision": revision})
            self.assertEqual(review["queriedChange"]["requestId"], revision)
            self.assertEqual(review["runtime"], "files")
            self.assertCountEqual(hashes.call_args_list, [mock.call(self.current), mock.call(self.previous)])
            for operation in (save, switch, activate, command, http):
                operation.assert_not_called()
        self.assertEqual(original, self.marker.read_bytes())
        self.assertEqual(os.readlink(self.root / "current"), "releases/v2")
        self.assertEqual(list(self.inbox.iterdir()), [])

    def test_ordinary_status_does_not_hash_previous(self):
        self.setup_versions()
        (self.previous / "site/app.js").unlink()
        with mock.patch.object(runner, "tree_hash", wraps=runner.tree_hash) as hashes:
            for fields in ({}, {"verifyRollback": False}):
                result = self.request(**fields)
                self.assertTrue(result["ok"], result)
                self.assertNotIn("rollbackReview", result)
            hashes.assert_not_called()
            self.assertTrue(self.request(lookupRequestId=self.latest["revision"])["ok"])
            hashes.assert_called_once_with(self.current)
        self.denied("回退版本文件")

    def test_verify_flag_is_strict_and_cannot_reach_other_actions(self):
        self.setup_versions()
        with mock.patch.object(runner, "tree_hash") as hashes, \
                mock.patch.object(runner, "change") as change, \
                mock.patch.object(runner, "read_logs") as logs:
            for value in (1, 0, None, "true", [], {}):
                result = self.request(verifyRollback=value)
                self.assertFalse(result["ok"], result)
                self.assertIn("布尔", result["error"])
            for fields in ({"preflight": True}, {"action": "logs"}, {"action": "deploy"},
                           {"action": "rollback"}):
                self.denied("普通状态查询", **fields)
            self.denied("请求编号", lookupRequestId="CANARY")
            hashes.assert_not_called()
            change.assert_not_called()
            logs.assert_not_called()

    def test_no_target_takeover_or_review_without_a_previous_version(self):
        self.denied("没有可回退")
        self.assertFalse(self.root.exists())
        self.deploy("v1", b"first", "app.jar", expected="")
        self.denied("没有可回退")
        self.denied("其他目标", target="different")

    def test_bad_metadata_fails_closed_while_legacy_history_with_no_sha_is_supported(self):
        self.setup_versions()
        good = self.marker.read_bytes()
        for key, value, reason in (
                (("previous",), "../CANARY", "版本号"),
                (("previous",), None, "版本号"),
                (("previous",), "v2", "版本记录"),
                (("history", 0, "requestId"), "", "修订"),
                (("digests", "v1"), None, "回退版本缺少"),
                (("digests", "v2"), "bad", "当前版本缺少"),
                (("digests", "v1"), "f" * 64, "回退版本文件"),
                (("artifacts",), None, "SHA-256"),
                (("artifacts", "v1"), "x" * 64, "SHA-256"),
                (("artifacts", "v1"), "b" * 64, "制品摘要与发布记录不一致")):
            with self.subTest(key=key, value=value):
                state = json.loads(good)
                branch = state
                for part in key[:-1]:
                    branch = branch[part]
                branch[key[-1]] = value
                self.marker.write_text(json.dumps(state))
                self.denied(reason)
        state = json.loads(good)
        del state["history"][1]["sha256"]
        self.marker.write_text(json.dumps(state))
        self.assertTrue(self.request(verifyRollback=True)["ok"])

    def test_missing_or_linked_source_and_unreadable_tree_never_reveal_paths(self):
        self.setup_versions()
        moved = self.home / "CANARY"
        self.previous.rename(moved)
        self.denied("回退版本目录")
        self.previous.symlink_to(moved)
        self.denied("回退版本目录")
        self.previous.unlink()
        moved.rename(self.previous)
        entry = self.previous / "site/index.html"
        entry.rename(moved)
        entry.symlink_to(moved)
        self.denied("回退版本目录")
        with mock.patch.object(runner, "tree_hash", side_effect=OSError(13, str(moved))):
            self.denied("当前版本目录")
        alias = self.home / "alias"
        alias.symlink_to(self.home)
        self.denied("符号链接", root="~/alias/app")

    def test_pending_or_changed_current_files_block_review(self):
        self.setup_versions()
        active = self.current / "app.jar"
        active.write_bytes(b"bad")
        self.denied("当前版本文件")
        active.write_bytes(b"new")
        state = json.loads(self.marker.read_bytes())
        state["pending"] = state["history"][0]
        self.marker.write_text(json.dumps(state))
        self.denied("变更中断")

    def test_review_rejects_changed_activation_binding_before_probing(self):
        self.setup_versions()
        url = "http://127.0.0.1:8123/ready"
        state = json.loads(self.marker.read_bytes())
        state.update(unit="example", requiresHttp=True,
                     healthUrlSha256=hashlib.sha256(url.encode()).hexdigest())
        self.marker.write_text(json.dumps(state))
        with mock.patch.object(runner, "probe") as probe, mock.patch.object(runner, "tree_hash") as hashes:
            self.denied("systemd 单元与已有服务不一致", unit="other", healthUrl=url)
            self.denied("不能省略", unit="example")
            self.denied("地址与已有服务不一致", unit="example.service", healthUrl=url + "2")
            state.update(schema=2, verifyVersion=True)
            self.marker.write_text(json.dumps(state))
            self.denied("不能关闭", unit="example", healthUrl=url)
            probe.assert_not_called()
            hashes.assert_not_called()
        with mock.patch.object(runner, "probe", return_value=False):
            approved = self.request(verifyRollback=True, unit="example.service", healthUrl=url, verifyVersion=True)
            self.assertTrue(approved["ok"], approved)
            self.assertEqual(approved["runtime"], "unhealthy")

    def test_runtime_probe_failure_is_not_a_reason_to_deny_review(self):
        self.setup_versions()
        state = json.loads(self.marker.read_bytes())
        state["unit"] = "example"
        self.marker.write_text(json.dumps(state))
        with mock.patch.object(runner, "systemd", side_effect=OSError("CANARY")) as systemd:
            result = self.request(verifyRollback=True, unit="example")
            systemd.assert_called_once_with("is-active", "example")
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["runtime"], "unhealthy")
        self.assertEqual(result["rollbackReview"]["version"], "v1")

    def test_rollback_rechecks_after_review_and_failed_change_advances_revision(self):
        self.setup_versions()
        review = self.request(verifyRollback=True)["rollbackReview"]
        index = self.previous / "site/index.html"
        index.write_bytes(b"tampered")
        failed = self.request("rollback", expected="v2", version=review["version"],
                              expectedRevision=review["revision"], requestId=uuid.uuid4().hex)
        self.assertFalse(failed["ok"], failed)
        self.assertIn("回退版本文件", failed["error"])
        self.assertEqual(os.readlink(self.root / "current"), "releases/v2")
        index.write_bytes(b"old")
        fresh = self.request(verifyRollback=True)["rollbackReview"]
        self.assertEqual(fresh["revision"], failed["revision"])
        self.assertNotEqual(fresh["revision"], review["revision"])
        stale = self.request("rollback", expected="v2", version=review["version"],
                             expectedRevision=review["revision"], requestId=uuid.uuid4().hex)
        self.assertFalse(stale["ok"], stale)
        self.assertIn("发布记录已变化", stale["error"])


if __name__ == "__main__":
    unittest.main()
