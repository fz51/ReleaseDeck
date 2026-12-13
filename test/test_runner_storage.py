"""仅在临时 HOME 与模拟卷上检查上传、暂存、解压及原版本保护。"""

import hashlib
import io
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import uuid
import zipfile

if __package__:
    from .test_runner import runner
else:
    from test_runner import runner


def capacity(free):
    return SimpleNamespace(free=free)


def archive():
    output = io.BytesIO()
    with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr('site/', b'')
        z.writestr('site/index', b'a' * 4000)
        z.writestr('site/data', b'b' * 96)
    return output.getvalue()


class RunnerStorageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.home / 'app'
        self.inbox = self.home / '.releasedeck-inbox'
        self.inbox.mkdir(mode=0o700)
        env = mock.patch.dict(os.environ, HOME=str(self.home))
        env.start()
        self.addCleanup(env.stop)
        self.base = dict(root='~/app', target='storage-test')

    def check(self, size=64, **extra):
        status = runner.run(dict(self.base, action='status', preflight=True,
                                 version='v1', artifactBytes=size, **extra))
        self.assertTrue(status['ok'], status)
        report = status['preflight']
        storage, = (c for c in report['checks'] if c['label'] == '可用空间')
        self.assertEqual(report['ready'], storage['state'] != 'fail', report)
        return storage['state'], storage['detail']

    def upload(self, content, name='app.zip', version='v2', before='v1', **extra):
        request = uuid.uuid4().hex
        upload = self.inbox / (request + '.part')
        upload.write_bytes(content)
        return dict(self.base, action='deploy', version=version, expected=before,
                    requestId=request, upload=str(upload.relative_to(self.home)),
                    sha256=hashlib.sha256(content).hexdigest(), file=name, **extra)

    def assertUnchanged(self, request, result):
        self.assertFalse(result['ok'], result)
        self.assertFalse(result['pending'])
        self.assertEqual(result['current'], 'v1')
        self.assertEqual(result['history'][0]['requestId'], request['requestId'])
        self.assertFalse(result['history'][0]['ok'])
        self.assertEqual((self.root / 'current').readlink(), Path('releases/v1'))
        self.assertEqual((self.root / 'current/app.jar').read_bytes(), b'original')
        self.assertFalse((self.root / 'releases/v2').exists())
        self.assertEqual(set(p.name for p in self.root.iterdir()),
                         {runner.STATE_FILE, 'current', 'releases'})
        self.assertFalse((self.home / request['upload']).exists())

    def test_single_file_and_unknown_inputs_do_not_claim_zip_inspection(self):
        with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(128)):
            state, detail = self.check(artifactKind='file')
            self.assertEqual(state, 'ok')
            self.assertIn('单文件无需解压', detail)
            self.assertIn('峰值 128 字节', detail)
            self.assertEqual(self.check(artifactKind='file', expandedBytes=0)[0], 'fail')
            self.assertEqual(self.check(artifactKind='zip')[0], 'fail')
            self.assertEqual(self.check(artifactKind='unknown')[0], 'fail')
            self.assertEqual(self.check()[0], 'warn')

    def test_skip_only_when_version_digest_and_tree_match(self):
        content = archive()
        request = self.upload(content, 'site.zip', 'v1', '')
        self.assertTrue(runner.run(request)['ok'])
        with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(0)):
            fields = dict(artifactKind='zip', expandedBytes=4096, artifactSha256=request['sha256'])
            state, detail = self.check(len(content), **fields)
            self.assertEqual(state, 'ok')
            self.assertIn('无需上传', detail)
            def blocked():
                result = runner.run(dict(self.base, action='status', preflight=True, version='v1',
                                         artifactBytes=len(content), **fields))
                self.assertFalse(result['preflight']['ready'])
                self.assertTrue(any(c['label'] == '可用空间' and c['state'] == 'fail'
                                    for c in result['preflight']['checks']))
            fields['artifactSha256'] = '0' * 64
            blocked()
            fields['artifactSha256'] = request['sha256']
            (self.root / 'current/site/index').write_bytes(b'changed')
            blocked()

    def test_batch_samples_do_not_expose_paths_or_change_legacy_result(self):
        def check(**extra):
            return runner.run(dict(self.base, action='status', preflight=True, version='v1',
                                   artifactBytes=100, **extra))['preflight']
        with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(250)):
            self.assertNotIn('storage', check())
            self.assertNotIn('storage', check(artifactKind='zip', expandedBytes=160))
            for fields in [dict(artifactKind='file'), dict(artifactKind='zip', expandedBytes=150)]:
                self.assertEqual(check(**fields)['storage'],
                                 dict(target=self.home.stat().st_dev, inbox=self.inbox.stat().st_dev,
                                      targetFree=250, inboxFree=250))

    def test_shared_device_counts_peak_not_sum(self):
        # 原上传在校验副本解压前释放；两阶段分别达到 128 和 64+expanded。
        for expanded, peak, phase in [(0, 128, '暂存'), (15, 128, '暂存'),
                                      (64, 128, '暂存'), (240, 304, 'ZIP 解压')]:
            with self.subTest(expanded=expanded):
                with mock.patch.object(runner.shutil, 'disk_usage',
                                       return_value=capacity(peak - 1)) as usage:
                    state, detail = self.check(expandedBytes=expanded)
                    self.assertEqual(state, 'fail', detail)
                    self.assertIn('缺口 1 字节', detail)
                    self.assertIn(phase + '阶段', detail)
                    self.assertIn(f'峰值 {peak} 字节', detail)
                    usage.assert_called_once_with(self.home)
                with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(peak)):
                    state, detail = self.check(expandedBytes=expanded)
                    self.assertEqual(state, 'ok', detail)
                    self.assertIn(f'已计入 ZIP 解压 {expanded} 字节', detail)
        self.assertFalse(self.root.exists())
        self.assertFalse(list(self.inbox.iterdir()))

    def test_separate_devices_check_both_even_when_both_lack_space(self):
        original_stat = Path.stat

        def device(path, *args, **kwargs):
            meta = original_stat(path, *args, **kwargs)
            if path == self.inbox:
                return SimpleNamespace(st_dev=meta.st_dev + 1, st_mode=meta.st_mode)
            return meta

        with mock.patch.object(Path, 'stat', device):
            for upload, deploy in [(64, 304), (64, 303), (62, 304), (62, 303)]:
                with self.subTest(upload=upload, deploy=deploy):
                    free = {self.inbox: upload, self.home: deploy}
                    with mock.patch.object(runner.shutil, 'disk_usage',
                                           side_effect=lambda path: capacity(free[path])):
                        state, detail = self.check(expandedBytes=240)
                    self.assertEqual(state, 'ok' if (upload, deploy) == (64, 304) else 'fail')
                    self.assertIn(f'收件箱磁盘可用 {upload} 字节，内容峰值 64 字节', detail)
                    self.assertIn(f'部署磁盘可用 {deploy} 字节，内容峰值 304 字节', detail)
                    self.assertEqual('缺口 1 字节' in detail, deploy < 304)
                    self.assertEqual('缺口 2 字节' in detail, upload < 64)
            with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(64)):
                self.assertEqual(self.check()[0], 'warn')
                self.assertEqual(self.check(expandedBytes=0)[0], 'ok')

    def test_missing_is_distinct_from_zero_and_expansion_is_a_bounded_integer(self):
        with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(128)):
            state, detail = self.check()
            self.assertEqual(state, 'warn')
            self.assertIn('ZIP 解压另需空间', detail)
            self.assertNotIn('已计入 ZIP 解压', detail)
            self.assertEqual(self.check(expandedBytes=0)[0], 'ok')
        for invalid in (None, True, False, 0.0, -1, '50', [], {}, runner.MAX_UNPACKED + 1):
            with self.subTest(invalid=invalid):
                state, detail = self.check(expandedBytes=invalid)
                self.assertEqual(state, 'fail', detail)
                self.assertIn('ZIP 解压', detail)
        maximum = runner.MAX_UNPACKED
        with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(maximum * 2)):
            state, detail = self.check(maximum, expandedBytes=maximum)
            self.assertEqual(state, 'ok')
            self.assertIn('峰值 4,294,967,296 字节', detail)
        with mock.patch.object(runner.shutil, 'disk_usage', side_effect=OSError()):
            self.assertEqual(self.check(expandedBytes=0)[0], 'fail')

    def test_deploy_recomputes_zip_after_checksum_and_before_first_entry(self):
        self.assertTrue(runner.run(self.upload(b'original', 'app.jar', 'v1', ''))['ok'])
        data = archive()
        self.assertLess(len(data), 4096)
        for fields in ({}, {'expandedBytes': 0, 'artifactBytes': 1}):
            with self.subTest(fields=fields):
                request = self.upload(data, 'APP.ZIP', **fields)
                with mock.patch.object(runner.shutil, 'disk_usage', side_effect=[
                        capacity(len(data)), capacity(4095)]), \
                        mock.patch.object(zipfile.ZipFile, 'open') as read_entry, \
                        mock.patch.object(runner, 'activate') as activate:
                    result = runner.run(request)
                    read_entry.assert_not_called()
                    activate.assert_not_called()
                self.assertUnchanged(request, result)
                self.assertIn('ZIP 解压阶段', result['error'])
                self.assertIn('4,096 字节', result['error'])
                self.assertIn('缺口 1 字节', result['error'])
                self.assertTrue(runner.run(request)['replayed'])

        # 此时收件箱原件已清理、校验副本占用已体现在磁盘剩余量中。
        request = self.upload(data, expandedBytes=runner.MAX_UNPACKED)
        with mock.patch.object(runner.shutil, 'disk_usage', side_effect=[
                capacity(len(data)), capacity(4096)]):
            result = runner.run(request)
        self.assertTrue(result['ok'], result)
        self.assertEqual((self.root / 'current/site/data').read_bytes(), b'b' * 96)

    def test_single_file_staging_is_a_copy_then_rename_and_never_unpacked(self):
        # JAR 也可能是有效的 ZIP 数据，执行器只按部署文件名决定解压。
        data = archive()
        request = self.upload(data, 'app.jar', 'v1', '', expandedBytes=runner.MAX_UNPACKED)
        with mock.patch.object(runner.shutil, 'disk_usage', side_effect=[capacity(len(data))]) as usage:
            result = runner.run(request)
            usage.assert_called_once()
        self.assertTrue(result['ok'], result)
        self.assertEqual((self.root / 'current/app.jar').read_bytes(), data)

    def test_staged_length_cannot_grow_or_shrink_after_the_capacity_check(self):
        self.assertTrue(runner.run(self.upload(b'original', 'app.jar', 'v1', ''))['ok'])
        for changed in (b'payload-extended', b'tiny'):
            request = self.upload(b'payload', 'app.jar')

            def free(_):
                (self.home / request['upload']).write_bytes(changed)
                return capacity(7)

            with mock.patch.object(runner.shutil, 'disk_usage', side_effect=free):
                result = runner.run(request)
            self.assertUnchanged(request, result)
            self.assertIn('暂存期间上传文件长度变化', result['error'])

    def test_actual_unpacked_limit_still_applies_without_a_client_estimate(self):
        self.assertTrue(runner.run(self.upload(b'original', 'app.jar', 'v1', ''))['ok'])
        data = archive()
        request = self.upload(data)
        with mock.patch.object(runner, 'MAX_UNPACKED', len(data)), \
                mock.patch.object(zipfile.ZipFile, 'open') as read_entry:
            result = runner.run(request)
            read_entry.assert_not_called()
        self.assertUnchanged(request, result)
        self.assertIn('ZIP 解压后超过', result['error'])

    def test_insufficient_staging_and_unverified_or_unreadable_archive_do_not_switch(self):
        self.assertTrue(runner.run(self.upload(b'original', 'app.jar', 'v1', ''))['ok'])
        for name in ('app.zip', 'app.jar'):
            request = self.upload(b'payload', name, artifactBytes=1)
            with mock.patch.object(runner.shutil, 'disk_usage', return_value=capacity(5)):
                result = runner.run(request)
            self.assertUnchanged(request, result)
            self.assertIn('暂存阶段', result['error'])
            self.assertIn('缺口 2 字节', result['error'])
        data = archive()
        request = self.upload(data)
        request['sha256'] = '0' * 64
        with mock.patch.object(runner.shutil, 'disk_usage', side_effect=[capacity(len(data))]), \
                mock.patch.object(zipfile, 'ZipFile') as opened:
            result = runner.run(request)
            opened.assert_not_called()
        self.assertUnchanged(request, result)
        self.assertIn('SHA-256', result['error'])
        request = self.upload(data)
        with mock.patch.object(runner.shutil, 'disk_usage', side_effect=[
                capacity(len(data)), OSError('sensitive-fixture-only')]):
            result = runner.run(request)
        self.assertUnchanged(request, result)
        self.assertIn('ZIP 解压阶段', result['error'])
        self.assertNotIn('sensitive-fixture-only', result['error'])


if __name__ == '__main__':
    unittest.main()
