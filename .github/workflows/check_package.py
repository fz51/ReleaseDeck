"""上传预览包前读取归档，确认它包含本平台实际启动所需的文件。"""

import os
from pathlib import Path, PurePosixPath
import plistlib
import stat
import struct
import sys
import tarfile
import zipfile


RUNNER = Path(__file__).resolve().parents[2] / "assets/runner.py"
APP_ID = "dev.releasedeck.app"
ANDROID = "ReleaseDeck-android-preview.apk"
LINUX = "ReleaseDeck-linux-x64.tar.gz"
WINDOWS = "ReleaseDeck-windows-x64.zip"
MACOS = "ReleaseDeck-macos.zip"
IOS = "ReleaseDeck-ios-simulator.zip"


def _path(name):
    # Compress-Archive 的部分版本使用反斜杠。先规范分隔符，再查路径冲突。
    name = name.replace("\\", "/")
    if not name or name.startswith("/") or ":" in name or "\0" in name or ".." in name.split("/"):
        raise ValueError(f"不安全的归档路径 {name!r}")
    return str(PurePosixPath(name))


def _reader(archive, platform):
    """只在归档内解析文件，不把程序或符号链接释放到构建机。"""
    files, links, directories, seen = {}, {}, set(), set()
    linux = platform == LINUX
    for entry in archive if linux else archive.infolist():
        name = _path(entry.name if linux else entry.orig_filename)
        key = name.casefold() if platform == WINDOWS else name
        if key in seen:
            raise ValueError(f"归档路径重复 {name}")
        seen.add(key)
        directories.update(map(str, PurePosixPath(name).parents))
        mode = entry.mode if linux else entry.external_attr >> 16
        is_dir = entry.isdir() if linux else entry.orig_filename.endswith(("/", "\\"))
        if is_dir:
            if not linux and stat.S_IFMT(mode) not in (0, stat.S_IFDIR):
                raise ValueError(f"非法目录类型 {name}")
            directories.add(name)
            continue
        regular = entry.isfile() if linux else stat.S_IFMT(mode) in (0, stat.S_IFREG)
        if not linux and stat.S_ISLNK(mode):
            # ditto 保留 *.framework/Resources -> Versions/Current/Resources 等相对链接。
            if platform not in (MACOS, IOS) or ".framework/" not in name:
                raise ValueError(f"不允许的符号链接 {name}")
            target = _path(archive.read(entry).decode("utf-8"))
            links[name] = str(PurePosixPath(name).parent / target)
        elif regular:
            files[name] = (entry, mode)
        else:
            raise ValueError(f"不允许的归档成员 {name}")

    if directories.intersection(files) or directories.intersection(links):
        raise ValueError("归档目录与文件或链接冲突")

    def resolve(name):
        visited = set()
        pending = list(reversed(name.split("/")))
        parts = []
        while pending:
            parts.append(pending.pop())
            current = "/".join(parts)
            if current in links:
                if current in visited:
                    raise ValueError(f"符号链接循环 {current}")
                visited.add(current)
                pending.extend(reversed(links[current].split("/")))
                parts = []
        return "/".join(parts)

    for name in links:
        target = resolve(name)
        if target not in files and target not in directories:
            raise ValueError(f"无效的框架链接 {name}")

    if linux:
        # tarfile 遇到 TAR 结束块即停止，读到 gzip 尾部才会验证 CRC 和长度。
        while archive.fileobj.read(1024 * 1024):
            pass
    else:
        broken = archive.testzip()
        if broken is not None:
            raise ValueError(f"文件校验失败 {broken}")

    def read(name, executable=False):
        name = resolve(name)
        if name not in files:
            raise ValueError(f"缺少文件 {name}")
        entry, mode = files[name]
        if executable and not mode & 0o111:
            raise ValueError(f"缺少执行权限 {name}")
        with (archive.extractfile(entry) if linux else archive.open(entry)) as source:
            data = source.read()
        if not data:
            raise ValueError(f"文件为空 {name}")
        return data

    return read


def _elf(read, name, machine, snapshot=None, executable=False):
    data = read(name, executable)
    bits = 1 if machine == 40 else 2
    if (len(data) < (52 if bits == 1 else 64) or data[:7] != b"\x7fELF" + bytes([bits, 1, 1])
            or int.from_bytes(data[16:18], "little") not in ((2, 3) if executable else (3,))
            or int.from_bytes(data[18:20], "little") != machine):
        raise ValueError(f"ELF 格式或架构错误 {name}")
    # Windows 和 Linux 的 app.so 同为 ELF x64，使用 Dart 快照头区分目标平台。
    if snapshot and b" " + snapshot + b" " not in data[:4096]:
        raise ValueError(f"Dart 快照目标错误 {name}")


def _pe(read, name, dll):
    data = read(name)
    offset = int.from_bytes(data[60:64], "little")
    header = data[offset:offset + 26]
    if (data[:2] != b"MZ" or offset < 64 or header[:6] != b"PE\0\0\x64\x86"
            or header[24:26] != b"\x0b\x02" or bool(header[23] & 0x20) != dll):
        raise ValueError(f"Windows x64 程序格式错误 {name}")


def _macho(name, data, executable=False, aot=False):
    error = ValueError(f"Mach-O 格式或架构错误 {name}")

    def thin(offset, size):
        if size < 32 or offset + size > len(data):
            raise error
        magic, cpu, _, kind = struct.unpack_from("<IIII", data, offset)
        if (magic != 0xfeedfacf or cpu not in (0x01000007, 0x0100000c)
                or kind != (2 if executable else 6)):
            raise error
        if aot:
            target = b" x64 macos " if cpu == 0x01000007 else b" arm64 macos "
            if data.find(target, offset, offset + size) < 0:
                raise ValueError(f"macOS Dart 快照目标错误 {name}")
        return cpu

    # 单架构和 Universal（x86_64、arm64）都检查实际 Mach-O 切片。
    if data[:4] not in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        return {thin(0, len(data))}
    record = struct.Struct(">IIIII" if data[3] == 0xbe else ">IIQQII")
    count = int.from_bytes(data[4:8], "big")
    if count not in (1, 2) or len(data) < 8 + count * record.size:
        raise error
    cpus = set()
    for i in range(count):
        cpu, _, offset, size, *_ = record.unpack_from(data, 8 + i * record.size)
        if cpu in cpus or cpu != thin(offset, size):
            raise error
        cpus.add(cpu)
    return cpus


def _icu(read, name):
    if read(name)[2:4] != b"\xda\x27":
        raise ValueError(f"ICU 数据格式错误 {name}")


def _android(read):
    manifest = read("AndroidManifest.xml")
    if manifest[:4] != b"\x03\0\x08\0" or not any(
            (APP_ID + "\0").encode(enc) in manifest for enc in ("utf-8", "utf-16le")):
        raise ValueError("AndroidManifest.xml 格式或应用标识错误")
    if not read("classes.dex").startswith(b"dex\n"):
        raise ValueError("classes.dex 格式错误")
    # preview.yml 构建未拆分的 APK，三个 ABI 均需要引擎与对应的 AOT 快照。
    for abi, machine, snapshot in (("arm64-v8a", 183, b"arm64 android"),
                                   ("armeabi-v7a", 40, b"arm android"),
                                   ("x86_64", 62, b"x64 android")):
        _elf(read, f"lib/{abi}/libflutter.so", machine)
        _elf(read, f"lib/{abi}/libapp.so", machine, snapshot)
    return "assets/flutter_assets"


def _apple(read, simulator):
    root = "Runner.app" if simulator else "ReleaseDeck.app/Contents"
    program = "Runner" if simulator else "MacOS/ReleaseDeck"
    platform = "iPhoneSimulator" if simulator else "MacOSX"
    info = plistlib.loads(read(f"{root}/Info.plist"))
    if (info.get("CFBundleExecutable") != program.split("/")[-1]
            or info.get("CFBundleIdentifier") != APP_ID
            or platform not in info.get("CFBundleSupportedPlatforms", [])):
        raise ValueError(f"Info.plist 与 {platform} 不符")
    name = f"{root}/{program}"
    runner = read(name, executable=True)
    cpus = _macho(name, runner, executable=True)
    # Xcode 16 可将调试代码放在单独的动态库中，旧 Xcode 则直接链接进 Runner。
    if simulator and b"@rpath/Runner.debug.dylib\0" in runner:
        name = f"{root}/Runner.debug.dylib"
        runner = read(name)
        if not cpus.issubset(_macho(name, runner)):
            raise ValueError(f"调试库缺少主程序架构 {name}")
    frameworks = f"{root}/Frameworks"
    engine = "Flutter" if simulator else "FlutterMacOS"
    libraries = ["App", engine]
    for plugin in ("shared_preferences_foundation", "file_picker"):
        if f"@rpath/{plugin}.framework/".encode() in runner:
            libraries.append(plugin)
    for library in libraries:
        name = f"{frameworks}/{library}.framework/{library}"
        aot = library == "App" and not simulator
        if not cpus.issubset(_macho(name, read(name), aot=aot)):
            raise ValueError(f"框架缺少主程序架构 {name}")
    app = f"{frameworks}/App.framework"
    if simulator:
        # flutter build ios --debug --simulator 使用 JIT，App.framework/App 仅为占位库。
        _icu(read, f"{frameworks}/Flutter.framework/icudtl.dat")
        assets = f"{app}/flutter_assets"
        if not read(f"{assets}/kernel_blob.bin").startswith(b"\x90\xab\xcd\xef"):
            raise ValueError("iOS 模拟器 kernel_blob.bin 格式错误")
        for snapshot in ("vm_snapshot_data", "isolate_snapshot_data"):
            if not read(f"{assets}/{snapshot}").startswith(b"\xf5\xf5\xdc\xdc"):
                raise ValueError(f"iOS 模拟器快照格式错误 {snapshot}")
        return assets
    _icu(read, f"{frameworks}/FlutterMacOS.framework/Resources/icudtl.dat")
    return f"{app}/Resources/flutter_assets"


def _check_assets(read, assets):
    if b"assets/runner.py" not in read(f"{assets}/AssetManifest.bin"):
        raise ValueError("Flutter 资源清单缺少执行器")
    read(f"{assets}/fonts/MaterialIcons-Regular.otf")
    bundled = read(f"{assets}/assets/runner.py")
    if bundled.replace(b"\r\n", b"\n") != RUNNER.read_bytes().replace(b"\r\n", b"\n"):
        raise ValueError("包内 assets/runner.py 与当前源码不一致")


def check_package(path):
    platform = path.name
    if platform not in (ANDROID, LINUX, WINDOWS, MACOS, IOS):
        raise ValueError(f"未知预览包 {platform}")
    with (tarfile.open(path, "r:gz") if platform == LINUX else zipfile.ZipFile(path)) as archive:
        read = _reader(archive, platform)
        if platform == LINUX:
            _elf(read, "bundle/releasedeck", 62, executable=True)
            _elf(read, "bundle/lib/libflutter_linux_gtk.so", 62)
            _elf(read, "bundle/lib/libapp.so", 62, b"x64 linux")
            _icu(read, "bundle/data/icudtl.dat")
            assets = "bundle/data/flutter_assets"
        elif platform == WINDOWS:
            _pe(read, "ReleaseDeck.exe", dll=False)
            _pe(read, "ReleaseDeckUpdate.exe", dll=False)
            _pe(read, "flutter_windows.dll", dll=True)
            _elf(read, "data/app.so", 62, b"x64 windows")
            _icu(read, "data/icudtl.dat")
            assets = "data/flutter_assets"
        elif platform == ANDROID:
            assets = _android(read)
        else:
            assets = _apple(read, platform == IOS)
        _check_assets(read, assets)
    print(f"{platform} 已通过归档结构、架构和资源检查")


if __name__ == "__main__":
    # Windows 构建机重定向输出时可能使用 cp1252，统一为 Actions 日志所需的 UTF-8。
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    check_package(Path(os.environ["ARTIFACT"]))
