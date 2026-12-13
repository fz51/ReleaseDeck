"""Offline Windows acceptance contracts and inert PowerShell copy fixtures.

Linux can check the build/configuration contracts. The real copier tests run
where PowerShell 7 is already installed; no toolchain or program is downloaded.
These tests do not claim to replace native ordinary-user upgrade acceptance.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / 'tools' / 'windows_e2e'
PWSH = shutil.which('pwsh')


class WindowsAcceptanceContracts(unittest.TestCase):
    def test_isolated_build_uses_complete_vendor_copy_and_locked_offline_inputs(self):
        script = (TOOLS / 'run.ps1').read_text(encoding='utf-8')
        helper = (TOOLS / 'copy_core.ps1').read_text(encoding='utf-8')
        self.assertIn(". (Join-Path $PSScriptRoot 'copy_core.ps1')", script)
        copy = script.index('Copy-CoreSources -Source $core -Destination $coreCopy')
        restore = script.index('pub get --offline --enforce-lockfile')
        build = script.index('build windows --release --no-pub')
        self.assertLess(copy, restore)
        self.assertLess(restore, build)
        # Each Flutter asset must also exist in both isolated source copies.
        spec = (ROOT / 'pubspec.yaml').read_text(encoding='utf-8')
        assets = re.findall(r'^ +\- (assets/[^\s]+)\s*$', spec, re.MULTILINE)
        self.assertIn('assets/go-LICENSE.txt', assets)
        for asset in assets:
            self.assertTrue((ROOT / asset).is_file())
            self.assertIn("'" + asset.replace('/', '\\') + "'", script[:restore])
        # A missing modules.txt breaks -mod=vendor before compilation; a missing
        # assembly input can instead break linking despite a successful go list.
        self.assertTrue((ROOT / 'core/vendor/modules.txt').is_file())
        self.assertTrue(list((ROOT / 'core/vendor').rglob('*.s')))
        self.assertIn("$vendor = $parts[0] -ieq 'vendor'", helper)
        self.assertNotIn("$file.Extension -ne '.go'", script)
        self.assertIn('-mod=vendor', (ROOT / 'windows/CMakeLists.txt').read_text())

    def test_preservation_fixture_sets_new_options_to_non_default_values(self):
        fixture = (TOOLS / 'configuration.dart').read_text(encoding='utf-8')
        for field, value, guard in (
            ('showHiddenRemote', 'false', 'options.showHiddenRemote ||'),
            ('dailyCheck', 'true', '!options.dailyCheck ||'),
            ('preflightParallelism', '4', 'options.preflightParallelism != 4 ||'),
            ('storageReserveMiB', '1024', 'options.storageReserveMiB != 1024 ||'),
        ):
            with self.subTest(field=field):
                self.assertRegex(fixture, rf'\b{field}:\s*{value}\b')
                self.assertIn(guard, fixture)
        self.assertIn('options.storageReserveInvalid ||', fixture)
        # Per-operation credentials remain disabled even while a non-default
        # stored parallelism value is checked for preservation.
        self.assertRegex(fixture, r'\bsessionMinutes:\s*0\b')
        app = (TOOLS / 'app.dart').read_text(encoding='utf-8')
        self.assertIn("persisted['flutter.releaseDeck.preferences.v1'] != preferencesJSON", app)
        self.assertIn('!matchesConfigurationSnapshot(', app)

    def test_production_workflow_keeps_test_keys_out_and_checks_all_python_tests(self):
        workflow = (ROOT / '.github/workflows/preview.yml').read_text(encoding='utf-8')
        self.assertIn("python3 -m unittest discover -s test -p 'test_*.py'", workflow)
        self.assertNotIn('-tags acceptance', workflow)
        self.assertNotIn('main.testPublicKey', workflow)
        self.assertNotIn('-t tools/windows_e2e/app.dart', workflow)
        self.assertRegex((ROOT / 'tools/winupdate/key_release.go').read_text(),
                         r'const publisherKey = ""')
        script = (TOOLS / 'run.ps1').read_text(encoding='utf-8')
        self.assertIn('-tags acceptance', script)
        self.assertIn('Build-Release 401', script)
        self.assertIn('Build-Release 402', script)
        self.assertIn('Assert-EmptyProfile', script)
        self.assertIn("'S-1-5-32-544'", script)


@unittest.skipUnless(PWSH, 'PowerShell 7 is required for actual copier fixtures')
class WindowsCoreCopy(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory(prefix='windows-copy-')
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name).resolve()
        self.source = self.root / '审查 源码'
        self.destination = self.root / '隔离 副本'
        self.source.mkdir()
        self.files = {
            'go.mod': b'module offline-fixture\n\ngo 1.24.0\n',
            'go.sum': b'',
            'engine.go': b'package core\n',
            'cmd/deck-core/main.go': b'package main\nfunc main() {}\n',
            'vendor/modules.txt': b'# local inert dependency fixture\n',
            'vendor/example.test/dep/value.go': b'package dep\n',
            'vendor/example.test/dep/value_amd64.s': b'// inert assembly fixture\n',
            'vendor/example.test/dep/include.h': b'/* inert header */\n',
            'vendor/example.test/dep/LICENSE': b'fixture license\n',
            'vendor/example.test/dep/fixture.txt': b'embedded bytes\x00\xff',
        }
        for name, content in self.files.items():
            self.put(name, content)
        self.driver = self.root / 'driver.ps1'
        self.driver.write_text('''param([string]$Script, [string]$Source, [string]$Destination)
$ErrorActionPreference = 'Stop'
try {
    . $Script
    Copy-CoreSources -Source $Source -Destination $Destination
    exit 0
} catch {
    Write-Output 'COPY_REJECTED'
    exit 3
}
''', encoding='utf-8')

    def put(self, name, content):
        target = self.source / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
        return target

    def copy(self, *, success=True, source=None, destination=None):
        env = {**os.environ, 'POWERSHELL_TELEMETRY_OPTOUT': '1',
               'POWERSHELL_UPDATECHECK': 'Off'}
        result = subprocess.run(
            [PWSH, '-NoLogo', '-NoProfile', '-NonInteractive', '-File', str(self.driver),
             '-Script', str(TOOLS / 'copy_core.ps1'),
             '-Source', str(source or self.source),
             '-Destination', str(destination or self.destination)],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=25)
        self.assertEqual(result.returncode, 0 if success else 3, result.stderr)
        if success:
            self.assertEqual(result.stdout, '')
        else:
            self.assertEqual(result.stdout.strip(), 'COPY_REJECTED')

    def test_complete_vendor_bytes_and_runtime_source_without_old_programs(self):
        for name in ('old.exe', 'publisher.pem', 'engine_test.go', 'build/old.dll'):
            self.put(name, b'inert excluded fixture')
        self.copy()
        copied = {p.relative_to(self.destination).as_posix(): p.read_bytes()
                  for p in self.destination.rglob('*') if p.is_file()}
        self.assertEqual(copied, self.files)
        for name, content in self.files.items():
            self.assertEqual((self.source / name).read_bytes(), content)

    def test_missing_vendor_metadata_fails_before_creating_output(self):
        (self.source / 'vendor/modules.txt').unlink()
        self.copy(success=False)
        self.assertFalse(self.destination.exists())

    def test_existing_or_nested_destination_is_never_overwritten(self):
        self.destination.mkdir()
        sentinel = self.destination / 'keep'
        sentinel.write_bytes(b'keep')
        self.copy(success=False)
        self.assertEqual(sentinel.read_bytes(), b'keep')
        nested = self.source / 'nested'
        self.copy(success=False, destination=nested)
        self.assertFalse(nested.exists())
        self.copy(success=False, destination=self.source)

    def test_linked_source_file_and_parent_are_rejected(self):
        other = self.root / 'outside'
        other.mkdir()
        (other / 'file.go').write_bytes(b'package outside\n')
        link = self.source / 'linked.go'
        try:
            link.symlink_to(other / 'file.go')
        except (OSError, NotImplementedError):
            self.skipTest('This account cannot create symlink fixtures')
        self.copy(success=False)
        self.assertEqual((other / 'file.go').read_bytes(), b'package outside\n')
        link.unlink()
        parent = self.root / 'linked-parent'
        parent.symlink_to(other, target_is_directory=True)
        self.copy(success=False, destination=parent / 'output')
        self.assertFalse((other / 'output').exists())

    def test_unexpected_credentials_or_executable_in_vendor_are_rejected(self):
        for name in ('key.pem', 'old.exe'):
            target = self.put('vendor/example.test/dep/' + name, b'inert fixture')
            self.copy(success=False)
            target.unlink()
            if self.destination.exists():
                shutil.rmtree(self.destination)


if __name__ == '__main__':
    unittest.main()
