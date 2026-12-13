"""RDB1 输入隔离回归；仅使用临时文件与内存输出，不执行制品。"""

import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest import mock


SOURCE = Path(__file__).resolve().parents[1] / "tools" / "offline" / "bundle.py"
SPEC = importlib.util.spec_from_file_location("offline_bundle", SOURCE)
bundle = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bundle)
Bundle = bundle.Bundle


def entry(name="api", payload=b"artifact", dependencies=None, **changes):
    result = {
        "name": name,
        "fileName": "app.bin",
        "version": "v1",
        "sha256": hashlib.sha256(payload).hexdigest(),
        "size": len(payload),
        "dependsOn": dependencies or [],
        "compatibility": "",
        "template": "static",
    }
    result.update(changes)
    return result


def manifest(items=None, **changes):
    result = {"schema": 1, "project": "客户项目", "projectId": "d" * 64,
              "version": "v2", "items": items if items is not None else [entry()]}
    result.update(changes)
    return result


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def packed(header=None, payload=b"artifact", body=None):
    body = compact(header if header is not None else manifest()) if body is None else body
    return b"RDB1" + struct.pack(">I", len(body)) + hashlib.sha256(body).digest() + body + payload


class BundleTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="releasedeck-offline-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.path = self.root / "release.rdbundle"

    def write(self, data=None):
        self.path.write_bytes(packed() if data is None else data)
        return self.path

    def rejected(self, data):
        self.write(data)
        with self.assertRaises(ValueError):
            with Bundle(self.path):
                self.fail("invalid input was accepted")

    def test_roundtrip_all_payloads_stable_topology_and_digests(self):
        values = [("web", b"web-content", ["api"]),
                  ("cache", b"cache-content", []),
                  ("api", b"api-content", []),
                  ("other", b"other-content", [])]
        header = manifest([entry(name, value, deps) for name, value, deps in values])
        raw = packed(header, b"".join(value for _, value, _ in values))
        self.write(raw)
        with Bundle(self.path) as opened:
            self.assertEqual(opened.manifest, header)
            self.assertEqual([item["name"] for item in opened.items],
                             ["cache", "api", "web", "other"])
            self.assertEqual(opened.digest, hashlib.sha256(compact(header)).hexdigest())
            self.assertEqual(opened.sha256, hashlib.sha256(raw).hexdigest())
            for name, expected, _ in reversed(values):
                output = io.BytesIO()
                self.assertIsNone(opened.copy(name, output))
                self.assertFalse(output.closed)
                self.assertEqual(output.getvalue(), expected)
        self.assertEqual(list(self.root.iterdir()), [self.path])

    def test_metadata_is_detached_from_copy_validation(self):
        self.write()
        with Bundle(self.path) as opened:
            opened.manifest["items"][0]["sha256"] = "e" * 64
            opened.items[0]["size"] = 999
            opened.items[0]["dependsOn"].append("injected")
            output = io.BytesIO()
            opened.copy("api", output)
            self.assertEqual(output.getvalue(), b"artifact")
            self.assertEqual(opened.manifest, manifest())
            self.assertEqual(opened.items, [entry()])

    def test_only_active_context_can_copy_and_failed_enter_has_no_metadata(self):
        self.write()
        opened = Bundle(self.path)
        with self.assertRaises(ValueError):
            _ = opened.manifest
        with self.assertRaises(ValueError):
            opened.copy("api", io.BytesIO())
        with opened:
            with self.assertRaises(ValueError):
                opened.__enter__()
        with self.assertRaises(ValueError):
            opened.copy("api", io.BytesIO())
        with opened:
            self.assertEqual(opened.manifest, manifest())
        self.path.write_bytes(b"bad")
        with self.assertRaises(ValueError):
            opened.__enter__()
        with self.assertRaises(ValueError):
            _ = opened.digest

    def test_rejects_short_trailing_corrupt_magic_and_payload_before_exposure(self):
        raw = packed()
        for broken in [b"", raw[:1], raw[:39], raw[:-1], raw + b"x",
                       b"BAD1" + raw[4:], raw[:8] + bytes(32) + raw[40:],
                       raw[:-1] + bytes([raw[-1] ^ 1]),
                       raw[:4] + struct.pack(">I", 0) + raw[8:],
                       raw[:4] + struct.pack(">I", 256 * 1024 + 1) + raw[8:],
                       raw[:4] + struct.pack(">I", 0xffffffff) + raw[8:]]:
            with self.subTest(size=len(broken)):
                self.rejected(broken)
        # 进入时必须验证非首个制品，不能等用户选择它才发现坏内容。
        header = manifest([entry("first", b"ok"), entry("last", b"valid")])
        self.rejected(packed(header, b"okWRONG"))

    def test_rejects_duplicate_unknown_and_noncanonical_json(self):
        body = compact(manifest())
        invalid = [body.replace(b'{"schema":1,', b'{"schema":1,"schema":1,', 1),
                   json.dumps(manifest(), ensure_ascii=False).encode(),
                   json.dumps(manifest(), ensure_ascii=True, separators=(",", ":")).encode(),
                   body + b"\n", b"\xef\xbb\xbf" + body,
                   compact({**manifest(), "password": "PRIVATE_SECRET"}),
                   compact(dict(reversed(list(manifest().items())))),
                   compact(manifest([dict(reversed(list(entry().items())))])),
                   b"[]", b"null", b"{bad PRIVATE_SECRET", b"\xff"]
        for text in invalid:
            with self.subTest(size=len(text)):
                self.rejected(packed(body=text))

    def test_types_limits_paths_templates_and_descriptions(self):
        patches = [
            {"size": True}, {"size": 1.0}, {"size": 0}, {"size": -1},
            {"size": 2 * 1024 * 1024 * 1024 + 1}, {"size": "8"},
            {"sha256": "A" * 64}, {"sha256": "0" * 63},
            {"version": "v..2"}, {"version": "../v1"},
            {"name": ""}, {"name": " name"}, {"name": "a/b"},
            {"name": "x\u202ey"}, {"name": "x" * 49}, {"name": "😀" * 25},
            {"fileName": "../app"}, {"fileName": "..\\app"},
            {"fileName": "/app"}, {"fileName": "C:app"},
            {"fileName": "a."}, {"fileName": "NUL.zip"},
            {"fileName": "COM¹.txt"}, {"fileName": " CONIN$.txt"},
            {"fileName": "x\n.txt"}, {"fileName": "网" * 90},
            {"template": "../../run"}, {"template": "run --shell"},
            {"template": "x" * 33}, {"template": 1},
            {"compatibility": "token=PRIVATE_SECRET"},
            {"compatibility": "https://private.invalid"},
            {"compatibility": "C:/private"}, {"compatibility": "~/private"},
            {"compatibility": "user@private"}, {"compatibility": "x\ny"},
            {"compatibility": "😀" * 129},
            {"dependsOn": "api"}, {"dependsOn": [1]},
            {"dependsOn": ["api"]}, {"dependsOn": ["other", "OTHER"]},
            {"password": "PRIVATE_SECRET"},
        ]
        for patch in patches:
            with self.subTest(fields=list(patch)):
                self.rejected(packed(manifest([entry(**patch)])))
        for patch in [{"schema": True}, {"schema": 1.0}, {"schema": 2},
                      {"projectId": "x" * 64}, {"projectId": "0" * 31},
                      {"project": "x\\y"}, {"version": "bad version"},
                      {"items": []}, {"items": [None]}, {"items": {}},
                      {"items": [entry(str(i)) for i in range(65)]}]:
            with self.subTest(fields=list(patch)):
                self.rejected(packed(manifest(**patch)))
        too_large = manifest([entry(str(i), size=2 * 1024 ** 3) for i in range(5)])
        self.rejected(packed(too_large))
        for field in list(manifest()):
            header = manifest()
            del header[field]
            self.rejected(packed(header))
        for field in list(entry()):
            item = entry()
            del item[field]
            self.rejected(packed(manifest([item])))

    def test_dependencies_exact_case_and_cycle_rejected(self):
        for items in [[entry("a"), entry("A")],
                      [entry("a", dependencies=["missing"])],
                      [entry("a", dependencies=["B"]), entry("b")],
                      [entry("a", dependencies=["b"]), entry("b", dependencies=["a"])]]:
            self.rejected(packed(manifest(items)))

    def test_dart_native_lowercase_semantics_not_python_full_lowercase(self):
        self.assertEqual(bundle._lower("ΟΣ"), "οσ")
        self.assertEqual(bundle._lower("İ"), "i")
        for names in [("ΟΣ", "Οσ"), ("İ", "i")]:
            self.rejected(packed(manifest([entry(name) for name in names]), b"artifact" * 2))
        # 原生 Dart 保留补充平面及部分较新的 Unicode 大写，不能误判同名。
        for names in [("\U00010400", "\U00010428"), ("\ua7c0", "\ua7c1")]:
            self.write(packed(manifest([entry(name) for name in names]), b"artifact" * 2))
            with Bundle(self.path) as opened:
                self.assertEqual([item["name"] for item in opened.items], list(names))

    def test_unicode_bytes_and_template_are_metadata_not_executed(self):
        data = b"not executable\x00\xff"
        item = entry('接口😀', data, fileName="制品😀.bin", template="java_17",
                     compatibility='需要 API v2 "quoted"')
        header = manifest([item], project="订单😀", projectId="c" * 32)
        self.write(packed(header, data))
        with Bundle(self.path) as opened:
            output = io.BytesIO()
            opened.copy("接口😀", output)
            self.assertEqual(output.getvalue(), data)
            self.assertEqual(opened.manifest, header)
        self.assertEqual(list(self.root.iterdir()), [self.path])

    def test_nonregular_missing_and_link_input_rejected_without_following(self):
        for path in [self.root, self.root / "missing"]:
            with self.assertRaises(ValueError):
                with Bundle(path):
                    self.fail("not a regular input")
        self.write()
        linked = self.root / "linked.rdbundle"
        linked.symlink_to(self.path)
        with self.assertRaises(ValueError):
            with Bundle(linked):
                self.fail("symbolic link accepted")
        if hasattr(os, "mkfifo"):
            pipe = self.root / "pipe"
            os.mkfifo(pipe)
            with self.assertRaises(ValueError):
                with Bundle(pipe):
                    self.fail("FIFO accepted")

    def test_input_changes_between_enter_and_copy_rejected_before_output(self):
        for change in ("same-size", "append", "truncate", "replace", "unlink", "header"):
            self.write()
            with Bundle(self.path) as opened:
                if change == "same-size":
                    raw = self.path.read_bytes()
                    self.path.write_bytes(raw[:-1] + b"X")
                elif change == "append":
                    with self.path.open("ab") as target:
                        target.write(b"x")
                elif change == "truncate":
                    with self.path.open("r+b") as target:
                        target.truncate(40)
                elif change == "replace":
                    replacement = self.root / "replacement"
                    replacement.write_bytes(packed())
                    replacement.replace(self.path)
                elif change == "unlink":
                    self.path.unlink()
                else:
                    with self.path.open("r+b") as target:
                        target.write(b"XXXX")
                output = io.BytesIO()
                with self.assertRaises(ValueError):
                    opened.copy("api", output)
                self.assertEqual(output.getvalue(), b"")

    def test_change_to_another_payload_during_copy_is_also_rejected(self):
        data = b"a" * (300 * 1024)
        header = manifest([entry("first", data), entry("last", b"last")])
        self.write(packed(header, data + b"last"))
        initial = self.path.stat()
        path = self.path

        class MutatingOutput(io.BytesIO):
            mutated = False

            def write(self, value):
                if not self.mutated:
                    self.mutated = True
                    with path.open("r+b") as target:
                        target.seek(-1, os.SEEK_END)
                        target.write(b"X")
                    os.utime(path, ns=(initial.st_atime_ns, initial.st_mtime_ns))
                return super().write(value)

        with Bundle(self.path) as opened:
            with self.assertRaises(ValueError):
                opened.copy("first", MutatingOutput())

    def test_same_metadata_mutations_refused_even_without_kernel_events(self):
        path = self.path
        data = b"a" * (300 * 1024)
        original = packed(manifest([entry("first", data), entry("last", b"last")]),
                          data + b"last")
        watch_input = bundle._watch_input
        for fallback in (False, True):
            for phase in ("before", "during"):
                with self.subTest(fallback=fallback, phase=phase):
                    self.write(original)
                    # Emulate two writes in the same filesystem clock tick.
                    frozen = bundle._identity(path.stat())
                    with mock.patch.object(bundle, "_identity", return_value=frozen), \
                            mock.patch.object(bundle, "_watch_input",
                                              side_effect=(lambda fd: None) if fallback else watch_input):
                        with Bundle(path) as opened:
                            destination = io.BytesIO()
                            opened.copy("last", destination)
                            self.assertEqual(destination.getvalue(), b"last")
                            def mutate():
                                with path.open("r+b") as target:
                                    target.seek(-1, os.SEEK_END)
                                    target.write(b"X")

                            class Output(io.BytesIO):
                                def write(self, chunk):
                                    if not self.tell() and phase == "during":
                                        mutate()
                                    return super().write(chunk)

                            if phase == "before":
                                mutate()
                            output = Output()
                            with self.assertRaisesRegex(ValueError, "发生变化"):
                                opened.copy("first", output)
                            if phase == "before":
                                self.assertEqual(output.getvalue(), b"")
                            # A consumed event must not make the same handle usable.
                            with self.assertRaises(ValueError):
                                opened.copy("first", io.BytesIO())
                        self.assertEqual(path.stat().st_size, len(original))

    def test_fallback_rechecks_already_read_payload_before_exposing_manifest(self):
        header = manifest([entry("first", b"first"), entry("last", b"last")])
        self.write(packed(header, b"firstlast"))
        frozen = bundle._identity(self.path.stat())
        original_read = bundle._read_exact
        changed = False

        def read(source, size):
            nonlocal changed
            block = original_read(source, size)
            if block == b"last" and not changed:
                changed = True
                with self.path.open("r+b") as writer:
                    writer.seek(-9, os.SEEK_END)
                    writer.write(b"X")
            return block

        opened = Bundle(self.path)
        with mock.patch.object(bundle, "_watch_input", return_value=None), \
                mock.patch.object(bundle, "_identity", return_value=frozen), \
                mock.patch.object(bundle, "_read_exact", side_effect=read):
            with self.assertRaisesRegex(ValueError, "发生变化"):
                with opened:
                    self.fail("stale manifest exposed")
        self.assertTrue(changed)
        with self.assertRaises(ValueError):
            _ = opened.sha256

    def test_watch_is_closed_on_success_and_malformed_input(self):
        if not Path("/proc/self/fd").is_dir():
            self.skipTest("fd inventory unavailable")
        before = set(os.listdir("/proc/self/fd"))
        for _ in range(12):
            self.write()
            with Bundle(self.path) as opened:
                opened.copy("api", io.BytesIO())
            self.rejected(b"bad")
        self.assertEqual(set(os.listdir("/proc/self/fd")), before)

    def test_short_reads_loop_and_mid_scan_change_rejected(self):
        self.write()
        read = bundle._read_exact
        changed = False
        path = self.path

        def mutate(source, size):
            nonlocal changed
            data = read(source, size)
            if not changed:
                changed = True
                with path.open("r+b") as output:
                    output.seek(-1, os.SEEK_END)
                    output.write(b"X")
            return data

        with mock.patch.object(bundle, "_read_exact", side_effect=mutate):
            with self.assertRaises(ValueError):
                with Bundle(self.path):
                    self.fail("changed input accepted")
        class ShortReads(io.BytesIO):
            def read(self, size=-1):
                return super().read(min(size, 1))

        self.assertEqual(read(ShortReads(b"abcd"), 4), b"abcd")
        with self.assertRaises(bundle._Invalid):
            read(io.BytesIO(b"ab"), 4)

    def test_partial_writes_supported_but_broken_output_is_value_error(self):
        class ShortWrites(io.BytesIO):
            def write(self, value):
                return super().write(value[:2])

        class NoProgress(io.BytesIO):
            def write(self, value):
                return 0

        class SecretError(io.BytesIO):
            def write(self, value):
                raise OSError("PRIVATE_SECRET")

        self.write()
        with Bundle(self.path) as opened:
            output = ShortWrites()
            opened.copy("api", output)
            self.assertEqual(output.getvalue(), b"artifact")
            for output in [NoProgress(), SecretError()]:
                with self.assertRaises(ValueError) as error:
                    opened.copy("api", output)
                self.assertNotIn("PRIVATE_SECRET", str(error.exception))
            with self.assertRaises(ValueError) as error:
                opened.copy("PRIVATE_SECRET", io.BytesIO())
            self.assertNotIn("PRIVATE_SECRET", str(error.exception))

    def test_invalid_json_numbers_and_deep_input_fail_without_secret_text(self):
        body = compact(manifest())
        for value in [b"NaN", b"Infinity", b"1e999", b"9" * 100000]:
            invalid = body.replace(b'"size":8', b'"size":' + value)
            self.rejected(packed(body=invalid))
        self.rejected(packed(body=b"[" * 2000 + b"0" + b"]" * 2000))
        for data in [packed(manifest([entry(compatibility="token=PRIVATE_SECRET")])),
                     packed(body=b'{"PRIVATE_SECRET": invalid}')]:
            self.write(data)
            with self.assertRaises(ValueError) as error:
                with Bundle(self.path):
                    self.fail("invalid secret-bearing input accepted")
            self.assertNotIn("PRIVATE_SECRET", str(error.exception))
            self.assertNotIn(str(self.path), str(error.exception))


if __name__ == "__main__":
    unittest.main()
