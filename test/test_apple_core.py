"""Exercise the two Xcode build phases offline, without pretending to produce Mach-O."""

import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts/build_apple_core.sh'

# Record the real build script's arguments. Text files stand in for thin/fat archives.
STUB = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args, env = sys.argv[1:], os.environ
if Path(sys.argv[0]).name == 'go':
    if args == ['env', 'GOVERSION']:
        print(env.get('FAKE_VERSION', 'go1.27.5'))
    else:
        assert Path.cwd().name == 'core'
        assert args[0] == 'build' and args[-1] == './cmd/deck-ffi'
        assert '-buildmode=c-archive' in args and '-mod=vendor' in args
        assert env['GOTOOLCHAIN'] == 'local' and env['GOPROXY'] == 'off'
        assert env['GONOPROXY'] == 'none' and env['GOSUMDB'] == 'sum.golang.org' and env['GOFLAGS'] == ''
        assert env['CGO_ENABLED'] == '1'
        item = [env['GOOS'], env['GOARCH'], env['CC']]
        Path(args[args.index('-o')+1]).write_text(json.dumps(item)+'\n')
elif args[0] == '--sdk':
    assert args[1] == env['PLATFORM_NAME']
    if args[2:] == ['--find', 'clang']:
        print('/Developer Tools/clang')
    else:
        assert args[2:] == ['--show-sdk-path']
        print('/SDKs/'+args[1]+'.sdk')
elif args[0] == 'nm':
    assert args[1:-1] == ['-g', '-j', '-U']
    for symbol in ('RDHandle', 'RDTransform'):
        bad = Path(args[-1]).stem == env.get('BAD_SLICE') and symbol == env.get('BAD_SYMBOL')
        print('_' + symbol + ('Suffix' if bad else ''))
elif args[:2] == ['lipo', '-create']:
    assert args[-2] == '-output' and len(args) == 6
    Path(args[-1]).write_text(''.join(Path(p).read_text() for p in args[2:-2]))
elif args[0] == 'lipo':
    assert args[2:] == ['-verify_arch'] + env['ARCHS'].split()
    assert len(Path(args[1]).read_text().splitlines()) == len(args[3:])
else:
    sys.exit('unexpected arguments')
'''


class AppleBuild(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='apple core ')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for name in ('go', 'xcrun'):
            tool = self.root / name
            tool.write_text(STUB)
            tool.chmod(0o700)
        self.output = self.root / 'Derived Sources' / 'libReleaseDeckCore.a'

    def build(self, platform, archs, success=True, **overrides):
        env = dict(PATH=str(self.root) + os.pathsep + os.environ['PATH'],
                   SRCROOT=str(ROOT / ('macos' if platform == 'macosx' else 'ios')),
                   DERIVED_FILE_DIR=str(self.output.parent), PLATFORM_NAME=platform,
                   ARCHS=archs, SDKROOT='/SDKs/Xcode Beta.sdk',
                   MACOSX_DEPLOYMENT_TARGET='13.0', IPHONEOS_DEPLOYMENT_TARGET='12.0')
        env.update(overrides)
        result = subprocess.run(['/bin/bash', str(SCRIPT)], env=env, cwd=self.root,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertFalse(list(self.root.rglob('deck-core.*')))
        if success:
            return [json.loads(row) for row in self.output.read_text().splitlines()]

    def test_target_slices_and_sdk_paths(self):
        for platform, archs, os_name, suffix in [
            ('macosx', 'arm64 x86_64', 'darwin', 'macos13.0'),
            ('macosx', 'x86_64', 'darwin', 'macos13.0'),
            ('iphoneos', 'arm64', 'ios', 'ios12.0'),
            ('iphonesimulator', 'x86_64 arm64', 'ios', 'ios12.0-simulator'),
            ('iphonesimulator', 'arm64', 'ios', 'ios12.0-simulator'),
        ]:
            with self.subTest(platform=platform, archs=archs):
                rows = self.build(platform, archs)
                self.assertEqual(len(rows), len(archs.split()))
                for arch, (goos, goarch, cc) in zip(archs.split(), rows):
                    self.assertEqual(goos, os_name)
                    self.assertEqual(goarch, 'amd64' if arch == 'x86_64' else 'arm64')
                    self.assertEqual(shlex.split(cc), [
                        '/Developer Tools/clang', '-target', arch+'-apple-'+suffix,
                        '-isysroot', '/SDKs/Xcode Beta.sdk'])

    def test_selected_deployment_and_local_go(self):
        rows = self.build('iphoneos', 'arm64', SDKROOT='iphoneos', IPHONEOS_DEPLOYMENT_TARGET='16.1',
                          RELEASEDECK_GO=str(self.root/'go'), FAKE_VERSION='go1.24.0')
        self.assertEqual(shlex.split(rows[0][-1])[2:], [
            'arm64-apple-ios16.1', '-isysroot', '/SDKs/iphoneos.sdk'])

    def test_reject_unusable_targets_and_unsupported_go(self):
        for platform, archs, settings in [
            ('watchos', 'arm64', {}),
            ('iphoneos', 'x86_64', {}),
            ('macosx', '', {}),
            ('macosx', 'arm64 arm64', {}),
            ('macosx', 'arm64 ppc', {}),
            ('macosx', 'arm64', {'MACOSX_DEPLOYMENT_TARGET': '12.6'}),
            ('iphoneos', 'arm64', {'IPHONEOS_DEPLOYMENT_TARGET': '11.4'}),
            ('iphonesimulator', 'arm64', {'IPHONEOS_DEPLOYMENT_TARGET': '12 -x'}),
            ('iphoneos', 'arm64', {'FAKE_VERSION': 'go1.23.12'}),
            ('macosx', 'arm64', {'FAKE_VERSION': 'go1.28.0'}),
        ]:
            with self.subTest(platform=platform, archs=archs, settings=settings):
                self.build(platform, archs, success=False, **settings)
                self.assertFalse(self.output.exists())

    def test_missing_export_in_second_slice_does_not_publish(self):
        self.build('macosx', 'arm64')
        previous = self.output.read_bytes()
        for symbol in ('RDHandle', 'RDTransform'):
            with self.subTest(symbol=symbol):
                self.build('macosx', 'arm64 x86_64', success=False, BAD_SLICE='x86_64', BAD_SYMBOL=symbol)
                self.assertEqual(self.output.read_bytes(), previous)

    def test_runner_only_and_all_build_configurations(self):
        for platform in ('macos', 'ios'):
            app = ROOT / platform
            project = (app/'Runner.xcodeproj/project.pbxproj').read_text()
            phase = re.search(r'([A-F0-9]{24}) /\* Build ReleaseDeck Go core \*/ = \{', project)[1]
            self.assertEqual(project.count(phase), 2)
            self.assertIn(r'/bin/bash \"$SRCROOT/../scripts/build_apple_core.sh\"', project)
            runner = project.split('PBXNativeTarget "Runner" */;', 1)[1].split('buildRules', 1)[0]
            self.assertLess(runner.index(phase), runner.index('/* Sources */'))
            output = '$(DERIVED_FILE_DIR)/libReleaseDeckCore.a'
            self.assertEqual(project.count(output), 4)
            configs = [config.split('};', 1)[0] for config in project.split(
                'INFOPLIST_FILE = Runner/Info.plist;')[1:]]
            self.assertEqual(len(configs), 3)
            for config in configs:
                self.assertIn(output, config)
                self.assertIn('$(inherited)', config)
                self.assertIn('-Wl,-u,_RDHandle', config)
                self.assertIn('-Wl,-u,_RDTransform', config)
                self.assertIn('STRIP_STYLE = "non-global"', config)
            minimum = ('MACOSX_DEPLOYMENT_TARGET = 13.0;' if platform == 'macos'
                       else 'IPHONEOS_DEPLOYMENT_TARGET = 12.0;')
            self.assertEqual(project.count(minimum), 3)
            tests = (app/'RunnerTests/RunnerTests.swift').read_text()
            for symbol in ('RDHandle', 'RDTransform'):
                self.assertIn(f'dlsym(process, "{symbol}")', tests)
        pod = ROOT/'macos/Podfile'
        self.assertIn("platform :osx, '13.0'", pod.read_text())
        checksum = hashlib.sha1(pod.read_bytes()).hexdigest()
        self.assertIn('PODFILE CHECKSUM: '+checksum, (ROOT/'macos/Podfile.lock').read_text())
