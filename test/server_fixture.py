"""Isolated loopback-only SSH/SFTP fixture. Never executes submitted shell text."""
import asyncio
import json
import os
from pathlib import Path
import secrets
import sys

import asyncssh

HOME = Path(sys.argv[1]).resolve()
HOST_KEY = asyncssh.generate_private_key('ssh-ed25519')
USER_KEY = asyncssh.generate_private_key('ssh-ed25519')
PASSWORD = secrets.token_hex(20)


class Server(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def public_key_auth_supported(self):
        return True

    def validate_password(self, username, password):
        with (HOME / 'auth').open('a') as out:
            out.write('password\n')
        return username == 'test' and password == PASSWORD

    def validate_public_key(self, username, key):
        return username == 'test' and key == USER_KEY.convert_to_public()


class WritableSftp(asyncssh.SFTPServer):
    reject_entry_stat = False

    def mkdir(self, path, attrs):
        if path == b'/denied-entry':
            raise asyncssh.SFTPPermissionDenied('fixture policy')
        result = super().mkdir(path, attrs)
        if path == b'/entry-stat-denied':
            self.reject_entry_stat = True
        if path == b'/lost-entry-dir':
            self.connection.abort()
        return result

    def lstat(self, path):
        if path == b'/entry-stat-denied' and self.reject_entry_stat:
            self.reject_entry_stat = False
            raise asyncssh.SFTPPermissionDenied('fixture post-check')
        return super().lstat(path)

    def rename(self, oldpath, newpath):
        if newpath == b'/raced-entry.bin':
            (HOME / 'raced-entry.bin').write_bytes(b'other-writer')
        if newpath == b'/raced-entry-dir':
            (HOME / 'raced-entry-dir').mkdir()
            (HOME / 'raced-entry-dir' / 'sentinel').write_text('keep')
        result = super().rename(oldpath, newpath)
        if newpath in (b'/lost-response.bin', b'/entry-lost.bin'):
            # 只丢弃当前隔离测试连接的最后响应，文件已原子切换。
            self.connection.abort()
        return result


class ReadOnlySftp(asyncssh.SFTPServer):
    def rename(self, oldpath, newpath):
        raise asyncssh.SFTPPermissionDenied('read-only fixture')
    def open(self, path, pflags, attrs):
        if pflags != asyncssh.FXF_READ:
            raise asyncssh.SFTPPermissionDenied('read-only fixture')
        return super().open(path, pflags, attrs)

    def remove(self, path):
        raise asyncssh.SFTPPermissionDenied('read-only fixture')

    def mkdir(self, path, attrs):
        raise asyncssh.SFTPPermissionDenied('read-only fixture')


async def shell(process):
    if process.command is not None:
        process.exit(126)
        return
    process.stdout.write('connected ' + str(process.get_terminal_type()) + '\r\n$ ')
    line = ''
    directory = '/'
    while True:
        try:
            char = await process.stdin.read(1)
        except asyncssh.TerminalSizeChanged:
            w, h, _, _ = process.get_terminal_size()
            process.stdout.write(f'resized {w}x{h}\r\n')
            continue
        if not char:
            break
        if char == '\x03':
            line = ''
            process.stdout.write('^C\r\n$ ')
        elif char in '\r\n':
            if line == 'ls':
                # 固定测试目录，只输出临时夹具文件名，永不运行系统命令。
                for path in sorted(HOME.iterdir()):
                    kind = 'link' if path.is_symlink() else 'dir' if path.is_dir() else 'file'
                    process.stdout.write(f'{kind:6s} {path.name}\r\n')
            elif line == 'pwd':
                process.stdout.write(directory + '\r\n')
            elif line == 'cd sub':
                directory = '/sub'
            elif line.startswith('echo '):
                process.stdout.write(line[5:] + '\r\n')
            elif line == 'exit':
                break
            else:
                process.stdout.write('fixture command rejected\r\n')
            line = ''
            process.stdout.write('$ ')
        else:
            line += char
    process.exit(0)


async def main():
    (HOME / 'sub').mkdir()
    (HOME / 'linked-dir').symlink_to('sub', target_is_directory=True)
    (HOME / 'existing.bin').write_bytes(b'existing-target')
    (HOME / 'app.log').write_text('first-marker\n' + 'x' * 70000 + '\nlast-line-only\n')
    (HOME / 'link.log').symlink_to('app.log')
    async with asyncssh.create_server(Server, '127.0.0.1', 0,
            server_host_keys=[HOST_KEY], config=None, line_editor=False,
            process_factory=shell,
            sftp_factory=lambda channel: (WritableSftp if len(sys.argv) > 2 and sys.argv[2] == 'files' else ReadOnlySftp)(channel, chroot=os.fsencode(HOME))) as server:
        print(json.dumps({'port': server.get_port(), 'password': PASSWORD,
            'fingerprint': 'ssh-ed25519 ' + HOST_KEY.get_fingerprint('md5'),
            'privateKey': USER_KEY.export_private_key('openssh').decode()}), flush=True)
        await asyncio.to_thread(sys.stdin.readline)


if __name__ == '__main__':
    asyncio.run(main())
