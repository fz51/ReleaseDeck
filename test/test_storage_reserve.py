"""项目卷预留。所有写入均在临时 HOME，容量与卷身份由测试模拟。"""

from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest import mock
import uuid
import zipfile

if __package__:
    from .test_runner_storage import archive, capacity, runner
else:
    from test_runner_storage import archive, capacity, runner


RESERVE = 8192


class StorageReserveTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.home = Path(work.name).resolve()
        self.root = self.home / "app"
        self.inbox = self.home / ".releasedeck-inbox"
        self.inbox.mkdir(mode=0o700)
        env = mock.patch.dict(os.environ, HOME=str(self.home))
        env.start()
        self.addCleanup(env.stop)
        self.base = dict(target="reserve-test", root="~/app", action="status")
        self.check = dict(self.base, preflight=True, version="v1",
                          artifactKind="file", artifactBytes=64)

    def upload(self, content=b"new", *, name="app.jar", version="v2", **extra):
        before = runner.run(self.base)
        rid = uuid.uuid4().hex
        path = self.inbox / (rid + ".part")
        path.write_bytes(content)
        return dict(self.base, action="deploy", version=version, requestId=rid,
                    expected=before["current"], expectedRevision=before["revision"],
                    upload=str(path.relative_to(self.home)), file=name,
                    sha256=hashlib.sha256(content).hexdigest(),
                    batch=dict(id=uuid.uuid4().hex, manifest="a" * 64, index=0), **extra)

    def seed(self):
        req = self.upload(b"original", version="v1")
        result = runner.run(req)
        self.assertTrue(result["ok"], result)
        return req

    @contextmanager
    def volumes(self, target, inbox=None):
        # 每个列表按暂存、可选的解压、切换前给出当时尚可用的空间。
        original_stat = Path.stat
        target_free = iter(target)
        inbox_free = iter(inbox) if inbox is not None else None

        def device(path, *args, **kwargs):
            meta = original_stat(path, *args, **kwargs)
            if inbox_free is not None and path == self.inbox:
                fields = list(meta)
                fields[stat.ST_DEV] += 1
                return os.stat_result(fields)
            return meta

        def usage(path):
            return capacity(next(inbox_free if path == self.inbox else target_free))

        with mock.patch.object(Path, "stat", device), \
                mock.patch.object(runner.shutil, "disk_usage", side_effect=usage) as calls:
            yield calls

    def assert_blocked(self, req, result, stage):
        self.assertFalse(result["ok"], result)
        self.assertFalse(result["pending"], result)
        self.assertIn(stage, result["error"])
        self.assertEqual(result["current"], "v1")
        self.assertEqual(result["revision"], req["requestId"])
        self.assertFalse(result["history"][0]["ok"])
        self.assertEqual((self.root / "current").readlink(), Path("releases/v1"))
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"original")
        self.assertEqual(set(p.name for p in self.root.iterdir()),
                         {runner.STATE_FILE, "current", "releases"})
        self.assertEqual(list((self.root / "releases").iterdir()), [self.root / "releases/v1"])
        self.assertEqual(list(self.inbox.iterdir()), [])
        state = json.loads((self.root / runner.STATE_FILE).read_bytes())
        self.assertIsNone(state["pending"])
        self.assertEqual(set(state["artifacts"]), {"v1"})
        self.assertEqual(set(state["digests"]), {"v1"})
        replay = runner.run(req)
        self.assertTrue(replay["replayed"])
        self.assertFalse(replay["ok"])
        self.assertEqual(replay["error"], result["error"])

    def test_preflight_echo_only_never_deducts_reserve_or_writes(self):
        with self.volumes([128] * 3):
            old = runner.run(self.check)["preflight"]
            self.assertTrue(old["ready"])
            self.assertEqual(old["storage"]["targetFree"], 128)
            self.assertNotIn("storageReserveBytes", old)
            for amount in (1, 1 << 40):
                report = runner.run(dict(self.check, storageReserveBytes=amount))["preflight"]
                self.assertEqual(report.pop("storageReserveBytes"), amount)
                self.assertEqual(report, old)
        with self.volumes([127], [64]):
            report = runner.run(dict(self.check, storageReserveBytes=RESERVE))["preflight"]
            self.assertTrue(report["ready"])
            self.assertEqual(report["storage"]["targetFree"], 127)
            self.assertEqual(report["storage"]["inboxFree"], 64)
        with self.volumes([127]):
            failed = runner.run(dict(self.check, storageReserveBytes=1))["preflight"]
            self.assertFalse(failed["ready"])
            self.assertEqual(failed["storageReserveBytes"], 1)
        denied = runner.run(dict(self.check, root="~/../app", storageReserveBytes=RESERVE))
        self.assertFalse(denied["ok"])
        self.assertFalse(denied["preflight"]["ready"])
        self.assertEqual(denied["preflight"]["storageReserveBytes"], RESERVE)
        self.assertNotIn("storage", denied["preflight"])
        self.assertFalse(self.root.exists())
        self.assertEqual(list(self.inbox.iterdir()), [])

    def test_unchanged_skips_capacity_and_still_echoes_capability(self):
        seed = self.seed()
        check = dict(self.check, artifactBytes=len(b"original"), artifactSha256=seed["sha256"],
                     storageReserveBytes=RESERVE)
        with self.volumes([]) as usage:
            report = runner.run(check)["preflight"]
            usage.assert_not_called()
        self.assertTrue(report["ready"])
        self.assertNotIn("storage", report)
        self.assertEqual(report["storageReserveBytes"], RESERVE)

    def test_invalid_fields_and_actions_rejected_before_any_write(self):
        req = self.upload()
        for bad in (None, True, False, 0, -1, 1.0, "10", [], {}, (1 << 40) + 1):
            with self.subTest(value=bad):
                result = runner.run(dict(self.check, storageReserveBytes=bad))
                self.assertFalse(result["ok"])
                self.assertFalse(result["preflight"]["ready"])
                self.assertNotIn("storageReserveBytes", result["preflight"])
                with self.assertRaises(ValueError):
                    runner.run(dict(req, storageReserveBytes=bad))
        single = dict(req)
        del single["batch"]
        for illegal in (self.base, dict(self.base, preflight=False),
                        dict(self.base, action="logs"), single, dict(req, action="rollback")):
            with self.assertRaises(ValueError):
                runner.run(dict(illegal, storageReserveBytes=1))
        self.assertFalse(self.root.exists())
        self.assertEqual((self.home / req["upload"]).read_bytes(), b"new")

    def test_staging_checks_real_length_and_each_volume_without_recharging_upload(self):
        self.seed()
        for target, inbox, volume in [
                ([RESERVE + 2], None, "部署"),
                ([RESERVE + 2], [RESERVE], "部署"),
                ([RESERVE + 3], [RESERVE - 1], "收件箱")]:
            with self.subTest(volume=volume, inbox=inbox):
                req = self.upload(storageReserveBytes=RESERVE, artifactBytes=1)
                with self.volumes(target, inbox):
                    result = runner.run(req)
                self.assert_blocked(req, result, "暂存阶段")
                self.assertIn(volume, result["error"])
                self.assertIn("预留 8,192 字节", result["error"])
                self.assertIn("缺口 1 字节", result["error"])
        req = self.upload(storageReserveBytes=RESERVE)
        with self.volumes([RESERVE + 3, RESERVE], [RESERVE, RESERVE]) as usage:
            result = runner.run(req)
            self.assertTrue(result["ok"], result)
            self.assertEqual(usage.call_count, 4)
        self.assertEqual((self.root / "current/app.jar").read_bytes(), b"new")

    def test_zip_uses_verified_archive_not_client_estimate_and_accepts_exact_space(self):
        self.seed()
        data = archive()
        for required in (0, runner.MAX_UNPACKED):
            req = self.upload(data, name="SITE.ZIP", storageReserveBytes=RESERVE,
                              artifactBytes=1, expandedBytes=required)
            if required == 0:
                with self.volumes([RESERVE + len(data), RESERVE + 4095]), \
                        mock.patch.object(zipfile.ZipFile, "open") as extract:
                    result = runner.run(req)
                    extract.assert_not_called()
                self.assert_blocked(req, result, "ZIP 解压阶段")
                self.assertIn("需新增 4,096 字节", result["error"])
                self.assertIn("缺口 1 字节", result["error"])
            else:
                with self.volumes([RESERVE + len(data), RESERVE + 4096, RESERVE]) as usage:
                    result = runner.run(req)
                    self.assertTrue(result["ok"], result)
                    self.assertEqual(usage.call_count, 3)
                self.assertEqual((self.root / "current/site/data").read_bytes(), b"b" * 96)

    def test_final_check_before_publication_covers_both_volumes_and_preserves_live_version(self):
        self.seed()
        for name, content, inbox in (("app.jar", b"new", None),
                                    ("site.zip", archive(), None),
                                    ("site.zip", archive(), [RESERVE, RESERVE, RESERVE - 1])):
            with self.subTest(name=name, split=inbox is not None):
                req = self.upload(content, name=name, storageReserveBytes=RESERVE)
                free = [RESERVE + len(content)]
                if name.endswith(".zip"):
                    free.append(RESERVE + 4096)
                free.append(RESERVE if inbox else RESERVE - 1)
                with self.volumes(free, inbox), mock.patch.object(runner, "switch") as switch, \
                        mock.patch.object(runner, "activate") as activate:
                    result = runner.run(req)
                    switch.assert_not_called()
                    activate.assert_not_called()
                self.assert_blocked(req, result, "切换前")
                self.assertIn("收件箱" if inbox else "部署", result["error"])
                self.assertIn("需新增 0 字节", result["error"])
                self.assertIn("缺口 1 字节", result["error"])

    def test_cutover_accounts_for_pending_state_and_released_zip_copy(self):
        self.seed()
        data = archive()
        req = self.upload(data, name="app.zip", storageReserveBytes=RESERVE)
        intents = []

        def available(path):
            state = json.loads((self.root / runner.STATE_FILE).read_bytes())
            if state["pending"]:
                intents.append((state["pending"]["requestId"], state["current"],
                                list(self.root.glob("*/source")), list(self.inbox.iterdir())))
                return capacity(RESERVE - 1)
            return capacity(RESERVE + 4096)

        with mock.patch.object(runner.shutil, "disk_usage", side_effect=available):
            result = runner.run(req)
        self.assertEqual(intents, [(req["requestId"], "v1", [], [])])
        self.assert_blocked(req, result, "切换前")

    def test_unknown_capacity_or_bad_checksum_fails_closed(self):
        self.seed()
        req = self.upload(storageReserveBytes=RESERVE)
        with mock.patch.object(runner.shutil, "disk_usage", side_effect=[
                capacity(RESERVE + 3), OSError("private-path")]):
            result = runner.run(req)
        self.assert_blocked(req, result, "切换前")
        self.assertNotIn("private-path", result["error"])
        data = archive()
        bad = self.upload(data, name="site.zip", storageReserveBytes=RESERVE)
        bad["sha256"] = "0" * 64
        with self.volumes([RESERVE + len(data)]), mock.patch.object(runner.zipfile, "ZipFile") as opened:
            result = runner.run(bad)
            opened.assert_not_called()
        self.assert_blocked(bad, result, "SHA-256")

    def test_signature_binds_reserve_and_legacy_replay_and_rollback_ignore_capacity(self):
        seed = self.seed()
        legacy = {k: seed.get(k) for k in ("action", "expected", "version", "sha256", "file",
                                         "unit", "healthUrl", "expectedRevision", "batch")}
        signature = hashlib.sha256(json.dumps(legacy, sort_keys=True).encode()).hexdigest()
        self.assertEqual(runner.run(seed)["history"][0]["signature"], signature)
        self.assertFalse(runner.run(dict(seed, storageReserveBytes=1))["ok"])
        amount = 1 << 40
        req = self.upload(storageReserveBytes=amount)
        with self.volumes([amount + 3, amount]):
            result = runner.run(req)
            self.assertTrue(result["ok"], result)
        without = dict(req)
        del without["storageReserveBytes"]
        with self.volumes([]) as usage:
            self.assertTrue(runner.run(req)["replayed"])
            for altered in (without, dict(req, storageReserveBytes=amount - 1)):
                blocked = runner.run(altered)
                self.assertFalse(blocked["ok"])
                self.assertIn("不同操作", blocked["error"])
            back = dict(self.base, action="rollback", batch=req["batch"], requestId=uuid.uuid4().hex,
                        expected="v2", expectedRevision=result["revision"], version="v1")
            with self.assertRaises(ValueError):
                runner.run(dict(back, storageReserveBytes=1))
            restored = runner.run(back)
            self.assertTrue(restored["ok"], restored)
            self.assertEqual(restored["current"], "v1")
            usage.assert_not_called()


if __name__ == "__main__":
    unittest.main()
