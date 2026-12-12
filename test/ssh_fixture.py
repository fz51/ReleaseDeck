"""仅供传输层和工作台的本机回环测试使用，依赖可选的 asyncssh 和 bcrypt。"""

import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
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
    if len(sys.argv) == 2:
        return (request.get("root") == "~/服务 'demo'" and request.get("target") == "订单/测试/api"
                and not request.get("healthUrl") and not request.get("logFile"))
    for name, stage, port in (("dev", "开发", int(sys.argv[2])), ("test", "测试", int(sys.argv[3]))):
        identity = json.dumps(["发布验收", stage, "website"], ensure_ascii=False, separators=(",", ":"))
        if request.get("root") == "~/releasedeck-trial/" + name:
            return (request.get("target") == hashlib.sha256(identity.encode()).hexdigest()
                    and request.get("healthUrl") == f"http://127.0.0.1:{port}/health"
                    and request.get("logFile") == str(HOME / (name + ".log")))
    return False


async def run_fixture(process):
    # 只执行当前项目已知的 runner，不提供任意 shell，也不读取用户的实际 SSH 配置。
    command = shlex.split(process.command or "")
    line = await process.stdin.readline()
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
    if request.get("requestId") == "5" * 32 and not json.loads(output).get("replayed"):
        # 远端已执行并写入结果，仅丢弃首次响应；再次连接可核对同一条记录。
        process.channel.get_connection().abort()
        return
    process.stdout.write(output.decode())
    process.stderr.write(errors.decode())
    process.exit(child.returncode)


async def main():
    async with asyncssh.create_server(
        TestServer, "127.0.0.1", 0, server_host_keys=[HOST_KEY], config=None,
        process_factory=run_fixture,
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=os.fsencode(HOME)),
    ) as server:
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
