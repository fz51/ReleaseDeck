"""Protocol and filesystem tests with inert fixtures. No executable is run."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


SOURCE = Path(__file__).resolve().parents[1] / "tools" / "benchmark_transfer_compare.py"
SPEC = importlib.util.spec_from_file_location("transfer_compare", SOURCE)
compare = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(compare)


def sample(number, elapsed=100):
    return {"round": number, "verified": True, "bytes": 8388679, "us": elapsed,
            "offerUs": 5, "lastDataUs": elapsed - 4, "longestTimerGapUs": 7}


def encode(*rows):
    return b"".join(json.dumps(row).encode() + b"\n" for row in rows)


@unittest.skipUnless(sys.platform.startswith("linux"), "Linux desktop benchmark")
class TransferCompareTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="private-location-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.old, self.new = self.root / "old", self.root / "new"
        for directory in (self.old, self.new):
            directory.mkdir(mode=0o700)
            for name in compare.PROGRAMS:
                binary = directory / name
                binary.write_bytes(b"\x7fELF" + (directory.name + name).encode())
                binary.chmod(0o700)
        patcher = mock.patch.object(compare.subprocess, "Popen")
        self.launch = patcher.start()
        self.addCleanup(patcher.stop)
        self.args = ["--trusted-local-builds", "--old", str(self.old),
                     "--new", str(self.new), "--pairs", "2"]

    def invoke(self, args=None, success=False):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            result = compare.main(self.args if args is None else args)
        self.assertNotIn(str(self.root), out.getvalue() + err.getvalue())
        self.assertEqual(result, 0 if success else 1, err.getvalue())
        self.assertFalse(err.getvalue() if success else out.getvalue())
        return json.loads(out.getvalue() if success else err.getvalue())

    def test_interleaves_pinned_builds_checks_both_samples_and_excludes_warmups(self):
        times = iter((120, 40, 60, 140))
        locations = []
        # A core-only change is a legitimate comparison.
        (self.new / "direct").write_bytes((self.old / "direct").read_bytes())

        def run(command, **kwargs):
            directory = kwargs["cwd"]
            locations.append(directory)
            self.assertEqual(command, ["./direct", "1"])
            self.assertEqual(set(kwargs["env"]), {"TMPDIR"})
            self.assertEqual(Path(kwargs["env"]["TMPDIR"]).parent, directory)
            self.assertTrue(kwargs["start_new_session"])
            self.assertEqual(kwargs["stdin"], subprocess.DEVNULL)
            for name in compare.PROGRAMS:
                self.assertEqual((directory / name).read_bytes(),
                                 (self.root / directory.name / name).read_bytes())
            kwargs["stdout"].write(encode(sample(0, 900), sample(1, next(times))))
            return mock.Mock(returncode=0)

        self.launch.side_effect = run
        report = self.invoke(success=True)
        self.assertEqual([p.name for p in locations], ["old", "new", "new", "old"])
        self.assertFalse(any(p.exists() for p in locations))
        self.assertEqual([entry["pair"] for entry in report["runs"]], [1, 1, 2, 2])
        self.assertEqual([entry["build"] for entry in report["runs"]],
                         ["old", "new", "new", "old"])
        self.assertEqual(report["medians"]["old"]["us"], 130)
        self.assertEqual(report["medians"]["new"]["us"], 50)
        for directory in (self.old, self.new):
            for name in compare.PROGRAMS:
                digest = hashlib.sha256((directory / name).read_bytes()).hexdigest()
                self.assertEqual(report["sha256"][directory.name][name], digest)
        for entry in report["runs"]:
            self.assertEqual(entry["warmup"], sample(0, 900))
            self.assertEqual(entry["measured"]["bytes"], 8388679)

    def test_batch_medians_require_file_and_receipt_order(self):
        def row(number):
            return {"round": number, "verified": True, "files": 32,
                    "bytes": 1048576, "preparedUs": 8, "offerUs": 10,
                    "savedUs": 85, "receiptUs": 99, "us": 100}

        def run(command, **kwargs):
            kwargs["stdout"].write(encode(row(0), row(1)))
            return mock.Mock(returncode=0)

        self.launch.side_effect = run
        result = self.invoke(self.args + ["--batch"], success=True)
        self.assertEqual(result["benchmark"], "direct-batch-v1")
        self.assertEqual(result["medians"]["new"]["preparedUs"], 8)
        self.assertEqual(result["medians"]["old"]["receiptUs"], 99)
        for bad in ({"preparedUs": 0}, {"preparedUs": 11}, {"offerUs": True},
                    {"files": 31}, {"files": 32.0}, {"bytes": 1048577},
                    {"savedUs": 9}, {"receiptUs": 84}, {"receiptUs": 101},
                    {"verified": False}, {"debug": "unexpected"}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                compare._samples(encode(row(0), row(1) | bad), batch=True)
        with self.assertRaises(ValueError):
            compare._samples(encode(row(0), row(1)))
        with self.assertRaises(ValueError):
            compare._samples(encode(sample(0), sample(1)), batch=True)

    def test_requires_explicit_trust_paths_and_balanced_order(self):
        for args in ([], self.args[1:], self.args[:-4], self.args[:-1] + ["1"],
                     self.args[:-1] + ["22"], self.args + ["--injected"]):
            self.assertEqual(self.invoke(args), {"error": "invalid_arguments"})
        self.launch.assert_not_called()

    def test_rejects_same_directory_and_byte_identical_copies_before_launch(self):
        self.assertEqual(self.invoke(self.args[:4] + [str(self.old)])["error"], "same_directory")
        for name in compare.PROGRAMS:
            (self.new / name).write_bytes((self.old / name).read_bytes())
        self.assertEqual(self.invoke()["error"], "identical_builds")
        self.launch.assert_not_called()

    def test_rejects_missing_core_links_untrusted_modes_and_scripts(self):
        core = self.new / "ReleaseDeckCore"
        core.unlink()
        self.invoke()
        core.symlink_to(self.old / core.name)
        self.invoke()
        core.unlink()
        os.link(self.old / core.name, core)
        self.invoke()
        core.unlink()
        core.write_bytes(b"\x7fELFtest")
        for mode in (0o600, 0o722, 0o4700):
            core.chmod(mode)
            self.invoke()
        core.chmod(0o700)
        alias = self.root / "alias"
        alias.symlink_to(self.new, target_is_directory=True)
        self.invoke(self.args[:4] + [str(alias)])
        self.new.chmod(0o777)
        self.invoke()
        self.new.chmod(0o700)
        core.write_bytes(b"#!/bin/sh\n")
        self.invoke()
        self.launch.assert_not_called()

    def test_rejects_invalid_warmup_or_timed_data_and_unexpected_fields(self):
        for index in (0, 1):
            for bad in ({"verified": False}, {"verified": 1}, {"bytes": 8388678},
                        {"us": 0}, {"us": 100.0}, {"offerUs": True},
                        {"lastDataUs": 101}, {"lastDataUs": 4}, {"round": 1 - index},
                        {"longestTimerGapUs": 101}, {"path": str(self.root)}):
                rows = [sample(0), sample(1)]
                rows[index].update(bad)
                with self.subTest(index=index, bad=bad), self.assertRaises(ValueError):
                    compare._samples(encode(*rows))
        data = encode(sample(0), sample(1))
        for invalid in (data + b"extra\n", data * 2, encode(sample(0)), b"\xff\n{}\n",
                        data.replace(b'"us": 100', b'"us": 100, "us": 100')):
            with self.assertRaises(ValueError):
                compare._samples(invalid)

    def test_failure_discards_completed_samples_and_private_stderr(self):
        for returncode in (0, 1):
            self.launch.reset_mock()

            def run(command, **kwargs):
                kwargs["stdout"].write(encode(sample(0), sample(1)))
                if self.launch.call_count == 2 and not returncode:
                    os.write(kwargs["stderr"].fileno(), str(self.root).encode())
                return mock.Mock(returncode=returncode if self.launch.call_count == 2 else 0)

            self.launch.side_effect = run
            self.assertEqual(self.invoke(), {"error": "benchmark_failed"})
            self.assertEqual(self.launch.call_count, 2)

    def test_timeout_stops_session_and_reaps_child(self):
        process = self.launch.return_value
        process.pid = 42
        process.wait.side_effect = [subprocess.TimeoutExpired("direct", 180), -9]
        with mock.patch.object(compare.os, "killpg") as stop:
            self.assertEqual(self.invoke(), {"error": "timeout"})
            stop.assert_called_once_with(42, compare.signal.SIGKILL)
        self.assertEqual(process.wait.call_args_list, [mock.call(timeout=180), mock.call()])
        self.assertEqual(self.launch.call_count, 1)


if __name__ == "__main__":
    unittest.main()
