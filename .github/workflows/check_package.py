"""上传预览包前读取归档，确认它包含本平台实际启动所需的文件。"""

import os
from pathlib import Path
import tarfile
import zipfile


REQUIRED = {
    "ReleaseDeck-android-preview.apk": [
        "AndroidManifest.xml", "classes.dex", "lib/arm64-v8a/libapp.so",
    ],
    "ReleaseDeck-linux-x64.tar.gz": [
        "bundle/releasedeck", "bundle/lib/libapp.so", "bundle/lib/libflutter_linux_gtk.so",
    ],
    "ReleaseDeck-windows-x64.zip": [
        "ReleaseDeck.exe", "flutter_windows.dll", "data/app.so",
    ],
    "ReleaseDeck-macos.zip": [
        "ReleaseDeck.app/Contents/MacOS/ReleaseDeck", "ReleaseDeck.app/Contents/Info.plist",
    ],
    "ReleaseDeck-ios-simulator.zip": [
        "Runner.app/Runner", "Runner.app/Info.plist",
    ],
}


def check_package(path):
    required = REQUIRED[path.name]
    if path.name.endswith(".tar.gz"):
        with tarfile.open(path, "r:gz") as archive:
            files = {entry.name for entry in archive if entry.isfile() and entry.size > 0}
            if not archive.getmember("bundle/releasedeck").mode & 0o111:
                raise ValueError("Linux 可执行文件缺少执行权限")
    else:
        # APK 同样采用 ZIP 格式，检查 CRC 后再核对关键文件。
        with zipfile.ZipFile(path) as archive:
            broken = archive.testzip()
            if broken is not None:
                raise ValueError(f"文件校验失败 {broken}")
            files = {entry.filename.replace("\\", "/") for entry in archive.infolist()
                     if not entry.is_dir() and entry.file_size > 0}
    missing = set(required) - files
    if missing:
        raise ValueError(f"{path.name} 缺少文件 {sorted(missing)}")
    print(f"{path.name} 已通过归档结构检查")


if __name__ == "__main__":
    check_package(Path(os.environ["ARTIFACT"]))
