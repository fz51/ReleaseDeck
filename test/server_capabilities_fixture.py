"""SSH capability policies isolated to loopback. No command execution."""
import asyncio
import json
import os
from pathlib import Path
import secrets
import sys

import asyncssh

HOME = Path(sys.argv[1]).resolve()
MODE = sys.argv[2]
HOST_KEY = asyncssh.generate_private_key('ssh-ed25519')
PASSWORD = secrets.token_hex(20)


def record(event):
    with (HOME / 'events').open('a', encoding='ascii') as out:
        print(event, file=out)


class Pending(asyncssh.SSHServerSession):
    def subsystem_requested(self, subsystem):
        record('pending')
        return False

    def shell_requested(self):
        record('shell')
        return False


class Server(asyncssh.SSHServer):
    def session_requested(self):
        return Pending() if MODE == 'pending' else False

    def connection_made(self, conn):
        record('connect')

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        record('password')
        return username == 'test' and password == PASSWORD


async def shell(process):
    record('shell')
    if MODE == 'forced':
        process.exit(1)
        return
    while line := await process.stdin.readline():
        if line.strip() == 'exit':
            break
        process.stdout.write('fixture received\n')
    process.exit(0)


async def utf8_tail(process):
    """Only fixed test signals are accepted. Never spawn an actual shell."""
    if (process.term_type != 'xterm-256color' or process.command is not None
            or process.subsystem is not None):
        process.exit(1)
        return
    record('shell')
    process.stdout.write(b'BEGIN\r\n')
    if await process.stdin.readline() != b'fixture-ready\n':
        process.exit(1)
        return
    text = '跨包中文\r\n'.encode('utf-8')
    process.stdout.write(b'split:' + text[:1])
    # The client must see the prefix before we send the rest of the first
    # character. This forces a real packet boundary without timing sleeps.
    if await process.stdin.readline() != b'fixture-next\n':
        process.exit(1)
        return
    record('split')
    process.stdout.write(text[1:])
    process.stdout.write('最后一行\r\n'.encode('utf-8'))
    process.exit(0)


class ProcFixture(asyncssh.SFTPServer):
    """Map only synthetic chroot samples; procfs reports zero length."""

    @staticmethod
    def attrs(result):
        attrs = asyncssh.SFTPAttrs.from_local(result)
        attrs.size = 0
        return attrs

    def stat(self, path):
        return self.attrs(super().stat(path))

    def lstat(self, path):
        return self.attrs(super().lstat(path))

    def fstat(self, file_obj):
        return self.attrs(super().fstat(file_obj))

    def open(self, path, pflags, attrs):
        if path not in (b'/proc/loadavg', b'/proc/uptime',
                        b'/proc/meminfo', b'/proc/stat') or pflags != 1:
            record('unexpected-open')
            raise asyncssh.SFTPPermissionDenied('unexpected open')
        record('read ' + path.decode('ascii'))
        return super().open(path, pflags, attrs)


class LogFixture(asyncssh.SFTPServer):
    """Count reads of one synthetic log. Never record client-supplied text."""

    def map_path(self, path):
        if path not in (b'/orders.log', b'', b'.', b'/'):
            record('unexpected-path')
            raise asyncssh.SFTPPermissionDenied('unexpected path')
        record('log-path')
        return super().map_path(path)

    def open(self, path, pflags, attrs):
        if path != b'/orders.log' or pflags != asyncssh.FXF_READ:
            record('unexpected-open')
            raise asyncssh.SFTPPermissionDenied('read-only log')
        record('log-open')
        return super().open(path, pflags, attrs)

    def read(self, file_obj, offset, size):
        record(f'log-read {offset}')
        return super().read(file_obj, offset, size)


class PreviewFixture(asyncssh.SFTPServer):
    """Simulate a file whose contents extend past its reported length."""

    def open(self, path, pflags, attrs):
        handle = super().open(path, pflags, attrs)
        if path == b'/understated.txt':
            self.understated = handle
        return handle

    def read(self, file_obj, offset, size):
        if (file_obj is getattr(self, 'understated', None)
                and offset == 65536 and size > 0):
            record('extra-byte')
            return b'x'
        return super().read(file_obj, offset, size)


class DraftFixture(asyncssh.SFTPServer):
    """Synthetic failures after the client's last destination check."""

    def rename(self, oldpath, newpath):
        if newpath not in (b'/repo/raced.draft', b'/repo/lost.draft',
                           b'/repo/changed.draft'):
            return super().rename(oldpath, newpath)
        target = HOME / 'repo' / newpath.rsplit(b'/', 1)[1].decode('ascii')
        if target.parent.resolve() != HOME / 'repo':
            raise asyncssh.SFTPPermissionDenied('fixture directory changed')
        record('rename')
        if newpath == b'/repo/raced.draft':
            with target.open('xb') as out:
                out.write(b'another operator')
        super().rename(oldpath, newpath)
        if newpath == b'/repo/lost.draft':
            # A real successful server-side operation without an SSH reply.
            self.connection.abort()
        elif newpath == b'/repo/changed.draft':
            before = target.stat()
            with target.open('r+b') as handle:
                handle.write(b'X')
            os.utime(target, ns=(before.st_atime_ns, before.st_mtime_ns))


def sftp(channel):
    record('sftp')
    server = ProcFixture if MODE == 'overview' else asyncssh.SFTPServer
    if MODE == 'log-levels':
        server = LogFixture
    if MODE == 'draft-faults':
        server = DraftFixture
    if MODE == 'preview-limit':
        server = PreviewFixture
    return server(channel, chroot=os.fsencode(HOME))


async def main():
    (HOME / 'test.log').write_bytes(b'only fixture\n')
    terminal = shell if MODE in ('terminal', 'both', 'forced') else None
    files = sftp if MODE in ('files', 'both', 'forced', 'overview', 'preview-limit', 'draft-faults', 'log-levels') else None
    options = {}
    if MODE == 'utf8-tail':
        terminal, files = utf8_tail, sftp
        options['encoding'] = None
    async with asyncssh.create_server(
            Server, '127.0.0.1', 0, config=None, server_host_keys=[HOST_KEY],
            line_editor=False, process_factory=terminal, sftp_factory=files,
            **options) as server:
        print(json.dumps({'port': server.get_port(), 'password': PASSWORD,
            'fingerprint': 'ssh-ed25519 ' + HOST_KEY.get_fingerprint('md5')}), flush=True)
        await asyncio.to_thread(sys.stdin.readline)


if __name__ == '__main__':
    asyncio.run(main())
