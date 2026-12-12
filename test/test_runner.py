"""执行器隔离测试。所有制品、版本和日志均位于临时 HOME。"""

import fcntl
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid
import zipfile


SCRIPT = Path(__file__).resolve().parents[1] / "assets" / "runner.py"
SPEC = importlib.util.spec_from_file_location("runner", SCRIPT)
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


def bundle(*items):
    raw = io.BytesIO()
    with zipfile.ZipFile(raw, "w") as archive:
        for name, value in items:
            archive.writestr(name, value)
    return raw.getvalue()


class RunnerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "demo"
        self.inbox = self.home / ".releasedeck-inbox"
        self.inbox.mkdir()
        env = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        env.start()
        self.addCleanup(env.stop)
        self.base = {"root": "~/demo", "target": '["独立项目","验收","服务"]'}

    def upload(self, content=b"binary", version="v1", expected="", name="app.jar"):
        path = self.inbox / (uuid.uuid4().hex + ".part")
        path.write_bytes(content)
        return {"action": "deploy", "expected": expected, "version": version,
                "file": name, "sha256": hashlib.sha256(content).hexdigest(),
                "requestId": str(uuid.uuid4()), "upload": str(path.relative_to(self.home))}

    def request(self, action="status", **kwargs):
        req = dict(self.base, action=action, **kwargs)
        try:
            return runner.run(req)
        except Exception as exc:
            return {"ok": False, "error": runner.describe(exc)}

    def deployed(self, *args, **kwargs):
        result = self.request(**self.upload(*args, **kwargs))
        self.assertTrue(result["ok"], result)
        return result

    def rollback(self, expected, **kwargs):
        return self.request("rollback", expected=expected, requestId=uuid.uuid4().hex, **kwargs)

    def test_public_acceptance_packages_and_environment_isolation(self):
        # 直接使用 README 提供的制品，保证用户验收路径和回归测试一致。
        fixtures = Path(__file__).parent / "fixtures"
        files = [(fixtures / f"site-{version}.zip").read_bytes() for version in ("v1", "v2")]
        self.deployed(files[0], "v1", "", "site-v1.zip")
        self.deployed(files[1], "v2", "v1", "site-v2.zip")
        second = self.upload(files[1], "v2", "", "site-v2.zip")
        second["target"] = "测试环境"
        self.assertFalse(self.request(**second)["ok"])
        self.assertTrue(self.request(root="~/test", **second)["ok"])
        self.assertTrue(self.rollback("v2")["ok"])
        for folder, version in ((self.root, "v1"), (self.home / "test", "v2")):
            self.assertEqual((folder / "current/version.txt").read_text().strip(), version)
            self.assertIn(f"<h1>{version}</h1>", (folder / "current/index.html").read_text())

    def test_real_stdin_stdout_contract(self):
        # 与 SSH 客户端一致，执行 python3 -c 并将参数单独写入 stdin。
        raw = dict(self.base, **self.upload(name="中文 '名.jar"))
        for request in (json.dumps(raw, ensure_ascii=False), "not-json"):
            process = subprocess.run([sys.executable, "-B", "-c", SCRIPT.read_text()],
                                     input=request + "\n", text=True, capture_output=True,
                                     check=True, timeout=15)
            self.assertEqual(process.stderr, "")
            self.assertEqual(len(process.stdout.splitlines()), 1)
            self.assertEqual(json.loads(process.stdout)["ok"], request.startswith("{"), process.stdout)

    def test_status_does_not_create_or_take_over_directory(self):
        self.assertEqual(self.request()["current"], "")
        self.assertFalse(self.root.exists())
        self.root.mkdir()
        (self.root / "other").touch()
        self.assertFalse(self.request(**self.upload())["ok"])
        self.assertEqual([p.name for p in self.root.iterdir()], ["other"])

    def test_directory_and_service_binding(self):
        self.deployed()
        self.assertFalse(self.request(target="另一环境")["ok"])
        for root in ("/", "~", str(self.home), "../app", "~/demo/child", "~/demo/../bad"):
            self.assertFalse(self.request(root=root)["ok"], root)
        alias = self.home / "alias"
        alias.symlink_to(self.root)
        self.assertFalse(self.request(root=str(alias))["ok"])

    def test_zip_then_file_then_rollback(self):
        executable = zipfile.ZipInfo("bin/start")
        executable.external_attr = (stat.S_IFREG | 0o755) << 16
        first = self.deployed(bundle(("index.html", "v1"), (executable, "ok")), name="Site.ZIP")
        current = self.root / "current"
        self.assertTrue(os.access(current / "bin/start", os.X_OK))
        self.assertFalse(self.rollback("v1")["ok"])
        self.deployed(b"v2", "v2", "v1")
        self.assertEqual((current / "app.jar").read_bytes(), b"v2")
        self.assertFalse(self.rollback("v2", version="v3")["ok"])
        result = self.rollback("v2")
        self.assertEqual((result["current"], result["previous"]), ("v1", "v2"))
        self.assertEqual(result["sha256"], first["sha256"])
        self.assertEqual(result["previousSha256"], hashlib.sha256(b"v2").hexdigest())
        self.assertEqual(result["history"][0]["sha256"], first["sha256"])
        self.assertEqual((current / "index.html").read_text(), "v1")
        self.assertEqual([row["action"] for row in result["history"]], ["rollback", "deploy", "deploy"])

    def test_replay_stale_expected_and_overwrite(self):
        req = self.upload()
        self.assertTrue(self.request(**req)["ok"])
        replay = self.request(**req)
        self.assertTrue(replay["replayed"])
        self.assertEqual(len(replay["history"]), 1)
        self.assertFalse(self.request(**dict(req, version="v2"))["ok"])
        self.assertFalse(self.request(**self.upload(version="v2"))["ok"])
        self.assertFalse(self.request(**self.upload(expected="v1"))["ok"])
        self.assertEqual(self.request()["current"], "v1")

    def test_stale_rollback_rejected_after_current_and_previous_cycle(self):
        self.deployed()
        self.deployed(b"v2", "v2", "v1")
        first = self.request()
        stale = dict(expected="v2", version="v1",
                     expectedRevision=first["history"][0]["requestId"])
        self.assertTrue(self.rollback("v2")["ok"])
        self.assertTrue(self.rollback("v1")["ok"])
        current = self.request()
        self.assertEqual((current["current"], current["previous"]), ("v2", "v1"))
        rejected = self.request("rollback", requestId=uuid.uuid4().hex, **stale)
        self.assertFalse(rejected["ok"], rejected)
        self.assertIn("重新确认", rejected["error"])
        self.assertEqual(self.request()["history"], current["history"])
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"v2")

    def test_stale_deploy_rejected_after_failed_change_restores_current(self):
        blank = self.request()
        self.assertEqual(blank["revision"], "")
        first = self.request(**self.upload(b"v1"), expectedRevision=blank["revision"])
        self.assertTrue(first["ok"], first)

        # 两台设备都确认了 v1。另一台先发布 v2，检查失败并恢复 v1。
        stale = self.upload(b"v3", "v3", "v1")
        with mock.patch.object(runner, "activate", side_effect=[ValueError("检查失败"), "files"]):
            failed = self.request(**self.upload(b"v2", "v2", "v1"), expectedRevision=first["revision"])
        self.assertFalse(failed["ok"])
        self.assertTrue(failed["history"][0]["restored"])

        rejected = self.request(**stale, expectedRevision=first["revision"])
        self.assertFalse(rejected["ok"], rejected)
        self.assertIn("重新确认", rejected["error"])
        self.assertFalse((self.root / "releases/v3").exists())
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"v1")

        refreshed = self.request()
        self.assertEqual(refreshed["history"], failed["history"])
        self.assertNotEqual(refreshed["revision"], first["revision"])
        fresh = self.request(**self.upload(b"v3", "v3", "v1"), expectedRevision=refreshed["revision"])
        self.assertTrue(fresh["ok"], fresh)
        self.assertEqual((fresh["current"], fresh["previous"]), ("v3", "v1"))
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"v3")

    def test_revision_guard_preserves_idempotent_replay_and_legacy_history(self):
        legacy = self.upload()
        self.assertTrue(self.request(**legacy)["ok"])
        self.assertEqual(self.request()["revision"], legacy["requestId"])
        fresh = self.upload(b"v2", "v2", "v1")
        fresh["expectedRevision"] = legacy["requestId"]
        completed = self.request(**fresh)
        self.assertTrue(completed["ok"], completed)
        self.assertEqual(completed["revision"], fresh["requestId"])
        self.assertTrue(self.request(**fresh)["replayed"])
        conflict = self.request(**dict(fresh, expectedRevision=""))
        self.assertFalse(conflict["ok"])
        self.assertIn("不同操作", conflict["error"])
        self.assertTrue(self.request(**legacy)["replayed"])
        self.assertEqual(len(self.request()["history"]), 2)

    def test_digest_and_unsafe_arguments(self):
        original = self.upload()
        for key, value in (("sha256", "0" * 64), ("sha256", ""), ("version", "../bad"),
                           ("file", "../app"), ("upload", "../take.part"), ("unit", "--foo"),
                           ("healthUrl", "file:///tmp"), ("requestId", "bad")):
            req = dict(self.upload(), **{key: value})
            self.assertFalse(self.request(**req)["ok"], req)
        self.assertTrue((self.home / original["upload"]).exists())
        self.assertFalse((self.root / "current").exists())

    def test_zip_traversal_link_and_size(self):
        link = zipfile.ZipInfo("link")
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for name in ("../x", "/etc/releasedeck-test", "a/../../x", "a\\b", link):
            req = self.upload(bundle((name, "bad")), name="unsafe.zip")
            self.assertFalse(self.request(**req)["ok"])
        with mock.patch.object(runner, "MAX_FILES", 1):
            req = self.upload(bundle(("x", "x"), ("y", "y")), name="big.zip")
            self.assertFalse(self.request(**req)["ok"])
        self.assertFalse((self.root / "current").exists())

    def test_refuse_tampered_rollback_and_pointer(self):
        self.deployed()
        self.deployed(b"v2", "v2", "v1")
        (self.root / "releases/v1/app.jar").write_bytes(b"mutated")
        self.assertFalse(self.rollback("v2")["ok"])
        self.assertEqual(self.request()["current"], "v2")
        (self.root / "current").unlink()
        self.assertTrue(self.request()["pending"])
        self.assertTrue(self.request("logs")["pending"])
        self.assertFalse(self.request("logs")["ok"])
        self.assertFalse(self.request(**self.upload(version="v3", expected="v2"))["ok"])

    def test_automatic_restore_on_health_failure(self):
        self.deployed()
        # 不访问网络。模拟中间版本 HTTP 失败和恢复后的 204。
        response = mock.MagicMock()
        response.__enter__.return_value.status = 204
        with mock.patch.object(runner, "HEALTH_TIMEOUT", 0), \
                mock.patch.object(runner.urllib.request, "build_opener") as builder:
            builder.return_value.open.side_effect = [OSError(), response]
            result = self.request(**self.upload(b"bad", "v2", "v1"), healthUrl="http://localhost/")
        self.assertFalse(result["ok"])
        self.assertFalse(result["pending"])
        self.assertTrue(result["history"][0]["restored"])
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"binary")

    def test_failed_first_install_stops_unit(self):
        with mock.patch.object(runner, "require_inactive"), \
                mock.patch.object(runner, "systemd", side_effect=[False, True]) as systemd:
            result = self.request(**self.upload(), unit="demo.service")
        self.assertFalse(result["ok"])
        self.assertEqual(systemd.call_args_list[-1], mock.call("stop", "demo.service"))
        self.assertFalse(os.path.lexists(self.root / "current"))

    def test_first_install_must_not_take_over_running_unit(self):
        check = subprocess.CompletedProcess([], 0, stdout="LoadState=loaded\nActiveState=active")
        with mock.patch.object(runner.subprocess, "run", return_value=check) as calls:
            self.assertFalse(self.request(**self.upload(), unit="demo.service")["ok"])
            self.assertEqual(calls.call_count, 1)
            self.assertIn("show", calls.call_args.args[0])
        self.deployed()
        self.assertFalse(self.request(**self.upload(version="v2", expected="v1"), unit="another")["ok"])

    def test_failed_restore_blocks_later_changes(self):
        self.deployed()
        with mock.patch.object(runner, "activate", side_effect=ValueError("检查失败")):
            failed = self.request(**self.upload(b"bad", "v2", "v1"))
        self.assertTrue(failed["pending"])
        self.assertFalse(self.request()["ok"])
        self.assertFalse(self.request(**self.upload(version="v3", expected="v1"))["ok"])
        self.assertIn("恢复失败", self.request("logs")["logs"])

    def test_failed_rollback_cannot_reactivate_modified_original(self):
        self.deployed()
        self.deployed(b"v2", "v2", "v1")

        def unhealthy(unit, url):
            # 就绪检查期间，原版本被其他进程改写，不能自动切回并重启它。
            (self.root / "releases/v2/app.jar").write_bytes(b"changed")
            raise ValueError("就绪检查失败")

        with mock.patch.object(runner, "activate", side_effect=unhealthy) as activate:
            failed = self.rollback("v2")
        self.assertFalse(failed["ok"])
        self.assertTrue(failed["pending"])
        self.assertEqual(activate.call_count, 1)
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"binary")
        self.assertFalse(self.request(**self.upload(b"v3", "v3", "v2"))["ok"])
        logs = self.request("logs", logFile=str(self.home / "missing.log"))
        self.assertFalse(logs["ok"])
        self.assertTrue(logs["pending"])
        self.assertEqual(logs["pendingRequestId"], failed["pendingRequestId"])

    def test_interrupted_process_leaves_pending(self):
        self.deployed()
        request = self.upload(b"v2", "v2", "v1")
        # BaseException 模拟强制退出，正常的异常处理与恢复逻辑不会运行。
        with mock.patch.object(runner, "activate", side_effect=KeyboardInterrupt), \
                self.assertRaises(KeyboardInterrupt):
            self.request(**request)
        result = self.request(lookupRequestId=request["requestId"])
        self.assertTrue(result["pending"])
        self.assertEqual(result["pendingRequestId"], request["requestId"])
        self.assertNotIn("queriedChange", result)
        self.assertFalse(self.rollback("v1")["ok"])

    def test_reconnect_checks_exact_request_beyond_recent_history(self):
        first = self.upload()
        self.assertTrue(self.request(**first)["ok"])
        failed = self.upload(b"bad", "bad", "v1")
        with mock.patch.object(runner, "activate", side_effect=[ValueError("检查失败"), "files"]):
            self.assertFalse(self.request(**failed)["ok"])
        # 后续操作已挤出手机的最近 50 条记录，重连仍须能按原请求核对。
        for i in range(2, 52):
            self.deployed(b"ok", f"v{i}", f"v{i-1}")
        result = self.request(lookupRequestId=first["requestId"])
        self.assertEqual(len(result["history"]), 50)
        self.assertEqual(result["current"], "v51")
        self.assertEqual(result["queriedChange"], {
            "requestId": first["requestId"], "ok": True, "action": "deploy", "version": "v1"})
        logs = self.request("logs", lookupRequestId=failed["requestId"])
        self.assertFalse(logs["queriedChange"]["ok"])
        self.assertEqual(logs["queriedChange"]["version"], "bad")
        self.assertNotIn("queriedChange", self.request(lookupRequestId=uuid.uuid4().hex))
        self.assertFalse(self.request(target="另一环境", lookupRequestId=first["requestId"])["ok"])
        self.assertEqual(self.request()["history"], result["history"])

    def test_final_save_failure_never_reports_uncommitted_version(self):
        self.deployed()
        persist = runner.save_state

        def disk_full(root, state):
            if state["pending"]:
                persist(root, state)
            else:
                raise OSError("模拟磁盘耗尽")

        with mock.patch.object(runner, "save_state", side_effect=disk_full):
            failed = self.request(**self.upload(b"v2", "v2", "v1"))
        self.assertFalse(failed["ok"])
        self.assertTrue(failed["pending"])
        self.assertEqual(failed["current"], "v1")
        self.assertEqual(self.request()["pendingVersion"], "v2")

    def test_cannot_downgrade_health_check_from_another_client(self):
        with mock.patch.object(runner, "activate", return_value="http"):
            result = self.request(**self.upload(), healthUrl="https://localhost/ready")
        self.assertTrue(result["ok"])
        self.assertFalse(self.request(**self.upload(version="v2", expected="v1"))["ok"])
        self.assertEqual(self.request()["current"], "v1")

    def test_health_check_cannot_switch_to_another_environment(self):
        dev = "http://localhost:8010/ready"
        prod = "http://localhost:8020/ready"
        with mock.patch.object(runner, "activate", return_value="http") as activate:
            self.assertTrue(self.request(**self.upload(), healthUrl=dev)["ok"])
            second = self.request(**self.upload(b"v2", "v2", "v1"), healthUrl=dev)
            self.assertTrue(second["ok"])
            rejected = self.request(**self.upload(b"v3", "v3", "v2"), healthUrl=prod)
            self.assertFalse(rejected["ok"])
            self.assertFalse(self.rollback("v2", healthUrl=prod)["ok"])
            self.assertEqual(activate.call_count, 2)
            self.assertEqual(self.request()["history"], second["history"])
            self.assertFalse((self.root / "releases/v3").exists())
            self.assertTrue(self.rollback("v2", healthUrl=dev)["ok"])
        self.assertNotIn(dev, (self.root / runner.STATE_FILE).read_text())

    def test_legacy_http_binding_upgraded_only_on_success(self):
        dev = "http://localhost:8010/ready"
        prod = "http://localhost:8020/ready"
        self.deployed()
        marker = self.root / runner.STATE_FILE
        legacy = json.loads(marker.read_text())
        legacy["requiresHttp"] = True
        marker.write_text(json.dumps(legacy))
        with mock.patch.object(runner.urllib.request, "build_opener") as builder:
            self.assertEqual(self.request(healthUrl=dev)["runtime"], "unverified")
            builder.assert_not_called()
        with mock.patch.object(runner, "activate", side_effect=[ValueError("检查失败"), "http"]):
            self.assertFalse(self.request(**self.upload(b"v2", "v2", "v1"), healthUrl=dev)["ok"])
        with mock.patch.object(runner, "activate", return_value="http"):
            self.assertFalse(self.request(**self.upload(b"v3", "v3", "v1"))["ok"])
            self.assertTrue(self.request(**self.upload(b"v3", "v3", "v1"), healthUrl=prod)["ok"])
            self.assertFalse(self.rollback("v3", healthUrl=dev)["ok"])
            self.assertTrue(self.rollback("v3", healthUrl=prod)["ok"])

    def test_status_probe_uses_only_matching_bindings_and_never_writes(self):
        config = dict(unit="demo.service", healthUrl="http://localhost:8010/ready")
        with mock.patch.object(runner, "require_inactive"), \
                mock.patch.object(runner, "activate", return_value="http"):
            self.assertTrue(self.request(**self.upload(), **config)["ok"])
        marker = self.root / runner.STATE_FILE
        original = marker.read_bytes()
        with mock.patch.object(runner, "systemd", return_value=True) as service, \
                mock.patch.object(runner.urllib.request, "build_opener") as builder, \
                mock.patch.object(runner, "save_state") as save:
            self.assertEqual(self.request(**dict(config, unit="other"))["runtime"], "unverified")
            self.assertEqual(self.request(unit="demo")["runtime"], "unverified")
            self.assertEqual(self.request(unit="demo", healthUrl="http://localhost:8020/ready")["runtime"],
                             "unverified")
            self.assertNotIn("runtime", self.request("logs", healthUrl=config["healthUrl"]))
            service.assert_not_called()
            builder.assert_not_called()
            get = builder.return_value.open
            response = mock.MagicMock()
            response.__enter__.return_value.status = 204
            get.side_effect = [response, TimeoutError()]
            self.assertEqual(self.request(**config)["runtime"], "http_ok")
            timed_out = self.request(**config)
            self.assertEqual(timed_out["runtime"], "unhealthy")
            self.assertTrue(timed_out["ok"])
            self.assertEqual(timed_out["current"], "v1")
            self.assertEqual(get.call_args_list, [mock.call(config["healthUrl"], timeout=3)] * 2)
            service.return_value = False
            self.assertEqual(self.request(**config)["runtime"], "unhealthy")
            self.assertEqual(get.call_count, 2)
            self.assertEqual(service.call_args_list, [mock.call("is-active", "demo.service")] * 3)
            save.assert_not_called()
        self.assertEqual(marker.read_bytes(), original)

    def test_status_probe_skips_unpublished_files_and_pending_units(self):
        with mock.patch.object(runner, "systemd") as service, \
                mock.patch.object(runner, "require_inactive"), \
                mock.patch.object(runner, "activate", return_value="systemd"):
            self.assertEqual(self.request(unit="demo")["runtime"], "unverified")
            self.deployed()
            self.assertEqual(self.request()["runtime"], "files")
            target = dict(root="~/unit", unit="demo")
            self.assertTrue(self.request(**self.upload(), **target)["ok"])
            service.assert_not_called()
            service.side_effect = [True, subprocess.TimeoutExpired("systemctl", 4)]
            self.assertEqual(self.request(**target)["runtime"], "systemd_active")
            self.assertEqual(self.request(**target)["runtime"], "unhealthy")
            (self.home / "unit/current").unlink()
            pending = self.request(**target)
            self.assertEqual(pending["runtime"], "unverified")
            self.assertTrue(pending["pending"])
            self.assertEqual(service.call_count, 2)

    def test_journal_is_scoped_to_bound_unit(self):
        with mock.patch.object(runner, "require_inactive"), \
                mock.patch.object(runner, "activate", return_value="systemd"):
            self.assertTrue(self.request(**self.upload(), unit="demo.service")["ok"])
        journal = subprocess.CompletedProcess([], 0, stdout=b"ok\n")
        with mock.patch.object(runner.subprocess, "run", return_value=journal) as read:
            self.assertFalse(self.request("logs", unit="prod.service")["ok"])
            read.assert_not_called()
            self.assertEqual(self.request("logs", unit="demo")["logs"], "ok")
            read.assert_called_once()

    def test_runtime_probe_and_change_cannot_mix_versions(self):
        config = dict(healthUrl="http://localhost:8010/ready")
        with mock.patch.object(runner, "activate", return_value="http"):
            first = self.request(**self.upload(), **config)
        self.assertTrue(first["ok"])
        upload = self.upload(b"v2", "v2", "v1")

        # 每次请求都独立打开目录。探测过程中另一连接不能切换版本，反向亦然。
        def during_status(unit, url):
            self.assertTrue(self.request(**upload, **config)["busy"])
            return True

        def during_change(unit, url):
            for action in ("status", "logs"):
                result = self.request(action, **config)
                self.assertTrue(result["busy"])
                self.assertNotIn("runtime", result)
            return "http"

        with mock.patch.object(runner, "probe", side_effect=during_status):
            status = self.request(**config)
        self.assertEqual((status["current"], status["runtime"]), ("v1", "http_ok"))
        with mock.patch.object(runner, "activate", side_effect=during_change):
            second = self.request(**upload, **config)
        self.assertTrue(second["ok"], second)
        self.assertEqual(second["current"], "v2")

    def test_log_byte_limit_and_redaction_survive_truncated_lines(self):
        self.deployed()
        log = self.home / "service.log"
        log.write_bytes(b"token=" + b"x" * runner.LOG_BYTES + b"\nhealthy\n")
        self.assertEqual(self.request("logs", logFile=str(log))["logs"], "healthy")
        log.write_bytes(b"bad \xff\n" * 100 + b"z" * (runner.LOG_BYTES - 600))
        tail = self.request("logs", logFile=str(log))["logs"]
        self.assertLessEqual(len(tail.encode()), runner.LOG_BYTES)
        self.assertTrue(tail.endswith("z" * 100))

    def test_concurrent_clients_and_log_filter(self):
        self.deployed()
        lock = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(self.request(**self.upload(version="v2", expected="v1"))["busy"])
        finally:
            os.close(lock)
        log = self.home / "service.log"
        log.write_text("old\n" * 300 + "token=abc\nAuthorization: Bearer secret-value\n")
        result = self.request("logs", logFile=str(log))
        self.assertTrue(result["ok"])
        self.assertEqual(len(result["logs"].splitlines()), 200)
        self.assertNotIn("abc", result["logs"])
        self.assertNotIn("secret-value", result["logs"])
        self.assertNotIn("value", runner.redact('{"password":"first value","Authorization":"Bearer value"}'))


if __name__ == "__main__":
    unittest.main()
