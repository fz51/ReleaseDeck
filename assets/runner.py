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
    require(state.get("schema") == 1 and state.get("target") == target,
            "目录已绑定其他目标或状态格式不兼容")
    for key in ("current", "previous"):
        require(state[key] == "" or re.fullmatch(VERSION, state[key]), "历史版本号异常")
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
    result.update(extra)
    return result


def read_snapshot(req, state):
    result = snapshot(state)
    if req["action"] == "logs":
        result["logs"] = read_logs(req, state)
    # 断线后只能按同一目标的原请求编号核对。其间可能已有其他设备操作，
    # 查不到记录也不能由当前版本推断上次成功或失败。
    lookup = field(req, "lookupRequestId")
    if lookup:
        require(re.fullmatch(TOKEN, lookup), "待核对的请求编号无效")
        for item in state["history"]:
            if item["requestId"] == lookup:
                result["queriedChange"] = {
                    key: item[key] for key in ("requestId", "action", "version", "ok")}
                break
    if req["action"] == "status":
        result["runtime"] = runtime_status(req, state)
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


def unpack_zip(archive, folder):
    # 不使用 extractall。逐段检查路径并以排他模式创建文件，拒绝越界、链接和重名。
    with zipfile.ZipFile(archive) as bundle:
        entries = bundle.infolist()
        require(0 < len(entries) <= MAX_FILES, "ZIP 为空或条目数超过限制")
        require(sum(info.file_size for info in entries) <= MAX_UNPACKED, "ZIP 解压后超过 2 GiB")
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
    with os.fdopen(os.open(uploaded, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        meta = os.fstat(stream.fileno())
        require(stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1 and meta.st_uid == os.geteuid(),
                "仅接受当前用户独占的普通上传文件")
        try:
            require(0 < meta.st_size <= MAX_UNPACKED, "上传文件为空或超过 2 GiB")
            with source.open("xb") as out:
                shutil.copyfileobj(stream, out, 1024 * 1024)
        finally:
            uploaded.unlink(missing_ok=True)
    require(sha256(source) == wanted, "SHA-256 校验失败，未切换版本")
    payload.mkdir()
    if name.lower().endswith(".zip"):
        unpack_zip(source, payload)
    else:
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


def require_inactive(unit):
    # 首次绑定只接管已准备好的空闲服务，防止失败补偿误停已有业务。
    check = subprocess.run(
        ["systemctl", "show", "--property=LoadState,ActiveState", unit],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, timeout=10)
    fields = check.stdout.splitlines()
    require(check.returncode == 0 and "LoadState=loaded" in fields and "ActiveState=inactive" in fields,
            "首次发布需要已安装且未运行的专属 systemd 服务")


def probe(unit, url):
    # 只读检查。配置了两项时，单元和 HTTP 都必须正常。
    if unit and not systemd("is-active", unit):
        return False
    if not url:
        return True
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(url, timeout=3) as response:
        return 200 <= response.status < 300


def runtime_status(req, state):
    # 只检查已经验证并绑定过的目标。旧记录只有 requiresHttp，无法核实具体地址。
    if not state["current"]:
        return "unverified"
    unit = field(req, "unit")
    url = field(req, "healthUrl")
    if (unit and not re.fullmatch(UNIT, unit)) or unit.removesuffix(".service") != state.get("unit"):
        return "unverified"
    if url or state.get("requiresHttp") or "healthUrlSha256" in state:
        if not url or hashlib.sha256(url.encode()).hexdigest() != state.get("healthUrlSha256"):
            return "unverified"
    if not unit and not url:
        return "files"
    # 单次查询不重试、不重启。探测失败不覆盖发布结果，也不阻止人工回退。
    try:
        if probe(unit, url):
            return "http_ok" if url else "systemd_active"
    except (OSError, ValueError, http.client.HTTPException, subprocess.TimeoutExpired):
        pass
    return "unhealthy"


def activate(unit, url):
    if unit:
        require(systemd("restart", unit), "systemd 重启失败，请检查单元、授权及日志")
    if not unit and not url:
        return "files"
    until = time.monotonic() + HEALTH_TIMEOUT
    while True:
        try:
            if probe(unit, url):
                return "http" if url else "systemd"
        except (OSError, http.client.HTTPException, subprocess.TimeoutExpired):
            pass
        require(time.monotonic() < until, "服务未通过就绪检查")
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


def change(req, root, state):
    action = req["action"]
    unit = field(req, "unit")
    url = field(req, "healthUrl")
    require(not unit or re.fullmatch(UNIT, unit), "systemd 单元名无效")
    if url:
        parsed = urllib.parse.urlsplit(url)
        require(parsed.scheme in ("http", "https") and parsed.hostname and parsed.port != 0
                and not re.search(r"[\s\\@?#]", url), "就绪检查需要不带凭据和参数的 HTTP(S) 地址")
    rid = field(req, "requestId")
    require(re.fullmatch(TOKEN, rid), "请求编号无效")
    # 上传临时路径不参与请求签名。网络断线重传同一请求时复用原结果。
    signed = {key: req.get(key) for key in ("action", "expected", "version", "sha256",
                                           "file", "unit", "healthUrl")}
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
    binding = unit.removesuffix(".service")
    health_digest = hashlib.sha256(url.encode()).hexdigest() if url else ""
    if before:
        require(binding == state["unit"], "systemd 单元与已有服务不一致，请核实目标")
        require(not state.get("requiresHttp") or url, "不能省略已有服务的 HTTP 就绪检查")
        if "healthUrlSha256" in state:
            require(health_digest == state["healthUrlSha256"],
                    "HTTP 就绪检查地址与已有服务不一致，请核实目标")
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
        require(version not in state["artifacts"] and not dest.exists() and not dest.is_symlink(),
                "此版本已存在，禁止覆盖")
    record = {"at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
              "action": action, "version": version, "from": before, "ok": False,
              "requestId": rid, "signature": signature}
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
                state["digests"][version] = tree_hash(payload)
                payload.rename(dest)
                state["artifacts"][version] = record["sha256"]
        else:
            require(tree_hash(dest) == state["digests"][version], "回退版本文件不完整或已变动")
        # 在动 current 之前写下意图。SSH 中断后，下一个客户端只能查看，不能猜测执行结果。
        state["pending"] = record
        save_state(root, state)
        switch(root, version)
        switched = True
        record["verified"] = activate(unit, url)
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
                    activate(unit, url)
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


def run(req):
    require(isinstance(req, dict), "需要 JSON 对象")
    action = field(req, "action")
    require(action in ("status", "deploy", "rollback", "logs"), "不支持的操作")
    target = field(req, "target")
    require(target.strip() and len(target) <= 512, "目标标识无效")
    root = root_path(field(req, "root"))
    if not root.exists():
        if action == "deploy":
            require(req.get("expected") == "", "未找到预期版本，请刷新")
            root.mkdir(parents=True, exist_ok=True)
        elif action in ("status", "logs"):
            return read_snapshot(req, initial_state(target))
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
        return read_snapshot(req, state)
    finally:
        os.close(fd)


if __name__ == "__main__":
    try:
        result = run(json.loads(sys.stdin.buffer.readline(65536).decode("utf-8")))
    except Exception as error:
        result = {"ok": False, "error": describe(error)}
    print(json.dumps(result, ensure_ascii=True, separators=(",", ":")), flush=True)
