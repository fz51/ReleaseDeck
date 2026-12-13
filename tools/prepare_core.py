"""Build local copies of both Go interfaces for Flutter tests, without downloading dependencies."""
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    system = sys.platform
    if system not in {"linux", "darwin", "win32"}:
        raise SystemExit("Use a desktop host with Go and a C compiler.")
    directory = ROOT / ".dart_tool" / "rd-test-core"
    directory.mkdir(parents=True, exist_ok=True)
    tool = "ReleaseDeckCore.exe" if system == "win32" else "ReleaseDeckCore"
    library = {"linux": "libReleaseDeckCore.so", "darwin": "libReleaseDeckCore.dylib",
               "win32": "ReleaseDeckCore.dll"}[system]
    env = {**os.environ, "GOPROXY": "off", "GONOPROXY": "none", "GOSUMDB": "sum.golang.org",
           "GOWORK": "off", "GOTOOLCHAIN": "local", "GOENV": "off", "GOFLAGS": ""}
    with tempfile.TemporaryDirectory(dir=directory) as td:
        for target, name, flags in (
                ("deck-core", tool, []),
                ("deck-ffi", library, ["-buildmode=c-shared"])):
            subprocess.run(["go", "build", "-mod=vendor", "-buildvcs=false", "-trimpath", *flags,
                            "-o", str(Path(td) / name),
                            "./cmd/" + target], cwd=ROOT / "core", check=True,
                           env={**env, "CGO_ENABLED": "1" if flags else "0"})
        smoke = subprocess.run([str(Path(td) / tool)], timeout=15, check=True, capture_output=True,
                               input=b'{"v":1,"op":"plan","deps":[[1],[]],"sizes":[1,2]}')
        if smoke.stderr or json.loads(smoke.stdout) != {
                "v": 1, "ok": True, "order": [1, 0], "dependencies": [[1], []], "total": 3}:
            raise SystemExit("Go backend protocol smoke test failed")
        # A separate process releases the file before os.replace on Windows.
        subprocess.run([sys.executable, "-I", "-c",
                        "import ctypes, sys; lib = ctypes.CDLL(sys.argv[1]); lib.RDHandle; lib.RDTransform",
                        str(Path(td) / library)], check=True, timeout=15)
        for name in [tool, library]:
            os.replace(Path(td) / name, directory / name)
            print("Ready:", name)


if __name__ == "__main__":
    main()
