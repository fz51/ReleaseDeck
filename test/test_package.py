"""用内存构造最小程序头与归档，离线验证五端打包检查。"""

import gzip
import importlib.util
import io
from pathlib import Path
import plistlib
import stat
import struct
import tarfile
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "check_package", ROOT / ".github/workflows/check_package.py"
)
package = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(package)

MAC = "ReleaseDeck.app/Contents"
IOS = "Runner.app"
X64, ARM64 = 0x01000007, 0x0100000c
ICU = b"\x90\0\xda\x27"


def elf(machine, snapshot=b""):
    bits = 1 if machine == 40 else 2
    header = struct.pack("<4sBBB9xHH", b"\x7fELF", bits, 1, 1, 3, machine)
    return header.ljust(64, b"\0") + b"product " + snapshot + b" null-safety\0"


def bridge_elf(machine, *, transform_info=0x12, transform_visibility=0, transform_section=1):
    header = bytearray(elf(machine)[:64])
    names = b"\0RDHandle\0RDTransform\0"
    if machine == 40:
        section = struct.Struct("<10I")
        symbol = struct.Struct("<I8xBBH")
        struct.pack_into("<I10xHH", header, 32, 64, section.size, 4)
    else:
        section = struct.Struct("<IIQQQQIIQQ")
        symbol = struct.Struct("<IBBH16x")
        struct.pack_into("<Q10xHH", header, 40, 64, section.size, 4)
    # null, text, dynstr, dynsym
    strings = len(header) + section.size * 4
    table = strings + len(names)
    sections = (bytes(section.size) + section.pack(0, 1, 6, 0, 0, 0, 0, 0, 1, 0)
                + section.pack(0, 3, 2, 0, strings, len(names), 0, 0, 1, 0)
                + section.pack(0, 11, 2, 0, table, symbol.size * 3, 2, 1, 4, symbol.size))
    symbols = (bytes(symbol.size) + symbol.pack(1, 0x12, 0, 1)
               + symbol.pack(names.index(b"RDTransform"), transform_info, transform_visibility, transform_section))
    return bytes(header) + sections + names + symbols


def pe(dll=False):
    return struct.pack("<2s58xI4sH16xHH", b"MZ", 64, b"PE\0\0", 0x8664,
                       0x2022 if dll else 0x22, 0x20b)


def macho(cpus, kind, aot=False, bridge=False, transform_type=0x0f):
    slices = []
    for cpu in cpus:
        header = struct.pack("<IIII16x", 0xfeedfacf, cpu, 0, kind)
        if aot:
            header += b" x64 macos " if cpu == X64 else b" arm64 macos "
        if kind == 2 or bridge:
            names = b"\0_RDHandle\0_RDTransform\0"
            symbols = (struct.pack("<IBBHQ", 1, 0x0f, 1, 0, 1)
                       + struct.pack("<IBBHQ", names.index(b"_RDTransform"), transform_type, 1, 0, 2))
            header = header[:16] + struct.pack("<II8x", 1, 24)
            header += struct.pack("<IIIIII", 2, 24, 56, 2, 56 + len(symbols), len(names))
            header += symbols + names
        slices.append(header)
    if len(cpus) == 1:
        return slices[0]
    header = struct.pack(">II", 0xcafebabe, len(cpus))
    offset = 8 + 20 * len(cpus)
    for cpu, data in zip(cpus, slices):
        header += struct.pack(">IIIII", cpu, 0, offset, len(data), 0)
        offset += len(data)
    return header + b"".join(slices)


def assets(root):
    return {
        f"{root}/AssetManifest.bin": b"\r\x01\x07\x10assets/runner.py",
        f"{root}/fonts/MaterialIcons-Regular.otf": b"OTTO",
        f"{root}/assets/runner.py": (ROOT / "assets/runner.py").read_bytes(),
    }


def linux():
    return {
        "bundle/releasedeck": elf(62),
        "bundle/ReleaseDeckCore": elf(62),
        "bundle/lib/libapp.so": elf(62, b"x64 linux"),
        "bundle/lib/libflutter_linux_gtk.so": elf(62),
        "bundle/data/icudtl.dat": ICU,
        **assets("bundle/data/flutter_assets"),
    }


def windows():
    return {
        "ReleaseDeck.exe": pe(),
        "ReleaseDeckUpdate.exe": pe(),
        "ReleaseDeckCore.exe": pe(),
        "flutter_windows.dll": pe(dll=True),
        "data/app.so": elf(62, b"x64 windows"),
        "data/icudtl.dat": ICU,
        **assets("data/flutter_assets"),
    }


def android():
    files = {
        "AndroidManifest.xml": b"\x03\0\x08\0" + "dev.releasedeck.app\0".encode("utf-16le"),
        "classes.dex": b"dex\n035\0",
        **assets("assets/flutter_assets"),
    }
    for abi, machine, cpu in (("arm64-v8a", 183, b"arm64"), ("armeabi-v7a", 40, b"arm"),
                              ("x86_64", 62, b"x64")):
        files[f"lib/{abi}/libapp.so"] = elf(machine, cpu + b" android")
        files[f"lib/{abi}/libflutter.so"] = elf(machine)
        files[f"lib/{abi}/libReleaseDeckCore.so"] = bridge_elf(machine)
    return files


def apple(simulator=False):
    root, program, engine, cpus = (
        (IOS, "Runner", "Flutter", (ARM64,)) if simulator
        else (MAC, "MacOS/ReleaseDeck", "FlutterMacOS", (X64, ARM64))
    )
    files = {
        f"{root}/{program}": macho(cpus, 2),
        f"{root}/Info.plist": plistlib.dumps({
            "CFBundleIdentifier": "dev.releasedeck.app",
            "CFBundleExecutable": program.split("/")[-1],
            "CFBundleSupportedPlatforms": ["iPhoneSimulator" if simulator else "MacOSX"],
        }, fmt=plistlib.FMT_BINARY),
    }
    for lib in ("App", engine):
        directory = f"{root}/Frameworks/{lib}.framework"
        if simulator:
            files[f"{directory}/{lib}"] = macho(cpus, 6)
        else:
            files[f"{directory}/{lib}"] = f"Versions/Current/{lib}"
            files[f"{directory}/Resources"] = "Versions/Current/Resources"
            files[f"{directory}/Versions/Current"] = "A"
            files[f"{directory}/Versions/A/{lib}"] = macho(cpus, 6, aot=lib == "App")
    app = f"{root}/Frameworks/App.framework"
    if simulator:
        path = f"{app}/flutter_assets"
        files[f"{IOS}/Frameworks/Flutter.framework/icudtl.dat"] = ICU
        files[f"{path}/kernel_blob.bin"] = b"\x90\xab\xcd\xef"
        files[f"{path}/vm_snapshot_data"] = b"\xf5\xf5\xdc\xdc"
        files[f"{path}/isolate_snapshot_data"] = b"\xf5\xf5\xdc\xdc"
    else:
        path = f"{app}/Versions/A/Resources/flutter_assets"
        files[f"{MAC}/Frameworks/FlutterMacOS.framework/Versions/A/Resources/icudtl.dat"] = ICU
    return {**files, **assets(path)}


class PackageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def archive(self, platform, files, mode=0o755):
        # 字符串表示软链目标，字节串表示普通文件。
        path = self.root / platform
        if platform == package.LINUX:
            with tarfile.open(path, "w:gz") as archive:
                for name, data in files.items():
                    entry = tarfile.TarInfo(name)
                    entry.mode = mode
                    if isinstance(data, str):
                        entry.type, entry.linkname = tarfile.SYMTYPE, data
                        archive.addfile(entry)
                    else:
                        entry.size = len(data)
                        archive.addfile(entry, io.BytesIO(data))
        else:
            with zipfile.ZipFile(path, "w") as archive:
                for name, data in files.items():
                    entry = zipfile.ZipInfo(name)
                    kind = stat.S_IFLNK if isinstance(data, str) else stat.S_IFREG
                    entry.external_attr = (kind | mode) << 16
                    archive.writestr(entry, data)
        return path

    def reject(self, platform, files, message, **options):
        path = self.archive(platform, files, **options)
        with self.assertRaisesRegex(ValueError, message):
            package.check_package(path)

    def test_five_platforms(self):
        for platform, files in ((package.LINUX, linux()), (package.WINDOWS, windows()),
                                (package.ANDROID, android()), (package.MACOS, apple()),
                                (package.IOS, apple(True))):
            with self.subTest(platform=platform):
                package.check_package(self.archive(platform, files))

    def test_windows_separators_and_crlf_only(self):
        files = {k.replace("/", "\\"): v for k, v in windows().items()}
        runner = r"data\flutter_assets\assets\runner.py"
        files[runner] = files[runner].replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        package.check_package(self.archive(package.WINDOWS, files))
        files[runner] += b"\r\n"
        self.reject(package.WINDOWS, files, "源码不一致")

    def test_windows_pe_kind_arch_and_aot_target(self):
        for name, data in (("ReleaseDeck.exe", pe(True)), ("ReleaseDeckUpdate.exe", pe(True)), ("flutter_windows.dll", pe()),
                           ("ReleaseDeck.exe", pe().replace(b"\x64\x86", b"\x64\xaa"))):
            self.reject(package.WINDOWS, {**windows(), name: data}, "Windows x64")
        self.reject(package.WINDOWS, {**windows(), "data/app.so": elf(62, b"x64 linux")}, "快照")

    def test_linux_arch_mode_and_links(self):
        self.reject(package.LINUX, linux(), "执行权限", mode=0o644)
        self.reject(package.LINUX, {**linux(), "bundle/releasedeck": elf(183)}, "ELF")
        self.reject(package.LINUX, {**linux(), "bundle/releasedeck": "lib/libapp.so"}, "归档成员")

    def test_go_core_must_be_in_every_platform_package(self):
        self.reject(package.WINDOWS, {**windows(), "ReleaseDeckCore.DLL": pe(True)}, "核心测试库")
        self.reject(package.LINUX, {**linux(), "bundle/lib/libReleaseDeckCore.so": bridge_elf(62)}, "核心测试库")
        for platform, files, path in (
                (package.LINUX, linux(), "bundle/ReleaseDeckCore"),
                (package.WINDOWS, windows(), "ReleaseDeckCore.exe"),
                (package.ANDROID, android(), "lib/arm64-v8a/libReleaseDeckCore.so")):
            del files[path]
            self.reject(platform, files, "缺少文件")
        for platform, files, path in (
                (package.MACOS, apple(), f"{MAC}/MacOS/ReleaseDeck"),
                (package.IOS, apple(True), f"{IOS}/Runner"),
                (package.ANDROID, android(), "lib/x86_64/libReleaseDeckCore.so"),
                (package.ANDROID, android(), "lib/armeabi-v7a/libReleaseDeckCore.so"),
                (package.ANDROID, android(), "lib/arm64-v8a/libReleaseDeckCore.so")):
            for symbol in (b"RDHandle", b"RDTransform"):
                with self.subTest(path=path, symbol=symbol):
                    data = files[path].replace(symbol, b"X" * len(symbol), 1)
                    self.reject(platform, {**files, path: data}, "Go 核心入口 .*" + symbol.decode())

    def test_core_functions_must_be_defined_and_visible(self):
        path = "lib/arm64-v8a/libReleaseDeckCore.so"
        for data in (bridge_elf(183, transform_info=0x11), bridge_elf(183, transform_section=0),
                     bridge_elf(183, transform_visibility=2)):
            self.reject(package.ANDROID, {**android(), path: data}, "Go 核心入口 RDTransform")
        self.reject(package.ANDROID, {**android(), path: bridge_elf(183)[:-1]}, "ELF")
        # Undefined, private external, or local symbols cannot stand in for a public definition.
        for kind in (0x01, 0x1f, 0x0e):
            bad = macho((ARM64,), 2, transform_type=kind)
            self.reject(package.IOS, {**apple(True), f"{IOS}/Runner": bad}, "Go 核心入口 _RDTransform")
        # The first slice cannot borrow the second slice's string table.
        bad = bytearray(macho((X64, ARM64), 2))
        first, size = struct.unpack_from(">II", bad, 16)
        struct.pack_into("<I", bad, first + 48, size + 88)
        self.reject(package.MACOS, {**apple(), f"{MAC}/MacOS/ReleaseDeck": bytes(bad)}, "Mach-O")

    def test_android_abi_pairs_and_dex(self):
        files = android()
        self.reject(package.ANDROID, {**files, "classes.dex": b"stub"}, "dex")
        self.reject(package.ANDROID, {**files, "lib/arm64-v8a/libflutter.so": elf(62)}, "ELF")
        del files["lib/armeabi-v7a/libapp.so"]
        self.reject(package.ANDROID, files, "缺少文件")

    def test_flutter_assets_and_icu(self):
        for name in ("data/icudtl.dat", "data/flutter_assets/AssetManifest.bin",
                     "data/flutter_assets/assets/runner.py"):
            self.reject(package.WINDOWS, {**windows(), name: b""}, "文件为空")
        files = windows()
        del files["data/flutter_assets/fonts/MaterialIcons-Regular.otf"]
        self.reject(package.WINDOWS, files, "缺少文件")

    def test_mac_framework_link_chain_and_universal_slices(self):
        directory = f"{MAC}/Frameworks/App.framework"
        for target in ("Current", "B", "../../../../tmp", "/tmp"):
            files = {**apple(), f"{directory}/Versions/Current": target}
            self.reject(package.MACOS, files, "循环|链接|路径")
        files = {**apple(), f"{directory}/Versions/A/App": macho((X64,), 6, aot=True)}
        self.reject(package.MACOS, files, "缺少主程序架构")
        files = {**apple(), f"{directory}/Versions/A/App": macho((X64, ARM64), 6)}
        self.reject(package.MACOS, files, "快照目标")
        files = {**apple(), f"{MAC}/MacOS/ReleaseDeck": macho((X64, ARM64), 2)[:-1]}
        self.reject(package.MACOS, files, "Mach-O")

    def test_ios_simulator_debug_only(self):
        files = apple(True)
        name = f"{IOS}/Info.plist"
        info = plistlib.loads(files[name])
        info["CFBundleSupportedPlatforms"] = ["iPhoneOS"]
        self.reject(package.IOS, {**files, name: plistlib.dumps(info)}, "iPhoneSimulator")
        del files[f"{IOS}/Frameworks/App.framework/flutter_assets/kernel_blob.bin"]
        self.reject(package.IOS, files, "kernel_blob")

    def test_ios_debug_dylib_and_linked_plugin(self):
        files = apple(True)
        files[f"{IOS}/Runner"] += b"@rpath/Runner.debug.dylib\0"
        self.reject(package.IOS, files, "Runner.debug.dylib")
        plugin = "file_picker.framework/file_picker"
        files[f"{IOS}/Runner.debug.dylib"] = macho((ARM64,), 6, bridge=True, transform_type=1)
        self.reject(package.IOS, files, "Go 核心入口 _RDTransform")
        files[f"{IOS}/Runner.debug.dylib"] = macho((ARM64,), 6, bridge=True) + f"@rpath/{plugin}\0".encode()
        self.reject(package.IOS, files, "file_picker")
        files[f"{IOS}/Frameworks/{plugin}"] = macho((ARM64,), 6)
        package.check_package(self.archive(package.IOS, files))

    def test_ios_debug_snapshots_and_icu(self):
        for name in ("Flutter.framework/icudtl.dat", "App.framework/flutter_assets/vm_snapshot_data",
                     "App.framework/flutter_assets/isolate_snapshot_data"):
            files = {**apple(True), f"{IOS}/Frameworks/{name}": b"wrong"}
            self.reject(package.IOS, files, "格式错误")

    def test_unsafe_and_duplicate_paths(self):
        for name in ("/absolute", r"dir\..\out", "C:/out", "../out"):
            self.reject(package.WINDOWS, {**windows(), name: b"x"}, "不安全")
            self.reject(package.LINUX, {**linux(), name: b"x"}, "不安全")
        self.reject(package.WINDOWS, {**windows(), r"data\app.so": b"x"}, "重复")
        self.reject(package.LINUX, {**linux(), "./bundle/releasedeck": b"x"}, "重复")

    def test_archive_integrity_including_unchecked_members(self):
        path = self.archive(package.WINDOWS, {**windows(), "extra": b"UNIQUE_DATA"})
        path.write_bytes(path.read_bytes().replace(b"UNIQUE_DATA", b"UNIQUE_BAD!"))
        with self.assertRaisesRegex(ValueError, "校验失败"):
            package.check_package(path)
        path = self.archive(package.LINUX, linux())
        data = bytearray(path.read_bytes())
        data[-8] ^= 1
        path.write_bytes(data)
        with self.assertRaises(gzip.BadGzipFile):
            package.check_package(path)
