"""ReleaseDeck 的无常驻进程执行器。SSH 仅传递此脚本，操作参数从标准输入读取。"""

import datetime
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile


STATE_FILE = ".releasedeck.json"
VERSION = r"(?!.*\.\.)[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}"
TOKEN = r"(?:[0-9a-fA-F]{16,64}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})"
UNIT = r"[a-zA-Z0-9_][a-zA-Z0-9_@.:-]{0,199}"
MAX_UNPACKED = 2 * 1024**3
MAX_FILES = 20000
MAX_STORAGE_RESERVE = 1 << 40
_UNKNOWN_EXPANSION = object()
LOG_BYTES = 64 * 1024
HEALTH_TIMEOUT = 30


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def field(data, name):
    value = data.get(name)
    if value is None:
        return ""
    require(isinstance(value, str), name + " 需要字符串")
    require(not any(ord(c) < 32 for c in value), name + " 含控制字符")
    return value


def valid_name(name):
    require(name not in ("", ".", "..") and "/" not in name and "\\" not in name
            and not any(ord(c) < 32 for c in name) and len(name.encode()) <= 255,
            "文件或目录名称无效")


def root_path(value):
    require(value.startswith(("/", "~/")) and ".." not in value.split("/"),
            "部署目录需要绝对路径或 ~/ 下的子目录")
    root = Path(value).expanduser()
    require(not root.is_symlink() and root.resolve() not in (Path("/"), Path.home().resolve()),
            "禁止使用系统根目录、用户主目录或符号链接")
    root = root.resolve()
    require(not any((parent / STATE_FILE).exists() for parent in root.parents),
            "部署目录不能嵌套在另一个服务内")
    return root


def save_state(root, state):
    # 先持久化完整文件再替换，避免程序中断导致当前版本和历史记录被截断。
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=root, delete=False) as out:
        try:
            json.dump(state, out, ensure_ascii=False, separators=(",", ":"))
            out.flush()
            os.fsync(out.fileno())
            os.replace(out.name, root / STATE_FILE)
        finally:
            Path(out.name).unlink(missing_ok=True)
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def initial_state(target):
    return {"schema": 1, "target": target, "current": "", "previous": "",
            "history": [], "digests": {}, "artifacts": {}, "pending": None}


def inspect_root(root, target):
    marker = root / STATE_FILE
    require(not marker.is_symlink(), "状态文件不能是符号链接")
    if not marker.exists():
        require(not any(root.iterdir()), "目录非空且未由 ReleaseDeck 管理，请指定独立空目录")
        return initial_state(target)
    require(marker.is_file(), "状态文件异常")
    state = json.loads(marker.read_text(encoding="utf-8"))
    # 启用版本核验后升级格式，使只认识 schema 1 的旧客户端无法绕过核验。
    schema = state.get("schema")
    require(type(schema) is int and schema in (1, 2) and state.get("target") == target,
            "目录已绑定其他目标或状态格式不兼容")
    require(state.get("verifyVersion", False) is (schema == 2)
            and (schema == 1 or (state.get("requiresHttp") is True and state.get("healthUrlSha256"))),
            "版本核验绑定异常，请人工核实")
    for key in ("current", "previous"):
        value = state.get(key)
        require(isinstance(value, str) and (not value or re.fullmatch(VERSION, value)), "历史版本号异常")
    releases = root / "releases"
    require(not releases.is_symlink() and (not releases.exists() or releases.is_dir()),
            "版本目录异常，已停止操作")
    return state


def revision(state):
    # 请求编号随每条持久化操作结果改变；版本号回到原值也不能复用旧确认。
    return state["history"][0]["requestId"] if state["history"] else ""


def snapshot(state, **extra):
    # 仅将近期记录发往手机。完整记录留在服务器用于去重和复盘。
    result = {"ok": True, "busy": False, "current": state["current"],
              "previous": state["previous"], "pending": bool(state["pending"]),
              "revision": revision(state),
              "sha256": state["artifacts"].get(state["current"], ""),
              "previousSha256": state["artifacts"].get(state["previous"], ""),
              "history": state["history"][:50]}
    if state["pending"]:
        result["pendingVersion"] = state["pending"]["version"]
        result["pendingRequestId"] = state["pending"]["requestId"]
    if state.get("verifyVersion"):
        result["versionBound"] = True
    result.update(extra)
    return result


def rollback_review(root, state):
    """仅供主动核对。共享锁释放后仍可能有变动，执行回退时必须独立复验。"""
    current, previous = state["current"], state["previous"]
    require(previous, "没有可回退的已验证版本")
    require(current and previous != current, "回退版本与当前版本记录异常，请人工核实")
    history = state.get("history")
    require(isinstance(history, list) and history and all(isinstance(row, dict) for row in history)
            and isinstance(history[0].get("requestId"), str) and re.fullmatch(TOKEN, revision(state)),
            "当前发布修订信息不完整，无法核对回退")

    # ZIP 解压后无法从版本树还原制品摘要。旧历史可能没有逐条保存摘要。
    artifacts = state.get("artifacts")
    artifact = artifacts.get(previous) if isinstance(artifacts, dict) else None
    require(isinstance(artifact, str) and re.fullmatch(r"[0-9a-f]{64}", artifact),
            "回退版本缺少有效的原始制品 SHA-256")
    for row in history:
        if (row.get("action") == "deploy" and row.get("ok") is True
                and row.get("version") == previous and "sha256" in row):
            require(row["sha256"] == artifact, "回退版本制品摘要与发布记录不一致")

    digests = state.get("digests")
    for version, label in ((current, "当前版本"), (previous, "回退版本")):
        expected = digests.get(version) if isinstance(digests, dict) else None
        require(isinstance(expected, str) and re.fullmatch(r"[0-9a-f]{64}", expected),
                f"{label}缺少有效的文件校验记录")
        folder = root / "releases" / version
        try:
            require(folder.resolve(strict=True) == folder, "版本目录异常")
            actual = tree_hash(folder)
        except (OSError, ValueError, RuntimeError):
            raise ValueError(f"{label}目录或文件缺失、不可读或含链接，请人工核实") from None
        require(actual == expected, f"{label}文件与发布记录不一致，请人工核实")
    return {"version": previous, "sha256": artifact, "revision": revision(state)}


def read_snapshot(req, root, state):
    lookup = field(req, "lookupRequestId")
    require(not lookup or re.fullmatch(TOKEN, lookup), "待核对的请求编号无效")
    review = None
    if req.get("verifyRollback") is True:
        unit, url, _ = activation_parameters(req, state)
        check_binding(state, unit, url)
        review = rollback_review(root, state)
    result = snapshot(state)
    if req["action"] == "logs":
        result["logs"] = read_logs(req, state)
    # 断线后只能按同一目标的原请求编号核对。其间可能已有其他设备操作，
    # 查不到记录也不能由当前版本推断上次成功或失败。
    if lookup:
        for item in state["history"]:
            if item["requestId"] == lookup:
                keys = ("requestId", "action", "version", "ok")
                # 旧单服务保留原响应。批次及版本核验按原操作核对，不能用当前版本替代。
                if "batch" in item or item.get("verifyVersion"):
                    keys += ("batch", "from", "sha256", "at", "verified", "restored", "error", "verifyVersion")
                result["queriedChange"] = {key: item[key] for key in keys if key in item}
                break
    if req["action"] == "status":
        # 批次收尾及断线接力要核实实际文件，不能只读状态文件中的历史制品摘要。
        current = state["current"]
        if review is not None:
            result["rollbackReview"] = review
        elif current and "batch" in result.get("queriedChange", {}):
            require(tree_hash(root / "releases" / current) == state["digests"].get(current),
                    "批次核对发现当前版本文件有变动，请人工核实")
        result["runtime"] = runtime_status(req, state)
        if req.get("verifyVersion"):
            result["versionBound"] = state.get("verifyVersion", False)
        if req.get("preflight") is True:
            result["preflight"] = preflight(req, root, state, result["runtime"])
    return result


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def tree_hash(folder):
    """校验解压后的文件，回退前排除曾被手工编辑、替换或污染的版本。"""
    require(folder.is_dir() and not folder.is_symlink(), "找不到完整的版本目录")
    result = hashlib.sha256()
    for item in sorted(folder.rglob("*")):
        mode = item.lstat().st_mode
        require(stat.S_ISREG(mode) or stat.S_ISDIR(mode), "版本中存在特殊文件或符号链接")
        name = item.relative_to(folder).as_posix()
        content = sha256(item) if stat.S_ISREG(mode) else "dir"
        result.update(json.dumps([name, stat.S_IMODE(mode), content]).encode())
    return result.hexdigest()


def valid_reserve(value):
    return type(value) is int and 0 < value <= MAX_STORAGE_RESERVE


def require_free_space(folder, needed, phase, reserve=0):
    # 剩余量已经扣除了当前上传、暂存和旧版本。每个卷只算下一步新增字节和一次预留。
    def check(path, disk, growth):
        try:
            free = shutil.disk_usage(path).free
        except OSError:
            raise ValueError(f"{phase}阶段无法读取{disk}磁盘容量，请检查挂载和权限") from None
        if free < growth + reserve:
            margin = f"需预留 {reserve:,} 字节，" if reserve else ""
            raise ValueError(f"{phase}阶段{disk}磁盘可用 {free:,} 字节，需新增 {growth:,} 字节，"
                             f"{margin}缺口 {growth + reserve - free:,} 字节")

    if reserve:
        inbox = Path.home() / ".releasedeck-inbox"
        try:
            require(not inbox.is_symlink() and inbox.is_dir(), "无法核实收件箱目录，已停止发布")
            separate = inbox.stat().st_dev != folder.stat().st_dev
        except OSError:
            raise ValueError(f"{phase}阶段无法核实收件箱与部署卷，请检查挂载和权限") from None
        if separate:
            check(inbox, "收件箱", 0)
    check(folder, "部署", needed)


def unpack_zip(archive, folder, reserve=0):
    # 不使用 extractall。逐段检查路径并以排他模式创建文件，拒绝越界、链接和重名。
    with zipfile.ZipFile(archive) as bundle:
        entries = bundle.infolist()
        require(0 < len(entries) <= MAX_FILES, "ZIP 为空或条目数超过限制")
        # 从已固定并校验 SHA-256 的同一 ZIP 独立计算。客户端预检值不能授权解压。
        expanded = sum(info.file_size for info in entries)
        require(expanded <= MAX_UNPACKED, "ZIP 解压后超过 2 GiB")
        require_free_space(folder, expanded, "ZIP 解压", reserve)
        files = 0
        for info in entries:
            require(info.filename == info.orig_filename, "ZIP 文件名无效")
            parts = info.filename.removesuffix("/").split("/")
            require(len(parts) <= 64, "ZIP 目录层级过深")
            for part in parts:
                valid_name(part)
            mode = info.external_attr >> 16
            kind = stat.S_IFMT(mode)
            require(kind in (0, stat.S_IFDIR if info.is_dir() else stat.S_IFREG),
                    "ZIP 含特殊文件或符号链接")
            path = folder.joinpath(*parts)
            if info.is_dir():
                path.mkdir(parents=True, exist_ok=True)
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            with bundle.open(info) as source, path.open("xb") as out:
                shutil.copyfileobj(source, out, 1024 * 1024)
            path.chmod(0o755 if mode & 0o111 else 0o644)
            files += 1
        require(files, "ZIP 内没有可发布的文件")


def stage(req, staging, payload):
    name = field(req, "file")
    valid_name(name)
    wanted = field(req, "sha256").lower()
    require(re.fullmatch(r"[0-9a-f]{64}", wanted), "发布必须提供完整的 SHA-256")
    relative = field(req, "upload")
    require(re.fullmatch(r"\.releasedeck-inbox/" + TOKEN + r"\.part", relative), "上传路径无效")
    uploaded = Path.home() / relative
    require(not uploaded.parent.is_symlink(), "上传目录不能为符号链接")
    # 在服务目录中固定副本，后续的校验和解压读取相同的内容。
    source = staging / "source"
    reserve = req.get("storageReserveBytes", 0)
    with os.fdopen(os.open(uploaded, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        meta = os.fstat(stream.fileno())
        require(stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1 and meta.st_uid == os.geteuid(),
                "仅接受当前用户独占的普通上传文件")
        try:
            require(0 < meta.st_size <= MAX_UNPACKED, "上传文件为空或超过 2 GiB")
            require_free_space(staging, meta.st_size, "暂存", reserve)
            # 不让复制期间仍在增长的上传文件突破刚核对过的大小。
            with source.open("xb") as out:
                remaining = meta.st_size
                while remaining:
                    block = stream.read(min(remaining, 1024 * 1024))
                    require(block, "暂存期间上传文件长度变化")
                    out.write(block)
                    remaining -= len(block)
                require(not stream.read(1), "暂存期间上传文件长度变化")
        finally:
            uploaded.unlink(missing_ok=True)
    require(sha256(source) == wanted, "SHA-256 校验失败，未切换版本")
    payload.mkdir()
    if name.lower().endswith(".zip"):
        unpack_zip(source, payload, reserve)
        if reserve:
            # 切换前只保留解压后的内容，压缩副本不再需要。
            source.unlink()
    else:
        # JAR 等单文件在同一暂存目录内改名，不需要另一份文件的空间。
        source.rename(payload / name)


def switch(root, version):
    # 在同一文件系统构造新链接，再一次性替换 current，避免请求看到中间空档。
    if not version:
        (root / "current").unlink(missing_ok=True)
        return
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        link = Path(tmp) / "next"
        link.symlink_to("releases/" + version)
        os.replace(link, root / "current")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # 登录页或其他主机返回 200 不能代表原服务已就绪。
    def redirect_request(self, *args):
        return None


def systemd(action, unit):
    return subprocess.run(
        ["systemctl", "--no-ask-password", action, unit], timeout=25 if action != "is-active" else 4,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0


def unit_state(unit):
    check = subprocess.run(
        ["systemctl", "show", "--property=LoadState,ActiveState", unit],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, timeout=10)
    fields = check.stdout.splitlines()
    require(check.returncode == 0 and "LoadState=loaded" in fields, "请检查 systemd 单元是否已安装并加载")
    return fields


def require_inactive(unit):
    # 首次绑定只接管已准备好的空闲服务，防止失败补偿误停已有业务。
    require("ActiveState=inactive" in unit_state(unit),
            "首次发布需要已安装且未运行的专属 systemd 服务")


class VersionMismatch(ValueError):
    """HTTP 成功，但服务未返回唯一且匹配的版本。不能回显响应头内容。"""


def probe(unit, url, expected_version=""):
    # 只读检查。配置了两项时，单元和 HTTP 都必须正常。
    if unit and not systemd("is-active", unit):
        return False
    if not url:
        return True
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(url, timeout=3) as response:
        if not 200 <= response.status < 300:
            return False
        if expected_version and response.headers.get_all("X-Release-Version") != [expected_version]:
            raise VersionMismatch("X-Release-Version 缺失、重复或与目标版本不匹配")
        return True


def runtime_status(req, state):
    # 只检查已经验证并绑定过的目标。旧记录只有 requiresHttp，无法核实具体地址。
    if not state["current"] or sys.version_info < (3, 9):
        return "unverified"
    unit = field(req, "unit")
    url = field(req, "healthUrl")
    strict = state.get("verifyVersion", False)
    if strict and not req.get("verifyVersion"):
        return "version_required"
    if (unit and not re.fullmatch(UNIT, unit)) or unit.removesuffix(".service") != state.get("unit"):
        return "unverified"
    if url or state.get("requiresHttp") or "healthUrlSha256" in state:
        if not url or hashlib.sha256(url.encode()).hexdigest() != state.get("healthUrlSha256"):
            return "unverified"
    if not unit and not url:
        return "files"
    # 单次查询不重试、不重启。探测失败不覆盖发布结果，也不阻止人工回退。
    try:
        if strict:
            if probe(unit, url, state["current"]):
                return "version_ok"
        elif probe(unit, url):
            return "http_ok" if url else "systemd_active"
    except VersionMismatch:
        return "version_mismatch"
    except (OSError, ValueError, http.client.HTTPException, subprocess.TimeoutExpired):
        pass
    return "unhealthy"


def activate(unit, url, expected_version=""):
    if unit:
        require(systemd("restart", unit), "systemd 重启失败，请检查单元、授权及日志")
    if not unit and not url:
        return "files"
    until = time.monotonic() + HEALTH_TIMEOUT
    while True:
        reason = "服务未通过就绪检查"
        try:
            if probe(unit, url, expected_version):
                if expected_version:
                    return "http_version"
                return "http" if url else "systemd"
        except VersionMismatch as exc:
            # 重启期间旧进程仍可能短暂响应，沿用就绪等待上限。
            reason = str(exc)
        except (OSError, http.client.HTTPException, subprocess.TimeoutExpired):
            pass
        require(time.monotonic() < until, reason)
        time.sleep(1)


def redact(text):
    # 引号中的值可能包含空格，不能只遮盖第一个单词。
    key = r"""(?:authorization|password|passwd|token|secret|api[_-]?key)["']?\s*[:=]\s*"""
    text = re.sub(r"""(?im)(""" + key + r""")(["'])(?:\\.|(?!\2)[^\n\\])*(?:\2|$)""",
                  r"\1\2***\2", text)
    text = re.sub(r"(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)[^\s,]+", r"\1***", text)
    return re.sub(r"""(?i)(""" + key + r""")[^"'\s,;]+""", r"\1***", text)


def read_logs(req, state):
    path = field(req, "logFile")
    unit = field(req, "unit")
    if path:
        require(Path(path).is_absolute(), "日志需要绝对路径")
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            info = os.fstat(stream.fileno())
            require(stat.S_ISREG(info.st_mode), "日志必须是普通文件")
            stream.seek(max(0, info.st_size - LOG_BYTES - 1))
            tail = stream.read(LOG_BYTES + 1)
    elif unit:
        require(re.fullmatch(UNIT, unit), "systemd 单元名无效")
        if state["current"]:
            require(unit.removesuffix(".service") == state["unit"],
                    "日志单元与已有服务不一致，请核实目标")
        result = subprocess.run(
            ["journalctl", "--no-pager", "-u", unit, "-n", "200"], timeout=10,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        require(result.returncode == 0, "读取 journalctl 失败，请检查权限")
        tail = result.stdout
    else:
        tail = "\n".join(
            "{} {} {} {}".format(item["at"], item["action"], item["version"],
                                 "成功" if item["ok"] else item["error"])
            for item in reversed(state["history"][:50])).encode()
    if len(tail) > LOG_BYTES:
        # 多看边界前的一个字节。首行若被截断，可能已丢失 token= 等敏感字段名。
        tail = tail[-LOG_BYTES - 1:].partition(b"\n")[2]
    lines = tail.decode("utf-8", errors="replace").splitlines()[-200:]
    # 非法 UTF-8 的替换字符和脱敏占位符可能使结果变长。
    return redact("\n".join(lines)).encode()[-LOG_BYTES:].decode("utf-8", errors="ignore")


def describe(exc):
    # 不将 HTTP 响应、命令内容或上传数据写入执行历史。
    if isinstance(exc, subprocess.TimeoutExpired):
        return "执行系统命令超时"
    if isinstance(exc, zipfile.BadZipFile):
        return "ZIP 格式或校验异常"
    if isinstance(exc, OSError):
        return "文件或系统操作失败，" + str(exc.strerror or type(exc).__name__)
    if isinstance(exc, ValueError):
        return redact(str(exc))[:300]
    return "处理失败，请检查文件和配置（" + type(exc).__name__ + "）"


def valid_health_url(url):
    # urlsplit 的异常可能回显地址、端口或凭据，预检与实际变更只给固定提示。
    try:
        parsed = urllib.parse.urlsplit(url)
        return (parsed.scheme in ("http", "https") and bool(parsed.hostname)
                and parsed.port != 0 and not re.search(r"[\s\\@?#]", url))
    except ValueError:
        return False


def version_available(root, state, version):
    return version not in state["artifacts"] and not os.path.lexists(root / "releases" / version)


def check_storage(root, size, add, expanded=_UNKNOWN_EXPANSION, *, kind=None, unchanged=False):
    # 只检查最近的现有父目录与收件箱，不能用试写、创建目录或上传来探测权限。
    folder = root
    while not os.path.lexists(folder) and folder != folder.parent:
        folder = folder.parent
    inbox = Path.home() / ".releasedeck-inbox"
    try:
        if os.path.lexists(inbox):
            require(not inbox.is_symlink() and inbox.is_dir() and not inbox.stat().st_mode & 0o077,
                    "请确认收件箱为部署账号独占的普通目录，权限为 0700")
        else:
            inbox = inbox.parent
        releases = root / "releases"
        paths = [folder, inbox]
        if releases.exists():
            paths.append(releases)
        require(all(p.is_dir() and os.access(p, os.W_OK | os.X_OK) for p in paths),
                "请检查部署目录、上级目录和收件箱的写入与进入权限")
    except (OSError, ValueError) as exc:
        add("写入权限", "fail", describe(exc))
        return
    add("写入权限", "ok", "目录权限检查通过，未试写文件")
    if type(size) is not int or not 0 < size <= MAX_UNPACKED:
        add("可用空间", "fail", "制品须为非空文件，最大 2 GiB")
        return
    known = expanded is not _UNKNOWN_EXPANSION
    if known and (type(expanded) is not int or not 0 <= expanded <= MAX_UNPACKED):
        add("可用空间", "fail", "ZIP 解压字节数须为 0 至 2 GiB 范围内的整数")
        return
    if (kind not in (None, "zip", "file") or (kind == "file" and known)
            or (kind == "zip" and not known)):
        add("可用空间", "fail", "制品类型与 ZIP 解压量不匹配，请重新预检")
        return
    # 当前目录树、版本及原始制品摘要均已复核。跳过的实例不会上传，
    # 不应让它在低容量主机上阻断其余实例或同一任务的恢复。
    if unchanged:
        add("可用空间", "ok", "当前制品已核实，无需上传或暂存")
        return
    try:
        # 暂存时原上传与副本共存；关闭并删除原上传后才解压。按每个卷分别取峰值。
        target_id, inbox_id = folder.stat().st_dev, inbox.stat().st_dev
        same = target_id == inbox_id
        free = shutil.disk_usage(folder).free
        staging = size * 2 if same else size
        peak, phase = staging, "暂存"
        if known and size + expanded > staging:
            peak, phase = size + expanded, "ZIP 解压"
        volumes = []
        inbox_free = free if same else shutil.disk_usage(inbox).free
        if not same:
            volumes.append(("收件箱", inbox_free, size, "上传"))
        volumes.append(("部署", free, peak, phase))
    except OSError:
        add("可用空间", "fail", "无法读取磁盘容量，请检查挂载和权限")
        return

    details = []
    status = "ok"
    for disk, available, required, step in volumes:
        detail = f"{disk}磁盘可用 {available:,} 字节，内容峰值 {required:,} 字节（{step}阶段）"
        if available < required:
            status = "fail"
            detail += f"，缺口 {required - available:,} 字节"
        details.append(detail)
    if known:
        detail = "；".join(details) + f"，已计入 ZIP 解压 {expanded:,} 字节"
    elif kind == "file":
        detail = "；".join(details) + "，单文件无需解压"
    else:
        # 老客户端和旧离线请求不区分制品类型，不能声称已验证 ZIP 解压空间。
        if status == "ok":
            status = "warn"
            details[-1] = f"部署磁盘剩余 {free:,} 字节，已计入暂存需求"
        detail = "；".join(details) + "，ZIP 解压另需空间"
    add("可用空间", status, detail)
    if status == "ok" and kind:
        return {"target": target_id, "inbox": inbox_id, "targetFree": free, "inboxFree": inbox_free}


def preflight(req, root, state, runtime):
    checks = []

    def add(label, status, detail):
        checks.append({"label": label, "state": status, "detail": detail})

    supported = sys.version_info >= (3, 9)
    add("Python", "ok" if supported else "fail",
        f"Python {sys.version_info[0]}.{sys.version_info[1]}" if supported else "需要 Python 3.9 或更高版本")
    add("目标目录", "ok", "已核对目标绑定" if (root / STATE_FILE).exists() else "首次部署，尚未绑定")
    current = state["current"]
    intact = False
    if current:
        try:
            intact = tree_hash(root / "releases" / current) == state["digests"].get(current)
        except (OSError, ValueError):
            intact = False
        add("当前文件", "ok" if intact else "fail",
            "与发布记录一致" if intact else "当前版本文件变动或无法校验，请人工核实")
    else:
        add("当前文件", "warn", "首次发布，暂无可自动恢复的旧版本")

    version = req.get("version")
    digest = req.get("artifactSha256")
    unchanged = False
    if not isinstance(version, str) or not re.fullmatch(VERSION, version):
        add("版本号", "fail", "请输入有效版本号")
    elif "artifactSha256" in req and (
            not isinstance(digest, str) or not re.fullmatch(r"[a-fA-F0-9]{64}", digest)):
        add("版本号", "fail", "请提供完整的制品 SHA-256")
    elif current == version and req.get("verifyVersion") and not state.get("verifyVersion"):
        add("版本号", "fail", "启用核验需要发布新版本，不能跳过已有版本")
    elif (intact and version == current and digest
          and digest.lower() == state["artifacts"].get(current)):
        unchanged = True
        add("版本号", "ok", "当前已是相同制品，可跳过发布")
    elif not version_available(root, state, version):
        add("版本号", "fail", "此版本已存在，请更换版本号")
    else:
        add("版本号", "ok", "未发现同名版本")

    storage = check_storage(root, req.get("artifactBytes"), add,
                            req.get("expandedBytes", _UNKNOWN_EXPANSION),
                            kind=req.get("artifactKind"), unchanged=unchanged)

    unit = field(req, "unit")
    if unit and not re.fullmatch(UNIT, unit):
        add("systemd", "fail", "请检查单元名称")
    elif current and re.sub(r"\.service$", "", unit) != state.get("unit"):
        add("systemd", "fail", "单元与已有服务不一致，请核实目标")
    elif not unit:
        add("systemd", "warn", "未配置单元，不会重启服务")
    else:
        try:
            if current:
                require("ActiveState=active" in unit_state(unit), "单元当前未运行，请先核实服务状态")
            else:
                require_inactive(unit)
            add("systemd", "warn", "已确认单元加载和运行状态，未验证重启权限")
        except ValueError as exc:
            add("systemd", "fail", describe(exc))
        except (OSError, subprocess.TimeoutExpired):
            add("systemd", "fail", "无法查询单元，请检查 systemctl、系统服务和读取权限")

    url = field(req, "healthUrl")
    if runtime == "version_required":
        add("运行版本", "fail", "该服务已绑定运行版本核验，请在服务配置中启用")
    elif req.get("verifyVersion") and not url:
        add("运行版本", "fail", "核验运行版本需要健康检查地址")
    elif url and not valid_health_url(url):
        add("HTTP 就绪检查", "fail", "需要不带凭据和参数的 HTTP(S) 地址")
    elif ((state.get("requiresHttp") and not url) or
          ("healthUrlSha256" in state and hashlib.sha256(url.encode()).hexdigest() != state["healthUrlSha256"])):
        add("HTTP 就绪检查", "fail", "地址与已绑定服务不一致，请核对原地址")
    elif not url:
        add("HTTP 就绪检查", "warn", "未配置 HTTP 就绪检查")
    elif not current:
        add("HTTP 就绪检查", "warn", "尚未发布，首次切换后验证 X-Release-Version"
            if req.get("verifyVersion") else "尚未发布，首次切换后验证地址")
    elif runtime == "version_ok":
        add("运行版本", "ok", "当前实例返回 HTTP 2xx，X-Release-Version 与当前版本一致")
    elif runtime == "version_mismatch":
        add("运行版本", "fail", "X-Release-Version 缺失、重复或与当前版本不匹配，请先核实服务")
    elif req.get("verifyVersion") and runtime == "http_ok":
        add("运行版本", "warn", "当前仅核实 HTTP 2xx，本次切换成功后将绑定运行版本核验")
    elif req.get("verifyVersion") and runtime == "unverified":
        add("运行版本", "fail", "当前健康检查地址尚未绑定，请先核实目标")
    elif runtime == "http_ok":
        add("HTTP 就绪检查", "ok", "当前实例返回 HTTP 2xx")
    elif runtime == "unverified":
        add("HTTP 就绪检查", "warn", "尚未核实地址绑定，请确认属于当前实例")
    elif runtime == "unhealthy":
        add("HTTP 就绪检查", "fail", "当前服务未通过就绪检查，请先恢复服务再发布")
    if not url and runtime == "unhealthy":
        add("当前运行状态", "fail", "当前服务未通过就绪检查，请先恢复服务再发布")

    report = {"ready": all(item["state"] != "fail" for item in checks), "checks": checks}
    if storage is not None:
        report["storage"] = storage
    if "storageReserveBytes" in req:
        # 只回显能力。预检保留未扣减的卷信息，由客户端按批次累计并计算预留。
        report["storageReserveBytes"] = req["storageReserveBytes"]
    return report


def validate_batch(req):
    batch = req["batch"]
    require(req["action"] in ("deploy", "rollback") and isinstance(batch, dict)
            and set(batch) == {"id", "manifest", "index"}
            and re.fullmatch(r"[0-9a-fA-F]{32}", field(batch, "id"))
            and re.fullmatch(r"[0-9a-fA-F]{64}", field(batch, "manifest"))
            and type(batch["index"]) is int and batch["index"] >= 0, "项目批次信息无效")
    require(isinstance(req.get("expected"), str) and isinstance(req.get("expectedRevision"), str)
            and re.fullmatch(VERSION, field(req, "version")), "批次变更需要明确版本与操作修订，请重新预检")


def activation_parameters(req, state):
    unit = field(req, "unit")
    url = field(req, "healthUrl")
    strict = req.get("verifyVersion", False)
    require(not state.get("verifyVersion") or strict, "不能关闭已绑定的运行版本核验")
    require(not unit or re.fullmatch(UNIT, unit), "systemd 单元名无效")
    require(not url or valid_health_url(url), "就绪检查需要不带凭据和参数的 HTTP(S) 地址")
    require(not strict or url, "核验运行版本需要有效的 HTTP(S) 健康检查地址")
    return unit, url, strict


def check_binding(state, unit, url):
    binding = unit.removesuffix(".service")
    health_digest = hashlib.sha256(url.encode()).hexdigest() if url else ""
    if state["current"]:
        require(binding == state["unit"], "systemd 单元与已有服务不一致，请核实目标")
        require(not state.get("requiresHttp") or url, "不能省略已有服务的 HTTP 就绪检查")
        if "healthUrlSha256" in state:
            require(health_digest == state["healthUrlSha256"],
                    "HTTP 就绪检查地址与已有服务不一致，请核实目标")
    return binding, health_digest


def change(req, root, state):
    action = req["action"]
    unit, url, strict = activation_parameters(req, state)
    rid = field(req, "requestId")
    require(re.fullmatch(TOKEN, rid), "请求编号无效")
    # 上传临时路径不参与请求签名。网络断线重传同一请求时复用原结果。
    signed = {key: req.get(key) for key in ("action", "expected", "version", "sha256",
                                           "file", "unit", "healthUrl")}
    if strict:
        signed["verifyVersion"] = True
    if "batch" in req:
        signed["batch"] = req["batch"]
    reserve = req.get("storageReserveBytes", 0)
    if reserve:
        signed["storageReserveBytes"] = reserve
    if "expectedRevision" in req:
        # 兼容旧客户端与旧历史记录；新客户端必须携带确认时读到的修订标识。
        expected_revision = req["expectedRevision"]
        require(isinstance(expected_revision, str)
                and (expected_revision == "" or re.fullmatch(TOKEN, expected_revision)),
                "发布状态修订标识无效，请刷新后重新确认")
        signed["expectedRevision"] = expected_revision
    signature = hashlib.sha256(json.dumps(signed, sort_keys=True).encode()).hexdigest()
    for old in state["history"]:
        if old["requestId"] == rid:
            require(old["signature"] == signature, "请求编号已用于不同操作")
            return snapshot(state, ok=old["ok"], error=old.get("error", ""), replayed=True)
    before = state["current"]
    require("expected" in req and req["expected"] == before, "当前版本已变化，请刷新后重新确认")
    if "expectedRevision" in signed:
        require(signed["expectedRevision"] == revision(state),
                "发布记录已变化，请刷新后重新确认")
    if "batch" in signed:
        batch = signed["batch"]
        if action == "deploy":
            require(not any(old.get("batch", {}).get("id", "").lower() == batch["id"].lower()
                            for old in state["history"]), "该批次已执行，请按原请求编号核对")
        else:
            # 仅撤销本批次上一次成功的切换。即便版本号绕回、客户端刷新了修订也不能借用旧批次。
            last = state["history"][0] if state["history"] else {}
            require(last.get("batch") == batch and last["action"] == "deploy" and last["ok"]
                    and last["requestId"] == signed["expectedRevision"]
                    and last["version"] == before and last["from"] == req["version"],
                    "该目标最新变更与原批次不一致，请核实后再回退")
    binding, health_digest = check_binding(state, unit, url)
    if before:
        if action == "deploy" and "batch" in signed:
            # 预检不占用后续执行的锁。实际提交时再次检查，不能覆盖已失效的服务。
            runtime = runtime_status(req, state)
            require(runtime != "version_mismatch", "运行版本与当前版本不匹配，请先核实服务")
            require(runtime != "unhealthy" and (not strict or runtime in ("http_ok", "version_ok")),
                    "当前服务未通过就绪检查，请先恢复服务")
    elif unit:
        require_inactive(unit)
    version = field(req, "version")
    if action == "rollback":
        require(state["previous"], "没有可回退的已验证版本")
        require(not version or version == state["previous"], "回退目标已变化，请刷新后重新确认")
        version = state["previous"]
    require(re.fullmatch(VERSION, version), "版本号无效")
    releases = root / "releases"
    dest = releases / version
    if action == "deploy":
        require(version_available(root, state, version), "此版本已存在，禁止覆盖")
    record = {"at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
              "action": action, "version": version, "from": before, "ok": False,
              "requestId": rid, "signature": signature}
    if "batch" in signed:
        record["batch"] = signed["batch"]
    if strict:
        record["verifyVersion"] = True
    if action == "deploy":
        record["sha256"] = field(req, "sha256").lower()
        require(re.fullmatch(r"[0-9a-f]{64}", record["sha256"]), "发布必须提供完整的 SHA-256")
    else:
        record["sha256"] = state["artifacts"][version]
    # 文件切换前先验证可恢复性，不能把被手工改过的版本当成自动回退基线。
    if before:
        require(tree_hash(releases / before) == state["digests"][before],
                "当前版本文件有变动，请人工核实")
    if not (root / STATE_FILE).exists():
        save_state(root, state)
    switched = False
    try:
        if action == "deploy":
            releases.mkdir(exist_ok=True)
            with tempfile.TemporaryDirectory(dir=root) as tmp:
                payload = Path(tmp) / "payload"
                stage(req, Path(tmp), payload)
                digest = tree_hash(payload)
                if reserve:
                    # 先持久化完整切换意图，让状态文件占用也反映在最终余量中。
                    # 此时制品仍在临时目录；核对不通过即自动清理，不登记未发布的版本。
                    intent = dict(state, pending=record,
                                  digests={**state["digests"], version: digest},
                                  artifacts={**state["artifacts"], version: record["sha256"]})
                    save_state(root, intent)
                    require_free_space(root, 0, "切换前", reserve)
                    payload.rename(dest)
                    state.update(intent)
                else:
                    state["digests"][version] = digest
                    payload.rename(dest)
                    state["artifacts"][version] = record["sha256"]
        else:
            require(tree_hash(dest) == state["digests"][version], "回退版本文件不完整或已变动")
        # 在动 current 之前写下意图。SSH 中断后，下一个客户端只能查看，不能猜测执行结果。
        if not reserve:
            state["pending"] = record
            save_state(root, state)
        switch(root, version)
        switched = True
        record["verified"] = activate(unit, url, version) if strict else activate(unit, url)
    except Exception as exc:
        reason = describe(exc)
        if switched:
            try:
                if before:
                    # 就绪检查期间旧版本也可能被写入，不能重新启动未验证的内容。
                    require(tree_hash(releases / before) == state["digests"][before],
                            "原版本文件有变动，已停止自动恢复")
                switch(root, before)
                if before:
                    # 升级未成功时，旧版本可能没有版本响应头，按它原先绑定的策略核实恢复。
                    if state.get("verifyVersion"):
                        activate(unit, url, before)
                    else:
                        activate(unit, url if not strict or state.get("requiresHttp") else "")
                    reason += "，已恢复至 " + before
                elif unit:
                    require(systemd("stop", unit), "首次启动后停止服务失败")
                record["restored"] = True
            except Exception as restore_error:
                reason += "，恢复失败，需人工核实。" + describe(restore_error)
                record["restored"] = False
        record["error"] = reason
    else:
        record["ok"] = True
        state["current"] = version
        state["previous"] = before
        state["unit"] = binding
        state["requiresHttp"] = bool(url)
        if strict:
            state["schema"] = 2
            state["verifyVersion"] = True
        if url:
            # 旧记录仅要求提供地址。首次验证成功后绑定摘要，防止另一环境代答。
            state["healthUrlSha256"] = health_digest
    if record.get("restored", True):
        state["pending"] = None
    state["history"].insert(0, record)
    try:
        save_state(root, state)
    except OSError:
        # 例如磁盘用尽。不能将只存在于内存中的新版本当作已持久化的成功版本。
        durable = inspect_root(root, state["target"])
        return snapshot(durable, ok=False, pending=True, error="写入发布记录失败，请核实主机状态与磁盘空间")
    return snapshot(state, ok=record["ok"], error=record.get("error", ""))


def execute(req):
    require(isinstance(req, dict), "需要 JSON 对象")
    action = field(req, "action")
    require(action in ("status", "deploy", "rollback", "logs"), "不支持的操作")
    require(type(req.get("verifyVersion", False)) is bool, "版本核验开关必须是布尔值")
    if req.get("verifyVersion") and action in ("deploy", "rollback"):
        require(valid_health_url(field(req, "healthUrl")), "核验运行版本需要有效的 HTTP(S) 健康检查地址")
    require(req.get("preflight", False) is False or (req["preflight"] is True and action == "status"),
            "预检仅支持状态查询")
    if "verifyRollback" in req:
        require(type(req["verifyRollback"]) is bool, "回退核对开关必须是布尔值")
        require(action == "status" and not req.get("preflight"), "回退核对仅支持普通状态查询")
    if "batch" in req:
        validate_batch(req)
    if "storageReserveBytes" in req:
        require(valid_reserve(req["storageReserveBytes"]), "每卷预留空间必须是 1 字节至 1 TiB 的整数")
        require((action == "status" and req.get("preflight") is True)
                or (action == "deploy" and "batch" in req),
                "每卷预留空间仅用于项目预检或批次发布")
    target = field(req, "target")
    require(target.strip() and len(target) <= 512, "目标标识无效")
    root = root_path(field(req, "root"))
    if req.get("verifyRollback"):
        require(Path(req["root"]).expanduser() == root, "回退核对不允许部署目录经过符号链接")
    if not root.exists():
        if action == "deploy":
            require(req.get("expected") == "", "未找到预期版本，请刷新")
            require(not req.get("expectedRevision"), "发布记录已变化，请刷新后重新确认")
            root.mkdir(parents=True, exist_ok=True)
        elif action in ("status", "logs"):
            return read_snapshot(req, root, initial_state(target))
        else:
            return snapshot(initial_state(target), ok=False, error="没有可回退的已验证版本")
    # 目录级 flock 同时覆盖首次认领和所有变更，进程退出后由操作系统释放。
    writing = action in ("deploy", "rollback")
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, (fcntl.LOCK_EX if writing else fcntl.LOCK_SH) | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"ok": False, "busy": True, "error": "该目标有正在执行的操作，请稍后刷新"}
        state = inspect_root(root, target)
        current = root / "current"
        expected = state["current"]
        matches = ((current.is_symlink() and os.readlink(current) == "releases/" + expected
                    and current.is_dir() and not (root / "releases" / expected).is_symlink())
                   if expected else not os.path.lexists(current))
        if not matches or state["pending"]:
            # 待核实时仍可排障，但查看日志不能把未知状态刷新为允许发布。
            result = snapshot(state, ok=False, pending=True, error="变更中断或版本指向异常，请人工核实")
            if action == "status":
                result["runtime"] = "unverified"
            if action == "logs":
                try:
                    result["logs"] = read_logs(req, state)
                except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
                    # 日志不可用也必须保留待核实标记和请求编号。
                    result["error"] += "。读取日志失败，" + describe(exc)
            return result
        if writing:
            try:
                return change(req, root, state)
            except Exception as exc:
                return snapshot(state, ok=False, error=describe(exc))
        return read_snapshot(req, root, state)
    finally:
        os.close(fd)


def run(req):
    if not isinstance(req, dict) or req.get("preflight") is not True:
        return execute(req)
    try:
        result = execute(req)
    except Exception as exc:
        result = {"ok": False, "error": describe(exc)}
    if not result["ok"]:
        # 未取得目标锁、归属不符或待核实时，不继续检查，也不披露其他目标的记录。
        result["preflight"] = {"ready": False, "checks": [
            {"label": "目标状态", "state": "fail", "detail": result["error"]}]}
        if req.get("action") == "status" and valid_reserve(req.get("storageReserveBytes")):
            result["preflight"]["storageReserveBytes"] = req["storageReserveBytes"]
    return result


if __name__ == "__main__":
    try:
        result = run(json.loads(sys.stdin.buffer.readline(65536).decode("utf-8")))
    except Exception as error:
        result = {"ok": False, "error": describe(error)}
    print(json.dumps(result, ensure_ascii=True, separators=(",", ":")), flush=True)
