"""Loopback-only SFTP v3 permission fixture; never runs a shell or path write."""
import asyncio
import json
import os
from pathlib import Path
import secrets
import sys

import asyncssh

candidate = Path(sys.argv[1])
try:
    if (not candidate.is_absolute() or candidate.is_symlink()
            or not candidate.is_dir() or any(candidate.iterdir())):
        raise SystemExit("fixture requires an empty ordinary directory")
except OSError:
    raise SystemExit("fixture directory unavailable") from None
HOME = candidate.resolve()
KEY = asyncssh.generate_private_key("ssh-ed25519")
PASSWORD = secrets.token_hex(20)
ATTEMPTS = {}


def record(event):
    with (HOME / "events").open("a", encoding="utf-8") as output:
        print(event, file=output)


def seed(relative, mode=0o644, content=b"public sample"):
    path = HOME / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    os.utime(path, (1700000000, 1700000000))
    path.chmod(mode)


async def wait_for_test(marker):
    # Synchronize revocation with the test process even on a busy runner.
    for _ in range(1000):
        if (HOME / marker).exists():
            return
        await asyncio.sleep(0.01)
    raise asyncssh.SFTPPermissionDenied("test gate did not open")


class Server(asyncssh.SSHServer):
    def connection_made(self, conn):
        record("connect")

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        record("password")
        return username == "test" and secrets.compare_digest(password, PASSWORD)


class Permissions(asyncssh.SFTPServer):
    def __init__(self, channel):
        super().__init__(channel, chroot=os.fsencode(HOME))
        self.paused = set()
        self.postcheck = set()
        self.reject_root_once = False

    @staticmethod
    def name(file_obj):
        path = Path(os.fsdecode(file_obj.name)).absolute()
        return "/" + path.relative_to(HOME).as_posix()

    def open(self, path, pflags, attrs):
        if pflags != asyncssh.FXF_READ:
            record("unexpected-write-open")
            raise asyncssh.SFTPPermissionDenied("fixture forbids data writes")
        real = Path(os.fsdecode(self.map_path(path))).resolve()
        if HOME not in real.parents:
            record("unexpected-escape-open")
            raise asyncssh.SFTPPermissionDenied("outside fixture")
        record("open-read " + path.decode("utf-8"))
        file_obj = super().open(path, pflags, attrs)
        if path == b"/mode-race.txt":
            os.fchmod(file_obj.fileno(), 0o600)
        return file_obj

    async def fstat(self, file_obj):
        name = self.name(file_obj)
        if name in self.postcheck:
            self.postcheck.remove(name)
            record("postcheck-denied " + name)
            raise asyncssh.SFTPPermissionDenied("PRIVATE postcheck diagnostics")
        if name == "/revoke.txt" and name not in self.paused:
            self.paused.add(name)
            record("pause-before-write " + name)
            await wait_for_test(".release-fstat")
        attrs = asyncssh.SFTPAttrs.from_local(super().fstat(file_obj))
        if name == "/uid-race.txt":
            attrs.uid += 1
        if name == "/gid-race.txt":
            attrs.gid += 1
        return attrs

    async def scandir(self, path):
        if path in (b"/", b".") and self.reject_root_once:
            self.reject_root_once = False
            record("refresh-denied")
            raise asyncssh.SFTPPermissionDenied("fixture refresh denied")
        async for entry in super().scandir(path):
            if entry.filename == b"missing-attrs.txt":
                # Keep the optional v3 display string independent of omitted IDs.
                entry.longname = entry.filename
                entry.attrs.uid = None
                entry.attrs.gid = None
                entry.attrs.owner = None
                entry.attrs.group = None
            yield entry

    async def fsetstat(self, file_obj, attrs):
        name = self.name(file_obj)
        if attrs.permissions is None or any(
                value is not None for value in
                (attrs.size, attrs.uid, attrs.gid, attrs.atime, attrs.mtime)):
            record("unexpected-fsetstat-attributes")
            raise asyncssh.SFTPPermissionDenied("only permissions allowed")
        if attrs.permissions & 0o7000:
            record("unexpected-special-bits")
            raise asyncssh.SFTPPermissionDenied("special bits forbidden")
        count = ATTEMPTS.get(name, 0) + 1
        ATTEMPTS[name] = count
        record(f"fsetstat {name} {attrs.permissions & 0o777:04o}")
        if name == "/during-write.txt":
            await wait_for_test(".release-fsetstat")
        if name == "/deny.txt" and count == 1:
            self.reject_root_once = True
            raise asyncssh.SFTPPermissionDenied("PRIVATE remote permission detail")
        if name == "/ignore.txt" and count == 1:
            self.reject_root_once = True
            return None
        result = super().fsetstat(file_obj, attrs)
        if name == "/postcheck.txt" and count == 1:
            self.reject_root_once = True
            self.postcheck.add(name)
        if name == "/lost.txt" and count == 1:
            self.connection.abort()
        return result

    def setstat(self, path, attrs):
        record("unexpected-path-setstat")
        raise asyncssh.SFTPPermissionDenied("path writes forbidden")

    def lsetstat(self, path, attrs):
        record("unexpected-path-lsetstat")
        raise asyncssh.SFTPPermissionDenied("path writes forbidden")

    def write(self, file_obj, offset, data):
        record("unexpected-data-write")
        raise asyncssh.SFTPPermissionDenied("data writes forbidden")

    def read(self, file_obj, offset, size):
        record("unexpected-data-read")
        raise asyncssh.SFTPPermissionDenied("permission checks need no content")

    def rename(self, oldpath, newpath):
        record("unexpected-rename")
        raise asyncssh.SFTPPermissionDenied("renames forbidden by fixture")

    def mkdir(self, path, attrs):
        record("unexpected-mkdir")
        raise asyncssh.SFTPPermissionDenied("mkdir forbidden by fixture")

    def remove(self, path):
        record("unexpected-remove")
        raise asyncssh.SFTPPermissionDenied("remove forbidden by fixture")

    def rmdir(self, path):
        record("unexpected-rmdir")
        raise asyncssh.SFTPPermissionDenied("rmdir forbidden by fixture")


def sftp(channel):
    record("sftp")
    return Permissions(channel)


async def main():
    HOME.chmod(0o700)
    for name in ("report.txt", "deny.txt", "ignore.txt", "postcheck.txt",
                 "revoke.txt", "during-write.txt", "uid-race.txt",
                 "gid-race.txt", "mode-race.txt", "size-race.txt",
                 "mtime-race.txt", "missing-attrs.txt", "id_rsa",
                 ".hidden.txt", ".env", "etc/report.txt", "other/child.txt",
                 "swap/child.txt", "victim.txt"):
        seed(name)
    seed("public-exec.txt", 0o755)
    seed("group-rwx.txt", 0o677)
    seed("empty.txt", content=b"")
    seed("setuid.txt", 0o4644)
    seed("owner-unreadable.txt", 0o244)
    seed("lost.txt", 0o666)
    if len(sys.argv) > 2 and sys.argv[2] == "page":
        seed("east/ops.txt", 0o664)
        seed("east/readme.txt", 0o644)
    (HOME / "directory").mkdir()
    (HOME / "alias.txt").symlink_to("report.txt")
    (HOME / "linked-dir").symlink_to("other", target_is_directory=True)
    async with asyncssh.create_server(
            Server, "127.0.0.1", 0, config=None, server_host_keys=[KEY],
            line_editor=False, sftp_version=3, sftp_factory=sftp) as server:
        print(json.dumps({
            "port": server.get_port(),
            "password": PASSWORD,
            "fingerprint": "ssh-ed25519 " + KEY.get_fingerprint("md5"),
        }), flush=True)
        await asyncio.to_thread(sys.stdin.readline)


if __name__ == "__main__":
    asyncio.run(main())
