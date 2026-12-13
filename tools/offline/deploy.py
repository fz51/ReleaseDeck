"""Run an approved, local, single-host plan through the normal ReleaseDeck runner."""

from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import stat

import runner
from plan import Refused, check, digest, location


@contextmanager
def staged(bundle, service):
    inbox = Path.home() / ".releasedeck-inbox"
    inbox.mkdir(exist_ok=True, mode=0o700)
    meta = inbox.lstat()
    check(stat.S_ISDIR(meta.st_mode) and meta.st_uid == os.geteuid() and not meta.st_mode & 0o077,
          "收件箱须由部署账号独占")
    filename = secrets.token_hex(24) + ".part"
    directory = os.open(inbox, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        src = os.open(filename, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                      mode=0o600, dir_fd=directory)
        try:
            with os.fdopen(src, "wb") as output:
                bundle.copy(service, output)
                output.flush()
                os.fsync(output.fileno())
            yield ".releasedeck-inbox/" + filename
        finally:
            try:
                os.unlink(filename, dir_fd=directory)
            except FileNotFoundError:
                pass  # The runner normally consumes the upload.
    finally:
        os.close(directory)


def healthy(step, status, *, original=False):
    expected = ("version_ok" if step["verifyVersion"] else
                "http_ok" if step["healthUrl"] else
                "systemd_active" if step["unit"] else "files")
    return status["runtime"] == expected or (
        original and step["verifyVersion"] and status.get("versionBound") is False
        and status["runtime"] == "http_ok")


def stamp(status):
    return [status.get(k) for k in (
        "current", "previous", "revision", "sha256", "previousSha256",
        "versionBound", "runtime", "queriedChange")]


class Instance:
    def __init__(self, plan, index, step, item):
        self.step = step
        self.item = item
        self.batch = {"id": plan["id"], "manifest": plan["manifest"], "index": index}
        self.ids = {a: digest([plan["id"], plan["plan"], step["target"], a])[:32]
                    for a in ("deploy", "rollback")}
        self.info = {**step, "state": "not_run", "current": "", "version": item["version"],
                     "artifactSha256": item["sha256"], "compatibility": item["compatibility"],
                     "requestId": self.ids["deploy"], "rollbackRequestId": self.ids["rollback"]}
        if "allowedFrom" in item:
            self.info["allowedFrom"] = list(item["allowedFrom"])
        self.before = None
        self.dispatched = False

    def target(self):
        location(self.step)
        return {k: self.step[k] for k in ("root", "target", "unit", "healthUrl", "verifyVersion")}

    def status(self, *, preflight=False, undo=False):
        request = dict(self.target(), action="status", logFile="",
                       lookupRequestId=self.ids["rollback" if undo else "deploy"])
        if preflight:
            request.update(preflight=True, version=self.item["version"],
                           artifactBytes=self.item["size"], artifactSha256=self.item["sha256"])
        result = runner.run(request)
        if preflight:
            self.info["checks"] = list(result["preflight"]["checks"])
        check(result.get("ok") is True and not result.get("pending") and not result.get("busy"),
              "目录、目标或状态异常，存在未完成操作或无法核对当前文件")
        return result

    def source_error(self, status):
        if "allowedFrom" not in self.item or status["current"] in self.item["allowedFrom"]:
            return None
        if not status["current"]:
            return "尚未安装，请先部署允许的升级起点版本"
        return "当前版本不符合升级起点限制，请核对版本号及大小写"

    def show_status(self, s):
        self.info.update(current=s["current"], previous=s["previous"], revision=s["revision"],
                         currentSha256=s["sha256"], runtime=s["runtime"])

    def inspect(self, mode):
        s = self.status(preflight=mode == "preflight")
        self.show_status(s)
        self.before = s
        event = s.get("queriedChange")
        if mode == "preflight":
            check(event is None, "本安装单已执行，请按原任务核对")
            check(s["preflight"]["ready"], "实例预检失败，请逐项核对检查结果")
            if s["current"]:
                check(healthy(self.step, s, original=True), "无法核实已有版本的健康状态")
                check(re.fullmatch(r"[0-9a-f]{64}", s["sha256"]), "原版本缺少制品摘要")
            unchanged = self.matches(s)
            self.info["state"] = "unchanged" if unchanged else "ready"
            if "allowedFrom" in self.item:
                error = None if unchanged else self.source_error(s)
                self.info["checks"].append({
                    "label": "升级起点", "state": "fail" if error else "ok",
                    "detail": error or ("制品已一致，无需升级" if unchanged else "当前版本允许升级")})
                if error:
                    self.info.update(state="blocked", error=error)
            return
        if event is None:
            self.info["state"] = "absent"
            if self.matches(s):
                # Without an event status only reports the recorded hash. Confirm the
                # actual tree before distinguishing a no-op from an unexecuted step.
                fresh = self.status(preflight=True)
                check(fresh["preflight"]["ready"] and stamp(fresh) == stamp(s),
                      "同版实例缺少本批回执，当前文件或运行状态无法复验")
                self.info["state"] = "unchanged"
            return
        self.verify(event, "deploy")
        check(event["version"] == self.item["version"] and event["sha256"] == self.item["sha256"],
              "发布记录与安装单不符")
        previous = event["from"]
        if s["revision"] == self.ids["rollback"]:
            restored = self.status(undo=True)
            undo = restored["queriedChange"]
            self.verify(undo, "rollback")
            check(event["ok"] and undo["ok"] and undo["version"] == previous
                  and undo["from"] == self.item["version"] and undo["sha256"] == restored["sha256"]
                  and restored["current"] == previous and restored["revision"] == self.ids["rollback"]
                  and healthy(self.step, restored), "回退记录不匹配或旧版未就绪")
            self.info["state"] = "rolled_back"
        elif s["revision"] != self.ids["deploy"]:
            self.info["state"] = "superseded"
        elif not event["ok"]:
            check(s["current"] == previous and event.get("restored") is not False
                  and (not previous or healthy(self.step, s, original=True)),
                  "失败后原版本尚未恢复，请人工核对")
            self.info.update(state="restored" if event.get("restored") else "failed",
                             error=runner.redact(str(event.get("error", "实例执行失败")))[:300])
        else:
            check(self.matches(s) and s["previous"] == previous,
                  "该批次已切换，但制品、版本或运行状态未通过核验")
            self.info["state"] = "changed"
            if mode == "rollback-preview":
                check(previous and re.fullmatch(r"[0-9a-f]{64}", s["previousSha256"]),
                      "首次部署或没有已核验的旧版，禁止整批回退")
                root = location(self.step)
                state = runner.inspect_root(root, self.step["target"])
                dest = root / "releases" / previous
                check(not dest.is_symlink() and dest.is_dir()
                      and runner.revision(state) == s["revision"]
                      and runner.tree_hash(dest) == state["digests"][previous],
                      "旧版文件有变动，禁止回退")

    def verify(self, event, action):
        check(event["batch"] == self.batch and event["action"] == action
              and event["requestId"] == self.ids[action] and type(event["ok"]) is bool
              and event.get("verifyVersion", False) is self.step["verifyVersion"],
              "实例回执不属于该安装单")
        if event["ok"]:
            method = ("http_version" if self.step["verifyVersion"] else
                      "http" if self.step["healthUrl"] else
                      "systemd" if self.step["unit"] else "files")
            check(event["verified"] == method, "回执验证方式与安装单不符")

    def matches(self, s):
        return (s["current"] == self.item["version"] and s["sha256"] == self.item["sha256"]
                and healthy(self.step, s))

    def recheck(self, *, dependency=False, deploying=False):
        # An unchanged dependency lacks this batch's event. Its status record alone
        # cannot establish that its current tree still matches the published files.
        skipped = dependency and self.info["state"] == "unchanged"
        snapshot = self.status(preflight=skipped)
        if deploying:
            # Check the actual instance again after staging. The runner then compares
            # expected and expectedRevision under its lock against this approved stamp.
            error = self.source_error(snapshot)
            if error:
                self.show_status(snapshot)
                self.info.pop("checks", None)  # The preflight checks describe the old version.
                self.info["error"] = error
                raise Refused(error)
        if skipped:
            check(snapshot["preflight"]["ready"], "跳过的依赖实例未通过文件复验")
        check(stamp(snapshot) == stamp(self.before), "预览后的实例状态已变化，停止操作")
        if dependency:
            check((skipped or (self.info["state"] == "changed"
                               and snapshot["revision"] == self.ids["deploy"]))
                  and self.matches(snapshot)
                  and (not self.step["verifyVersion"] or snapshot.get("versionBound") is True),
                  "上游实例的版本、制品或运行状态已变化")

    def submit(self, action, bundle, upstream):
        undo = action == "rollback"
        request = dict(self.target(), action=action, requestId=self.ids[action], batch=self.batch,
                       expected=self.before["current"], expectedRevision=self.before["revision"],
                       version=self.before["previous"] if undo else self.item["version"],
                       file="" if undo else self.item["fileName"], logFile="")
        if undo:
            self.recheck()
            self.dispatched = True
            answer = runner.run(request)
        else:
            with staged(bundle, self.item["name"]) as relative:
                for prior in upstream:
                    try:
                        prior.recheck(dependency=True)
                    except Exception:
                        prior.info.update(state="pending", error="依赖实例发生变化，需重新核实")
                        raise
                self.recheck(deploying=True)
                self.dispatched = True
                answer = runner.run(dict(request, upload=relative, sha256=self.item["sha256"]))
        self.inspect("status")
        if not answer.get("ok"):
            if self.info["state"] not in ("restored", "failed"):
                raise Refused("变更未确认，需按原安装单核对")
            return False
        check(self.info["state"] == ("rolled_back" if undo else "changed")
              and not answer.get("pending"), "未取得本次变更的确定回执")
        return True


def outcome(steps):
    """Query success is distinct from deployment success."""
    states = {step["state"] for step in steps}
    if not states or states & {"pending", "superseded"}:
        return "unverified"
    if "blocked" in states:
        return "blocked"
    if states <= {"changed", "unchanged"}:
        return "deployed" if "changed" in states else "unchanged"
    if "changed" in states:
        return "partial"
    if "rolled_back" in states:
        return "rolled_back"
    if states & {"failed", "restored"}:
        return "failed"
    if "ready" in states:
        return "ready"
    return "not_run"


def dependencies(inst, instances):
    earlier = instances[:inst.batch["index"]]
    needed = set(inst.item["dependsOn"])
    for prior in reversed(earlier):
        if prior.item["name"] in needed:
            needed.update(prior.item["dependsOn"])
    return [p for p in earlier if p.item["name"] in needed]


def run(args, data, bundle, items, result):
    instances = [Instance(data, i, step, items[step["name"]]) for i, step in enumerate(data["steps"])]
    scope = data["stage"] + (" · " + data["site"] if data["site"] else "")
    mode = {"deploy": "preflight", "rollback": "rollback-preview"}.get(args.action, args.action)
    changing = args.action != mode
    result.update(id=data["id"], project=data["project"], scope=scope, protected=data["protected"],
                  user=data["user"], address=data["address"], localHost=os.uname().nodename,
                  manifest=data["manifest"], bundleSha256=bundle.sha256,
                  steps=[i.info for i in instances])
    if changing:
        check(args.confirm == scope, "请确认完整环境和现场名称")
    failed = False
    for inst in instances:
        try:
            inst.inspect(mode)
            if inst.info["state"] in ("superseded", "blocked"):
                failed = True
        except (ValueError, OSError, TypeError, KeyError) as exc:
            failed = True
            inst.info.update(state="pending", error=str(exc) if isinstance(exc, Refused)
                             else "无法核验目标，请检查目录、权限与状态")
    check(not failed, "存在阻断项或后续变更，未提交任何操作")
    if mode == "status":
        return
    undo = mode == "rollback-preview"
    todo = [inst for inst in instances if inst.info["state"] == ("changed" if undo else "ready")]
    if undo:
        check(todo, "没有适合回退的实例")
        todo.reverse()
    home = Path.home().stat()
    review = digest([mode, args.sha256, bundle.sha256, os.getuid(), os.uname().nodename,
                     str(Path.home()), home.st_dev, home.st_ino, [stamp(i.before) for i in instances]])
    result["order"] = [i.step["target"] for i in todo]
    if not changing:
        result["review"] = review
        return
    check(args.review == review, "审核码不符或现场已变化，请重新预检")
    for inst in todo:
        inst.info["state"] = "not_run"
    for inst in todo:
        try:
            if undo:
                # Before each reverse step, revalidate the entire remaining rollback scope.
                for other in instances:
                    other.recheck()
            prior = dependencies(inst, instances)
            if not inst.submit(args.action, bundle, prior):
                raise Refused("实例执行失败，后续实例未执行")
        except Exception as exc:
            if not inst.dispatched:
                inst.info["state"] = "not_run"
                inst.info.setdefault("error", "提交前检查或暂存失败，本实例未执行")
            elif inst.info["state"] not in ("failed", "restored"):
                inst.info.update(state="pending", error="变更未确认，请用 status 核对")
            if isinstance(exc, Refused):
                raise
            raise Refused("执行遇到错误，已停止，请用 status 核对") from exc
