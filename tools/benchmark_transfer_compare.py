r"""Compare two explicitly trusted Linux builds of tools/benchmark_direct.dart.

Run from the repository root with a fixed Dart/Go toolchain and offline cache.
For example, build the baseline without reading the current working tree:

    mkdir -m 700 build/compare-old
    out="$PWD/build/compare-old"
    mkdir "$out/src"
    git archive 81294ab | tar -x -C "$out/src"
    (cd "$out/src" && dart pub get --offline --enforce-lockfile &&
     CGO_ENABLED=0 GOWORK=off GOPROXY=off GOTOOLCHAIN=local go -C core build \
       -buildmode=exe -trimpath -buildvcs=false -mod=readonly \
       -o "$out/ReleaseDeckCore" ./cmd/deck-core &&
     dart compile exe --packages=.dart_tool/package_config.json \
       tools/benchmark_direct.dart -o "$out/direct")

Use the same benchmark and SDK for this candidate. For its vendored Go modules,
replace -mod=readonly with -mod=vendor in the candidate build. Only use
binaries you built and reviewed. SHA-256 identifies a build, not its provenance.

    python3 -B tools/benchmark_transfer_compare.py --trusted-local-builds \
      --old build/compare-old --new build/compare-new --pairs 6 > comparison.json

Each invocation transfers synthetic data twice over IPv4 loopback. Only its
second result contributes to medians. These timings are not LAN or phone tests.

For --batch, put a separate pair of builds in their own directories. Compile the
same tools/benchmark_direct_many.dart from the current source against each
checkout's package_config.json, naming each executable direct. The runner
requires 32 files of 32 KiB each and a complete sequence of receipt timestamps.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
from statistics import median
import subprocess
import sys
import tempfile


SIZE = 8 * 1024 * 1024 + 71
PROGRAMS = ("direct", "ReleaseDeckCore")
TIMES = ("offerUs", "lastDataUs", "us", "longestTimerGapUs")
BATCH_SIZE = 32 * 32 * 1024
BATCH_TIMES = ("preparedUs", "offerUs", "savedUs", "receiptUs", "us")
TIMEOUT = 180


class Rejected(ValueError):
    """Fixed messages only. Never report machine paths or subprocess output."""


def _owned(info):
    if info.st_uid != os.geteuid() or info.st_mode & 0o6022:
        raise Rejected("unsafe_permissions")


def _snapshot(source, destination):
    """Freeze both executables before the first launch, without dependencies
    from their original directory or environment.
    """
    if source.resolve(strict=True) != source.absolute():
        raise Rejected("use_direct_paths")
    destination.mkdir(mode=0o700)
    hashes = {}
    fd = os.open(source, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
    try:
        _owned(os.fstat(fd))
        for name in PROGRAMS:
            target = destination / name
            file_fd = os.open(name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=fd)
            with os.fdopen(file_fd, "rb") as binary:
                info = os.fstat(file_fd)
                _owned(info)
                if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
                        not info.st_mode & stat.S_IXUSR or not 0 < info.st_size <= 128 << 20 or
                        binary.peek(4)[:4] != b"\x7fELF"):
                    raise Rejected("invalid_build")
                digest = hashlib.sha256()
                with target.open("xb") as output:
                    while block := binary.read(1024 * 1024):
                        if output.tell() + len(block) > info.st_size:
                            raise Rejected("changed_build")
                        digest.update(block)
                        output.write(block)
                    if (output.tell() != info.st_size or
                            os.fstat(file_fd).st_ctime_ns != info.st_ctime_ns):
                        raise Rejected("changed_build")
            target.chmod(0o500)
            hashes[name] = digest.hexdigest()
    finally:
        os.close(fd)
    if len(set(hashes.values())) != 2:
        raise Rejected("invalid_build")
    return hashes


def _unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise Rejected("duplicate_fields")
    return obj


def _samples(data, batch=False):
    times = BATCH_TIMES if batch else TIMES
    fields = {"round", "bytes", *times}
    if batch:
        fields.add("files")
    lines = data.splitlines()
    if len(data) > 2048 or len(lines) != 2:
        raise Rejected("wrong_result_count")
    result = []
    for number, line in enumerate(lines):
        row = json.loads(line.decode("utf-8"), object_pairs_hook=_unique)
        if (not isinstance(row, dict) or set(row) != fields | {"verified"}
                or any(type(row[key]) is not int for key in fields)
                or row["round"] != number or row["verified"] is not True
                or not 0 < row["us"] <= TIMEOUT * 10**6):
            raise Rejected("invalid_result")
        if batch:
            if (row["files"] != 32 or row["bytes"] != BATCH_SIZE
                    or not 0 < row["preparedUs"] <= row["offerUs"] <= row["savedUs"]
                    <= row["receiptUs"] <= row["us"]):
                raise Rejected("invalid_result")
        elif (row["bytes"] != SIZE
              or not 0 < row["offerUs"] <= row["lastDataUs"] <= row["us"]
              or not 0 < row["longestTimerGapUs"] <= row["us"]):
            raise Rejected("invalid_result")
        result.append(row)
    return result


def _run(directory, batch):
    with (tempfile.TemporaryDirectory(dir=directory) as scratch,
          tempfile.TemporaryFile(dir=scratch) as out,
          tempfile.TemporaryFile(dir=scratch) as err):
        proc = subprocess.Popen(
            ["./direct", "1"], cwd=directory, stdin=subprocess.DEVNULL, stdout=out,
            stderr=err, env={"TMPDIR": scratch}, start_new_session=True)
        try:
            proc.wait(timeout=TIMEOUT)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as exc:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
            if isinstance(exc, KeyboardInterrupt):
                raise
            raise Rejected("timeout") from None
        if proc.returncode or os.fstat(err.fileno()).st_size:
            raise Rejected("benchmark_failed")
        out.seek(0)
        return _samples(out.read(2049), batch)


def _compare(old, new, pairs, batch=False):
    if not sys.platform.startswith("linux"):
        raise Rejected("linux_required")
    if old.samefile(new):
        raise Rejected("same_directory")
    with tempfile.TemporaryDirectory(prefix="rd-transfer-") as temp:
        root = Path(temp).absolute()
        builds = {label: _snapshot(path, root / label)
                  for label, path in (("old", old), ("new", new))}
        if builds["old"] == builds["new"]:
            raise Rejected("identical_builds")
        runs = []
        for pair in range(1, pairs + 1):
            for label in (("old", "new") if pair % 2 else ("new", "old")):
                warmup, measured = _run(root / label, batch)
                runs.append({"pair": pair, "build": label,
                             "warmup": warmup, "measured": measured})
        medians = {
            label: {key: median(row["measured"][key] for row in runs if row["build"] == label)
                    for key in (BATCH_TIMES if batch else TIMES)} for label in builds}
        return {"benchmark": "direct-batch-v1" if batch else "direct-loopback-v1",
                "pairs": pairs, "bytes": BATCH_SIZE if batch else SIZE,
                "sha256": builds, "runs": runs, "medians": medians}


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Rejected("invalid_arguments")


def main(argv=None):
    parser = _Parser(description="Compare trusted local Linux direct + ReleaseDeckCore builds.",
                     allow_abbrev=False)
    parser.add_argument("--trusted-local-builds", action="store_true", required=True,
                        help="I trust both locally built programs in each directory.")
    parser.add_argument("--old", type=Path, required=True)
    parser.add_argument("--new", type=Path, required=True)
    parser.add_argument("--batch", action="store_true",
                        help="Expect benchmark_direct_many.dart builds.")
    parser.add_argument("--pairs", type=int, choices=range(2, 21, 2), default=6)
    try:
        args = parser.parse_args(argv)
        result = _compare(args.old, args.new, args.pairs, args.batch)
    except Rejected as exc:
        print(json.dumps({"error": str(exc)}), file=sys.stderr)
        return 1
    except (ValueError, OSError, RuntimeError):
        print('{"error":"invalid_build_or_output"}', file=sys.stderr)
        return 1
    print(json.dumps(result, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
