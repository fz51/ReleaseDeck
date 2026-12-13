"""Only the trusted, separately checked deployment plan can describe a local target."""

import hashlib
import hmac
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import stat
import unicodedata
from urllib.parse import urlsplit

import runner


class Refused(ValueError):
    """Messages are fixed, safe to show to an operator."""


def check(condition, message):
    if not condition:
        raise Refused(message)


def digest(value):
    raw = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def unique(pairs):
    result = dict(pairs)
    check(len(result) == len(pairs), "安装单存在重复字段")
    return result


def text(value, maximum, required=False):
    check(isinstance(value, str) and value.strip() == value
          and (value or not required)
          and len(value.encode("utf-16-le")) <= maximum * 2
          and not any(unicodedata.category(c) in ("Cc", "Cf", "Cs", "Zl", "Zp") for c in value),
          "安装单含不安全或超长字段")
    return value


def label(value, required=True):
    name = text(value, 48, required)
    check("/" not in name and "\\" not in name
          and not re.search(r"PRIVATE KEY|(?:password|token|secret|authorization|api[_-]?key)\s*[:=]",
                            name, flags=re.IGNORECASE), "名称无效或疑似凭据")
    return name


def identifier(value, length=32):
    check(re.fullmatch(r"[a-f0-9]{%d,64}" % length, text(value, 64, True)), "安装单编号无效")


def read_plan(path, expected):
    check(re.fullmatch(r"[0-9a-f]{64}", expected), "请通过可信渠道核对完整安装单 SHA-256")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        meta = os.fstat(f.fileno())
        check(stat.S_ISREG(meta.st_mode) and 0 < meta.st_size <= 512 * 1024, "安装单文件无效")
        raw = f.read(meta.st_size + 1)
    check(len(raw) == meta.st_size and hmac.compare_digest(hashlib.sha256(raw).hexdigest(), expected),
          "安装单 SHA-256 不符")
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    check(type(data) is dict and set(data) == {
        "schema", "id", "project", "projectId", "stage", "stageId", "site", "siteId",
        "protected", "user", "address", "manifest", "plan", "steps"
    } and data["schema"] == "ReleaseDeck.offline.v1", "不支持的安装单格式")
    return data


def address(value):
    value = text(value, 264, True)
    parts = urlsplit("//" + value)
    check(not parts.path and parts.hostname and parts.port and
          re.fullmatch(r"(?:[a-zA-Z0-9.-]+|\[[0-9a-fA-F:._]+\]):[0-9]{1,5}", value),
          "主机或端口无效")
    host = parts.hostname
    try:
        ipaddress.ip_address(host)
    except ValueError:
        check(len(host) <= 253 and not re.fullmatch(r"[.0-9]+", host) and
              all(re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", x)
                  for x in host.split(".")), "主机地址格式无效")


def validate_step(step):
    check(type(step) is dict and set(step) == {
        "name", "instance", "instanceId", "target", "template", "root",
        "unit", "healthUrl", "verifyVersion"
    }, "实例字段不完整或含多余配置")
    label(step["name"])
    label(step["instance"], False)
    identifier(step["instanceId"])
    identifier(step["target"], 64)
    check(step["template"] in ("static", "quarkus", "jar", "custom"), "未知的服务类型")
    unit = text(step["unit"], 200)
    check(not unit or re.fullmatch(runner.UNIT, unit), "单元名无效")
    url = text(step["healthUrl"], 2048)
    check(type(step["verifyVersion"]) is bool and (not step["verifyVersion"] or url),
          "版本核验需要健康检查")
    if url:
        check(re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}(?:/[a-zA-Z0-9._~/-]*)?", url)
              and urlsplit(url).port and not set(url.split("/")).intersection({".", ".."}),
              "仅允许本机回环 HTTP 就绪检查，请核实端口和路径")
    raw = text(step["root"], 4096, True)
    check(raw.startswith("~/") and len(raw.encode()) <= 4096,
          "目录必须是当前部署账号主目录下的独立子目录")
    parts = raw[2:].split("/")
    check(not set(parts).intersection({".releasedeck-inbox", ".releasedeck-offline"}), "不能使用保留目录")
    for part in parts:
        check(part and part.strip() == part and part not in (".", "..")
              and len(part.encode()) <= 255
              and all(c in "_.@+ -" or unicodedata.category(c)[0] in "LMN" for c in part),
              "部署路径包含不安全字符")
    return tuple(parts)


def location(step):
    # Do not follow links in parent components. Reject shared writable targets.
    home = Path.home()
    check(home.is_absolute() and home.resolve(strict=True) == home and home != Path("/"),
          "主目录必须是本机真实目录")
    root = home
    for part in [""] + step["root"][2:].split("/"):
        root /= part
        if os.path.lexists(root):
            info = root.lstat()
            check(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid()
                  and not info.st_mode & 0o022, "目录必须由当前账号独占写入且不得经过链接")
    check(runner.root_path(step["root"]) == root, "部署路径已变化")
    return root


def validate(data, bundle):
    check(os.geteuid() != 0 and os.getuid() == os.geteuid(), "须使用普通部署账号，不能提权运行")
    user = text(data["user"], 64, True)
    check(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]{0,63}", user)
          and user == pwd.getpwuid(os.geteuid()).pw_name, "安装单账号与本机执行账号不一致")
    address(data["address"])
    label(data["project"])
    label(data["stage"])
    label(data["site"], False)
    check(type(data["protected"]) is bool and
          (data["protected"] or data["stage"] not in ("生产", "灰度")), "受保护目标缺少保护标记")
    check(re.fullmatch(r"[0-9a-f]{32}", data["id"]), "任务编号无效")
    for k in ("projectId", "stageId"):
        identifier(data[k])
    if data["site"]:
        identifier(data["siteId"])
    else:
        check(data["siteId"] == "", "未命名现场不允许现场编号")
    check(data["manifest"] == bundle.digest and data["projectId"] == bundle.manifest["projectId"]
          and data["project"] == bundle.manifest["project"], "安装单与项目包不匹配")
    items = {item["name"]: item for item in bundle.items}
    steps = data["steps"]
    check(type(steps) is list and 0 < len(steps) <= 128, "仅支持 1 至 128 个实例")
    roots, units, targets = [], set(), set()
    ordered = []
    plan = [data["manifest"], data["stageId"], data["siteId"]]
    for step in steps:
        parts = validate_step(step)
        item = items.get(step["name"])
        check(item and item["template"] == step["template"], "缺少服务或模板不匹配")
        check(not any(p[:len(parts)] == parts or parts[:len(p)] == p for p in roots),
              "部署目录重复或相互嵌套")
        roots.append(parts)
        unit = step["unit"].removesuffix(".service")
        check(not unit or unit not in units, "不能重复部署同一单元")
        units.add(unit)
        check(step["target"] not in targets, "重复目标")
        targets.add(step["target"])
        ordered.append((list(items).index(step["name"]), step["instanceId"]))
        row = [step["target"], data["address"], step["root"], step["unit"], step["healthUrl"]]
        if step["verifyVersion"]:
            row.append(True)
        plan.append(row)
    check(ordered == sorted(set(ordered)) and len({i for i, _ in ordered}) == len(items),
          "服务依赖顺序不一致、实例重复或服务缺失")
    check(data["plan"] == digest(plan), "目标与项目发布计划不一致")
    for step in steps:
        location(step)
    return items
