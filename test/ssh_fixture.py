"""仅供传输层和工作台的本机回环测试使用，依赖可选的 asyncssh 和 bcrypt。"""

import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import sys
import zlib

import asyncssh


# 使用测试专用临时目录。服务器仅绑定 IPv4 回环，密钥和口令均为本次进程生成。
HOME = Path(sys.argv[1]).resolve()
RUNNER = (Path(__file__).resolve().parents[1] / "assets/runner.py").read_bytes()
HOST_KEY = asyncssh.generate_private_key("ssh-ed25519")
USER_KEY = asyncssh.generate_private_key("ssh-ed25519")
PASSWORD = secrets.token_hex(24)
PROJECT_NODE = len(sys.argv) == 5 and sys.argv[2] == "--project" and sys.argv[3] in ("api", "web", "gateway", "worker")
NEW_SITE = len(sys.argv) == 5 and sys.argv[2] == "--new-site"
NEW_TARGET = None


def new_site_target(ssh_port):
    # 仅接收启动时新建的部署范围 ID 与 HTTP 端口。根据实际绑定的 SSH 端口
    # 和固定项目、实例、目录独立计算唯一允许的目标，不从请求读取这些输入。
    if not re.fullmatch(r"[0-9a-f]{32}", sys.argv[3]) or not 1 <= int(sys.argv[4]) <= 65535:
        raise ValueError("新现场测试参数无效")

    def digest(parts):
        body = json.dumps(parts, ensure_ascii=False, separators=(",", ":"))
        return hashlib.sha256(body.encode()).hexdigest()

    instance = digest(["instance", "website", "127.0.0.1", str(ssh_port), "release",
                       "~/releasedeck-trial/fresh"])
    return digest(["现场绑定验收", "测试", "website", "scope", sys.argv[3], "instance", instance])


class TestServer(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        # 用计数标记验证用户拒绝主机指纹时，认证请求没有到达服务器。
        with (HOME / "auth").open("a") as out:
            out.write("password\n")
        return username == "release" and password == PASSWORD

    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        return username == "release" and key == USER_KEY.convert_to_public()


def allowed_target(request):
    # 只允许当前测试预先分配的目标、回环端口和临时日志，不开放任意 URL 或文件。
    if request.get("unit"):
        return False
    if NEW_SITE:
        return (NEW_TARGET is not None and request.get("target") == NEW_TARGET
                and request.get("action") in ("status", "deploy", "rollback")
                and request.get("root") == "~/releasedeck-trial/fresh"
                and request.get("healthUrl") == f"http://127.0.0.1:{int(sys.argv[4])}/health"
                and request.get("verifyVersion") is True
                and request.get("unit") == "" and request.get("logFile") == "")
    if "verifyVersion" in request and (not PROJECT_NODE or type(request["verifyVersion"]) is not bool):
        return False
    if len(sys.argv) == 2:
        return (request.get("root") == "~/服务 'demo'" and request.get("target") == "订单/测试/api"
                and not request.get("healthUrl") and not request.get("logFile"))
    if PROJECT_NODE:
        # 项目验收每台 SSH 只接受自己的一个服务、一个目录和一个 HTTP 端口。
        name = sys.argv[3]
        sites = [(name, "批次验收", "测试", name, int(sys.argv[4]))]
    elif len(sys.argv) == 4:
        sites = [("dev", "发布验收", "开发", "website", int(sys.argv[2])),
                 ("test", "发布验收", "测试", "website", int(sys.argv[3]))]
    else:
        return False
    for name, project, stage, service, port in sites:
        identity = json.dumps([project, stage, service], ensure_ascii=False, separators=(",", ":"))
        if request.get("root") == "~/releasedeck-trial/" + name:
            # 迁移清单不带日志路径。仅允许项目的非日志动作显式传空，不能读取其他文件。
            no_log = (PROJECT_NODE and request.get("action") in ("status", "deploy", "rollback")
                      and request.get("logFile") == "")
            return (request.get("target") == hashlib.sha256(identity.encode()).hexdigest()
                    and request.get("healthUrl") == f"http://127.0.0.1:{port}/health"
                    and (no_log or request.get("logFile") == str(HOME / (name + ".log"))))
    return False


async def run_fixture(process):
    # 只执行当前项目已知的 runner，不提供任意 shell，也不读取用户的实际 SSH 配置。
    command = shlex.split(process.command or "")
    line = await process.stdin.readline()
    # 最终核验未通过，客户端会关闭命令通道。拒绝空请求，保留 SFTP 通道用于清理。
    if not line:
        process.exit(1)
        return
    request = json.loads(line)
    prefix = "import base64,zlib;exec(zlib.decompress(base64.b64decode('"
    suffix = "')))"
    allowed = (
        len(command) == 4 and command[:3] == ["python3", "-I", "-c"]
        and command[3].startswith(prefix) and command[3].endswith(suffix)
        and zlib.decompress(base64.b64decode(command[3][len(prefix):-len(suffix)])) == RUNNER
        and allowed_target(request)
    )
    if not allowed:
        process.exit(1)
        return
    if request.get("requestId") == "0" * 32:
        process.channel.get_connection().abort()
        return
    child = await asyncio.create_subprocess_exec(
        sys.executable, *command[1:], cwd=HOME, env={"HOME": str(HOME)},
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    output, errors = await child.communicate(line.encode())
    lost = request.get("requestId") == "5" * 32
    if PROJECT_NODE and sys.argv[3] == "web" and request.get("batch") and (
            request.get("action") == "deploy" and request.get("version") == "v2"):
        # 只在第二台确已恢复 v1 并持久化相应失败记录后制造断线，不能掩盖其他错误。
        result = json.loads(output)
        history = result.get("history", [])
        lost = (result.get("current") == "v1" and not result.get("pending") and history
                and history[0].get("requestId") == request["requestId"] and history[0].get("restored"))
    if lost and not json.loads(output).get("replayed"):
        # 远端已执行并写入结果，仅丢弃首次响应；再次连接可核对同一条记录。
        process.channel.get_connection().abort()
        return
    process.stdout.write(output.decode())
    process.stderr.write(errors.decode())
    process.exit(child.returncode)


class CloseBeforeChannel(TestServer):
    def connection_made(self, connection):
        self.connection = connection

    def session_requested(self):
        (HOME / 'channel-attempted').touch()
        self.connection.abort()
        return False


async def main():
    global NEW_TARGET
    cut = (HOME / 'drop-on-channel').is_file()
    async with asyncssh.create_server(
        CloseBeforeChannel if cut else TestServer, "127.0.0.1", 0, server_host_keys=[HOST_KEY], config=None,
        process_factory=None if cut else run_fixture,
        sftp_factory=None if cut else lambda channel: asyncssh.SFTPServer(channel, chroot=os.fsencode(HOME)),
    ) as server:
        if NEW_SITE:
            NEW_TARGET = new_site_target(server.get_port())
        print(json.dumps({
            "port": server.get_port(),
            "fingerprint": "ssh-ed25519 " + HOST_KEY.get_fingerprint("md5"),
            "password": PASSWORD,
            "privateKey": USER_KEY.export_private_key("openssh").decode(),
            "lockedKey": USER_KEY.export_private_key("openssh", passphrase=PASSWORD,
                                                      cipher_name="aes256-ctr").decode(),
        }), flush=True)
        # Dart 关闭标准输入即退出，父进程异常时同样会释放监听端口。
        await asyncio.to_thread(sys.stdin.readline)


if __name__ == "__main__":
    asyncio.run(main())
