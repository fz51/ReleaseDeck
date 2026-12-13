"""只读校验 RDB1 离线包，不解压制品、不执行模板或读取包中指定的路径。"""

from __future__ import annotations

import copy
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import struct
from typing import BinaryIO, Optional

_MAX_ITEMS = 64
_MAX_ITEM = 2 * 1024 * 1024 * 1024
_MAX_TOTAL = 4 * _MAX_ITEM
_MAX_HEADER = 256 * 1024
_PREFIX = 40
_BLOCK = 256 * 1024
_MANIFEST_KEYS = ("schema", "project", "projectId", "version", "items")
_ITEM_KEYS = ("name", "fileName", "version", "sha256", "size", "dependsOn",
              "compatibility", "template")
_VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")
_IDENTIFIER = re.compile(r"[0-9a-f]{32,64}\Z")
_DIGEST = re.compile(r"[0-9a-f]{64}\Z")
_TEMPLATE = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,31}\Z")
_UNSAFE = re.compile(r"[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]")
_RESERVED = re.compile(
    r"(?:CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])\Z",
    re.IGNORECASE | re.ASCII)
_COMPATIBILITY = re.compile(
    r":/|\\|(?:^|\s)~?/|\S+@\S+|PRIVATE KEY|"
    r"(?:token|password|secret|authorization|api[_-]?key)\s*[:=]", re.IGNORECASE)
# Dart String.trim 的 Unicode 空白及 BOM；不能依赖 Python 版本的 str.strip 差异。
_WHITESPACE = "\t\n\v\f\r \x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"


# 对齐 Flutter 3.16.9 / Dart 3.2 原生 String.toLowerCase 的 UTF-16 简单映射。
# Python lower 有词尾 Σ、İ 扩展及不同 Unicode 版本行为，不能用它判断服务重名。
# 补充平面在该 Dart 实现中不变。跨语言回归应在升级工具链时继续核对。
_LOWER_RANGES = (
    (0x41, 0x5a, 1, 32), (0xc0, 0xd6, 1, 32), (0xd8, 0xde, 1, 32),
    (0x100, 0x12e, 2, 1), (0x130, 0x130, 1, -199), (0x132, 0x136, 2, 1),
    (0x139, 0x147, 2, 1), (0x14a, 0x176, 2, 1), (0x178, 0x178, 1, -121),
    (0x179, 0x17d, 2, 1), (0x181, 0x181, 1, 210), (0x182, 0x184, 2, 1),
    (0x186, 0x186, 1, 206), (0x187, 0x187, 1, 1), (0x189, 0x18a, 1, 205),
    (0x18b, 0x18b, 1, 1), (0x18e, 0x18e, 1, 79), (0x18f, 0x18f, 1, 202),
    (0x190, 0x190, 1, 203), (0x191, 0x191, 1, 1), (0x193, 0x193, 1, 205),
    (0x194, 0x194, 1, 207), (0x196, 0x196, 1, 211), (0x197, 0x197, 1, 209),
    (0x198, 0x198, 1, 1), (0x19c, 0x19c, 1, 211), (0x19d, 0x19d, 1, 213),
    (0x19f, 0x19f, 1, 214), (0x1a0, 0x1a4, 2, 1), (0x1a6, 0x1a6, 1, 218),
    (0x1a7, 0x1a7, 1, 1), (0x1a9, 0x1a9, 1, 218), (0x1ac, 0x1ac, 1, 1),
    (0x1ae, 0x1ae, 1, 218), (0x1af, 0x1af, 1, 1), (0x1b1, 0x1b2, 1, 217),
    (0x1b3, 0x1b5, 2, 1), (0x1b7, 0x1b7, 1, 219), (0x1b8, 0x1b8, 1, 1),
    (0x1bc, 0x1bc, 1, 1), (0x1c4, 0x1c4, 1, 2), (0x1c5, 0x1c5, 1, 1),
    (0x1c7, 0x1c7, 1, 2), (0x1c8, 0x1c8, 1, 1), (0x1ca, 0x1ca, 1, 2),
    (0x1cb, 0x1db, 2, 1), (0x1de, 0x1ee, 2, 1), (0x1f1, 0x1f1, 1, 2),
    (0x1f2, 0x1f4, 2, 1), (0x1f6, 0x1f6, 1, -97), (0x1f7, 0x1f7, 1, -56),
    (0x1f8, 0x21e, 2, 1), (0x220, 0x220, 1, -130), (0x222, 0x232, 2, 1),
    (0x23a, 0x23a, 1, 10795), (0x23b, 0x23b, 1, 1), (0x23d, 0x23d, 1, -163),
    (0x23e, 0x23e, 1, 10792), (0x241, 0x241, 1, 1), (0x243, 0x243, 1, -195),
    (0x244, 0x244, 1, 69), (0x245, 0x245, 1, 71), (0x246, 0x24e, 2, 1),
    (0x370, 0x372, 2, 1), (0x376, 0x376, 1, 1), (0x386, 0x386, 1, 38),
    (0x388, 0x38a, 1, 37), (0x38c, 0x38c, 1, 64), (0x38e, 0x38f, 1, 63),
    (0x391, 0x3a1, 1, 32), (0x3a3, 0x3ab, 1, 32), (0x3cf, 0x3cf, 1, 8),
    (0x3d8, 0x3ee, 2, 1), (0x3f4, 0x3f4, 1, -60), (0x3f7, 0x3f7, 1, 1),
    (0x3f9, 0x3f9, 1, -7), (0x3fa, 0x3fa, 1, 1), (0x3fd, 0x3ff, 1, -130),
    (0x400, 0x40f, 1, 80), (0x410, 0x42f, 1, 32), (0x460, 0x480, 2, 1),
    (0x48a, 0x4be, 2, 1), (0x4c0, 0x4c0, 1, 15), (0x4c1, 0x4cd, 2, 1),
    (0x4d0, 0x522, 2, 1), (0x531, 0x556, 1, 48), (0x10a0, 0x10c5, 1, 7264),
    (0x1e00, 0x1e94, 2, 1), (0x1e9e, 0x1e9e, 1, -7615), (0x1ea0, 0x1efe, 2, 1),
    (0x1f08, 0x1f0f, 1, -8), (0x1f18, 0x1f1d, 1, -8), (0x1f28, 0x1f2f, 1, -8),
    (0x1f38, 0x1f3f, 1, -8), (0x1f48, 0x1f4d, 1, -8), (0x1f59, 0x1f5f, 2, -8),
    (0x1f68, 0x1f6f, 1, -8), (0x1f88, 0x1f8f, 1, -8), (0x1f98, 0x1f9f, 1, -8),
    (0x1fa8, 0x1faf, 1, -8), (0x1fb8, 0x1fb9, 1, -8), (0x1fba, 0x1fbb, 1, -74),
    (0x1fbc, 0x1fbc, 1, -9), (0x1fc8, 0x1fcb, 1, -86), (0x1fcc, 0x1fcc, 1, -9),
    (0x1fd8, 0x1fd9, 1, -8), (0x1fda, 0x1fdb, 1, -100), (0x1fe8, 0x1fe9, 1, -8),
    (0x1fea, 0x1feb, 1, -112), (0x1fec, 0x1fec, 1, -7), (0x1ff8, 0x1ff9, 1, -128),
    (0x1ffa, 0x1ffb, 1, -126), (0x1ffc, 0x1ffc, 1, -9), (0x2126, 0x2126, 1, -7517),
    (0x212a, 0x212a, 1, -8383), (0x212b, 0x212b, 1, -8262), (0x2132, 0x2132, 1, 28),
    (0x2160, 0x216f, 1, 16), (0x2183, 0x2183, 1, 1), (0x24b6, 0x24cf, 1, 26),
    (0x2c00, 0x2c2e, 1, 48), (0x2c60, 0x2c60, 1, 1), (0x2c62, 0x2c62, 1, -10743),
    (0x2c63, 0x2c63, 1, -3814), (0x2c64, 0x2c64, 1, -10727), (0x2c67, 0x2c6b, 2, 1),
    (0x2c6d, 0x2c6d, 1, -10780), (0x2c6e, 0x2c6e, 1, -10749), (0x2c6f, 0x2c6f, 1, -10783),
    (0x2c72, 0x2c72, 1, 1), (0x2c75, 0x2c75, 1, 1), (0x2c80, 0x2ce2, 2, 1),
    (0xa640, 0xa65e, 2, 1), (0xa662, 0xa66c, 2, 1), (0xa680, 0xa696, 2, 1),
    (0xa722, 0xa72e, 2, 1), (0xa732, 0xa76e, 2, 1), (0xa779, 0xa77b, 2, 1),
    (0xa77d, 0xa77d, 1, -35332), (0xa77e, 0xa786, 2, 1), (0xa78b, 0xa78b, 1, 1),
    (0xff21, 0xff3a, 1, 32),
)
_DART_LOWER = {code: chr(code + delta)
               for start, end, step, delta in _LOWER_RANGES
               for code in range(start, end + 1, step)}


def _lower(value: str) -> str:
    return "".join(_DART_LOWER.get(ord(character), character) for character in value)


class _Invalid(Exception):
    """只携带本模块固定错误，不包含外部文本、文件路径或系统错误。"""


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise _Invalid(message)


def _text(value: object, maximum: int) -> None:
    _require(type(value) is str, "清单文本类型无效")
    try:
        units = len(value.encode("utf-16-le")) // 2
        value.encode("utf-8")
    except UnicodeError:
        raise _Invalid("清单文本编码无效") from None
    _require(units <= maximum and value.strip(_WHITESPACE) == value
             and not _UNSAFE.search(value), "清单文本不安全或过长")


def _label(value: object) -> None:
    _text(value, 48)
    _require(bool(value) and "/" not in value and "\\" not in value,
             "项目或服务名称无效")


def _version(value: object) -> None:
    _require(type(value) is str and _VERSION.fullmatch(value) is not None
             and ".." not in value, "版本号无效")


def _filename(value: object) -> None:
    _text(value, 255)
    base = value.split(".", 1)[0].rstrip(_WHITESPACE)
    _require(bool(base) and not value.endswith(".")
             and len(value.encode("utf-8")) <= 255
             and not re.search(r'[/\\:*?"<>|]', value)
             and not _RESERVED.fullmatch(base), "制品文件名无效")


def _keys(value: object, expected: tuple) -> None:
    _require(type(value) is dict and set(value) == set(expected),
             "清单字段缺失或包含未知字段")


def _pairs(pairs: list) -> dict:
    result = {}
    for name, value in pairs:
        _require(name not in result, "清单含重复字段")
        result[name] = value
    return result


def _integer(value: str) -> int:
    # 最大合法数为 2 GiB；先限制位数，避免旧 Python 转换超长整数的开销。
    _require(len(value) <= 10, "清单整数无效")
    return int(value)


def _not_integer(_: str) -> None:
    raise _Invalid("清单数值类型无效")


def _manifest(body: bytes) -> tuple:
    try:
        source = body.decode("utf-8")
        raw = json.loads(source, object_pairs_hook=_pairs, parse_int=_integer,
                         parse_float=_not_integer, parse_constant=_not_integer)
    except (UnicodeError, ValueError, RecursionError):
        raise _Invalid("离线包清单编码无效") from None
    _keys(raw, _MANIFEST_KEYS)
    _require(type(raw["schema"]) is int and raw["schema"] in (1, 2),
             "清单版本不支持")
    _label(raw["project"])
    _version(raw["version"])
    _require(type(raw["projectId"]) is str
             and _IDENTIFIER.fullmatch(raw["projectId"]) is not None,
             "项目标识无效")
    entries = raw["items"]
    _require(type(entries) is list and 1 <= len(entries) <= _MAX_ITEMS,
             "清单需包含 1–64 项服务")
    items, names = [], set()
    total = 0
    for item in entries:
        fields = _ITEM_KEYS
        if raw["schema"] == 2 and type(item) is dict and "allowedFrom" in item:
            fields += ("allowedFrom",)
            versions = item["allowedFrom"]
            _require(type(versions) is list and 1 <= len(versions) <= 16,
                     "允许升级的当前版本须包含 1–16 个版本号")
            for version in versions:
                _version(version)
            _require(len(set(versions)) == len(versions), "允许升级的当前版本重复")
        _keys(item, fields)
        _label(item["name"])
        _require(_lower(item["name"]) not in names, "清单含同名服务")
        names.add(_lower(item["name"]))
        _filename(item["fileName"])
        _version(item["version"])
        _require(type(item["sha256"]) is str
                 and _DIGEST.fullmatch(item["sha256"]) is not None,
                 "制品摘要无效")
        _require(type(item["size"]) is int and 0 < item["size"] <= _MAX_ITEM,
                 "制品不能为空或超过 2 GiB")
        total += item["size"]
        _require(total <= _MAX_TOTAL, "制品合计不能超过 8 GiB")
        _require(type(item["template"]) is str
                 and _TEMPLATE.fullmatch(item["template"]) is not None,
                 "模板标签无效")
        _text(item["compatibility"], 256)
        _require(not _COMPATIBILITY.search(item["compatibility"]),
                 "兼容说明不能包含路径、地址或凭据")
        dependencies = item["dependsOn"]
        _require(type(dependencies) is list and len(dependencies) < _MAX_ITEMS,
                 "服务依赖列表无效")
        unique = {_lower(item["name"])}
        for dependency in dependencies:
            _label(dependency)
            _require(_lower(dependency) not in unique, "服务依赖重复或指向自身")
            unique.add(_lower(dependency))
        # 重建固定字段顺序；不得直接对输入字典编码后认为它是规范格式。
        items.append({key: item[key] for key in fields})
    _require(raw["schema"] == 1 or any("allowedFrom" in item for item in items),
             "第二版清单缺少升级起点限制")
    exact_names = {item["name"] for item in items}
    for item in items:
        _require(set(item["dependsOn"]) <= exact_names, "依赖服务不在清单中")
    done, ordered = set(), []
    while len(ordered) < len(items):
        ready = next((item for item in items if item["name"] not in done
                      and set(item["dependsOn"]) <= done), None)
        _require(ready is not None, "服务之间存在循环依赖")
        done.add(ready["name"])
        ordered.append(ready)
    canonical = {"schema": raw["schema"], "project": raw["project"],
                 "projectId": raw["projectId"], "version": raw["version"],
                 "items": items}
    encoded = json.dumps(canonical, ensure_ascii=False,
                         separators=(",", ":"), allow_nan=False).encode("utf-8")
    _require(encoded == body, "清单编码不规范")
    return raw, ordered, total


def _identity(metadata: os.stat_result) -> tuple:
    return (metadata.st_dev, metadata.st_ino, metadata.st_mode,
            metadata.st_size, metadata.st_mtime_ns, metadata.st_ctime_ns,
            metadata.st_nlink)


def _read_exact(source: BinaryIO, size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = source.read(size - len(data))
        _require(bool(chunk), "离线包被截断")
        data.extend(chunk)
    return bytes(data)


def _write_all(destination: BinaryIO, chunk: bytes) -> None:
    view = memoryview(chunk)
    while view:
        written = destination.write(view)
        _require(type(written) is int and 0 < written <= len(view),
                 "制品输出未完整写入")
        view = view[written:]


def _watch_input(descriptor: int) -> Optional[int]:
    """Watch only the already-open Linux inode. Otherwise rehash at copy boundaries."""
    if not sys.platform.startswith("linux"):
        return None
    watch = -1
    try:
        import ctypes
        libc = ctypes.CDLL(None)
        init = libc.inotify_init1
        init.argtypes = [ctypes.c_int]
        init.restype = ctypes.c_int
        add = libc.inotify_add_watch
        add.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
        add.restype = ctypes.c_int
        watch = init(os.O_CLOEXEC | os.O_NONBLOCK)
        if watch < 0:
            return None
        # IN_MODIFY, IN_ATTRIB, IN_CLOSE_WRITE, IN_DELETE_SELF, IN_MOVE_SELF.
        # No directory watch, and no path from the manifest or the user.
        name = f"/proc/self/fd/{descriptor}".encode("ascii")
        if add(watch, name, 0x002 | 0x004 | 0x008 | 0x400 | 0x800) >= 0:
            return watch
    except (ImportError, AttributeError, OSError):
        pass
    if watch >= 0:
        os.close(watch)
    return None


class Bundle:
    """`with Bundle(Path(...)) as bundle:` 完整校验后只读访问。

    copy 按服务名流式复制，不打开清单里的任何路径。输入变动、摘要或输出错误
    会抛 ValueError；输出可能已有前缀，调用方应使用自己的排他临时文件，仅在
    成功返回后提交，失败自行丢弃。摘要用于内容一致性，不能替代来源认证。
    """

    def __init__(self, path: Path):
        try:
            self._path = Path(path)
        except Exception:
            raise ValueError("离线包路径无效") from None
        self._file: Optional[BinaryIO] = None
        self._watch: Optional[int] = None
        self._dirty = False
        self._length = 0
        self._snapshot = None
        self._manifest = None
        self._items = None
        self._digest = None
        self._sha256 = None
        self._offsets = {}

    def __enter__(self) -> Bundle:
        if self._file is not None:
            raise ValueError("离线包已打开")
        self._manifest = self._items = self._digest = self._sha256 = None
        self._offsets = {}
        try:
            before = self._path.lstat()
            _require(stat.S_ISREG(before.st_mode), "离线包必须是普通文件")
            _require(0 < before.st_size <= _PREFIX + _MAX_HEADER + _MAX_TOTAL,
                     "离线包为空或超过大小限制")
            flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
            flags |= getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_CLOEXEC", 0)
            descriptor = os.open(self._path, flags)
            try:
                self._file = os.fdopen(descriptor, "rb", buffering=0)
            except Exception:
                os.close(descriptor)
                raise
            self._watch = _watch_input(self._file.fileno())
            self._dirty = False
            self._length = before.st_size
            self._snapshot = _identity(before)
            self._unchanged()
            whole = hashlib.sha256()
            prefix = _read_exact(self._file, _PREFIX)
            whole.update(prefix)
            magic, size = struct.unpack(">4sI", prefix[:8])
            _require(magic == b"RDB1" and 0 < size <= _MAX_HEADER,
                     "未知离线包版本或清单长度无效")
            _require(_PREFIX + size <= before.st_size, "离线包头部被截断")
            body = _read_exact(self._file, size)
            whole.update(body)
            digest = hashlib.sha256(body).digest()
            _require(digest == prefix[8:], "清单摘要不匹配")
            manifest, ordered, total = _manifest(body)
            _require(before.st_size == _PREFIX + size + total,
                     "离线包长度与清单不一致")
            offsets = {}
            for item in manifest["items"]:
                offsets[item["name"]] = (self._file.tell(), item["size"], item["sha256"])
                payload = hashlib.sha256()
                remaining = item["size"]
                while remaining:
                    chunk = _read_exact(self._file, min(_BLOCK, remaining))
                    payload.update(chunk)
                    whole.update(chunk)
                    remaining -= len(chunk)
                _require(payload.hexdigest() == item["sha256"], "包内制品摘要不匹配")
            _require(self._file.tell() == before.st_size and not self._file.read(1),
                     "离线包含尾随数据")
            expected = whole.hexdigest()
            self._unchanged(expected)
            self._offsets = offsets
            self._manifest = manifest
            self._items = ordered
            self._digest = digest.hex()
            self._sha256 = expected
            return self
        except _Invalid as error:
            self._close()
            raise ValueError(str(error)) from None
        except Exception:
            self._close()
            raise ValueError("无法读取或校验离线包") from None

    def _close(self) -> None:
        if self._watch is not None:
            watch, self._watch = self._watch, None
            try:
                os.close(watch)
            except OSError:
                pass
        if self._file is not None:
            try:
                self._file.close()
            except Exception:
                pass
            self._file = None

    def __exit__(self, kind, error, traceback) -> bool:
        self._close()
        return False

    def _check_content(self, expected: Optional[str]) -> None:
        # A same-length write can share both mtime and ctime with the original.
        # Fail closed for any queued event, an invalid watch, or queue overflow.
        _require(not self._dirty, "离线包在读取期间发生变化")
        if self._watch is not None:
            try:
                os.read(self._watch, 4096)
            except BlockingIOError:
                return
            except OSError:
                pass
            self._dirty = True
            raise _Invalid("离线包在读取期间发生变化")
        if expected is None:
            return
        # No inotify or procfs. Recheck the entire approved byte range, including
        # other services. Bound reads even if the file keeps growing.
        self._file.seek(0)
        remaining = self._length
        whole = hashlib.sha256()
        while remaining:
            chunk = _read_exact(self._file, min(_BLOCK, remaining))
            remaining -= len(chunk)
            whole.update(chunk)
        self._dirty = bool(self._file.read(1)) or whole.hexdigest() != expected
        _require(not self._dirty, "离线包在读取期间发生变化")

    def _unchanged(self, expected: Optional[str] = None) -> None:
        _require(self._file is not None, "离线包尚未打开或已关闭")
        self._check_content(expected or self._sha256)
        descriptor = os.fstat(self._file.fileno())
        path = self._path.lstat()
        _require(stat.S_ISREG(descriptor.st_mode) and stat.S_ISREG(path.st_mode)
                 and _identity(descriptor) == self._snapshot
                 and _identity(path) == self._snapshot,
                 "离线包在读取期间发生变化")

    @property
    def manifest(self) -> dict:
        if self._manifest is None:
            raise ValueError("离线包尚未通过校验")
        return copy.deepcopy(self._manifest)

    @property
    def items(self) -> list:
        if self._items is None:
            raise ValueError("离线包尚未通过校验")
        return copy.deepcopy(self._items)

    @property
    def digest(self) -> str:
        if self._digest is None:
            raise ValueError("离线包尚未通过校验")
        return self._digest

    @property
    def sha256(self) -> str:
        if self._sha256 is None:
            raise ValueError("离线包尚未通过校验")
        return self._sha256

    def copy(self, name: str, stream: BinaryIO) -> None:
        try:
            self._unchanged()
            _require(type(name) is str and name in self._offsets,
                     "清单中没有指定服务")
            offset, size, expected = self._offsets[name]
            self._file.seek(offset)
            digest = hashlib.sha256()
            remaining = size
            while remaining:
                chunk = _read_exact(self._file, min(_BLOCK, remaining))
                digest.update(chunk)
                _write_all(stream, chunk)
                remaining -= len(chunk)
            _require(self._file.tell() == offset + size
                     and digest.hexdigest() == expected, "制品长度或摘要已改变")
            self._unchanged()
        except _Invalid as error:
            raise ValueError(str(error)) from None
        except Exception:
            raise ValueError("无法复制制品或离线包已变化") from None
