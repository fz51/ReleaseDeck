"""Create a deterministic standalone Linux operator tool from reviewed sources."""

import hashlib
import os
from pathlib import Path
import sys
import zipfile


def build(destination):
    root = Path(__file__).resolve().parent
    sources = {name: root / name for name in ("__main__.py", "plan.py", "deploy.py", "bundle.py")}
    sources["runner.py"] = root.parents[1] / "assets" / "runner.py"
    contents = {}
    for name, source in sources.items():
        if source.is_symlink() or not source.is_file():
            raise ValueError("缺少可信工具源文件")
        data = source.read_bytes()
        compile(data, name, "exec")
        contents[name] = data
    with destination.open("xb") as output:
        with zipfile.ZipFile(output, "w") as archive:
            for name, data in sorted(contents.items()):
                archive.writestr(zipfile.ZipInfo(name), data)
        output.flush()
        os.fsync(output.fileno())
    with zipfile.ZipFile(destination) as archive:
        if any(archive.read(name) != data for name, data in contents.items()):
            raise ValueError("工具归档校验失败")
    print(hashlib.sha256(destination.read_bytes()).hexdigest(), destination.name)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("python3 -I tools/offline/build.py <新文件.pyz>")
    build(Path(sys.argv[1]))
