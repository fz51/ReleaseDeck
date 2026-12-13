"""Four-node grid fixture: inert loopback SSH terminals, never command execution.

Usage: python -I test/server_grid_fixture.py EMPTY_HOME node1
The caller owns EMPTY_HOME and closes stdin to stop the listener and sessions.
"""

import asyncio
import json
import os
from pathlib import Path
import secrets
import sys

import asyncssh


def arguments():
    if len(sys.argv) != 3 or sys.argv[2] not in {"node1", "node2", "node3", "node4"}:
        raise SystemExit("expected an empty fixture directory and node1..node4")
    home = Path(os.path.abspath(sys.argv[1]))
    if (home.is_symlink() or not home.is_dir() or home.resolve() != home
            or any(home.iterdir())):
        raise SystemExit("fixture directory must exist, be empty, and have no symlinks")
    return home, sys.argv[2]


HOME, LABEL = arguments()
HOST_KEY = asyncssh.generate_private_key("ssh-ed25519")
PASSWORD = secrets.token_hex(24)
CONNECTIONS = set()
NEXT_CONNECTION = 0
EVENTS = (HOME / "events.jsonl").open("x", encoding="ascii", buffering=1)


def record(kind, connection, **fields):
    # All fields are selected below; never log supplied text or credentials.
    row = {"kind": kind, "label": LABEL, "connection": connection, **fields}
    EVENTS.write(json.dumps(row, ensure_ascii=True, separators=(",", ":")) + "\n")


def dimensions(width, height, pixel_width, pixel_height):
    return {"width": width, "height": height,
            "pixelWidth": pixel_width, "pixelHeight": pixel_height}


class Terminal(asyncssh.SSHServerSession):
    def __init__(self, connection):
        self.connection = connection
        self.channel = None
        self.pty = False
        self.started = False
        self.closed = False

    def connection_made(self, channel):
        self.channel = channel

    def pty_requested(self, term_type, term_size, term_modes):
        if self.pty or term_type != "xterm-256color":
            return False
        self.pty = True
        record("pty", self.connection, **dimensions(*term_size))
        return True

    def shell_requested(self):
        return self.pty and not self.started

    def exec_requested(self, command):
        return False

    def subsystem_requested(self, subsystem):
        return False

    def session_started(self):
        self.started = True
        self.channel.write(f"GRID {LABEL} READY\r\n")

    def terminal_size_changed(self, width, height, pixel_width, pixel_height):
        if self.pty and not self.closed:
            record("resize", self.connection,
                   **dimensions(width, height, pixel_width, pixel_height))

    def data_received(self, data, datatype):
        if not self.started or self.closed or datatype is not None:
            return
        for char in data:
            # Treat letters only as independent fixed test signals, never a line.
            if not ("A" <= char <= "Z" or "a" <= char <= "z"):
                continue
            record("input", self.connection, code=ord(char))
            self.channel.write(f"GRID {LABEL} INPUT {char}\r\n")
            if char == "Q":
                self.closed = True
                self.channel.exit(0)
                break

    def eof_received(self):
        return False

    def connection_lost(self, exc):
        self.closed = True
        record("closed", self.connection, scope="pty")


class Server(asyncssh.SSHServer):
    def connection_made(self, connection):
        global NEXT_CONNECTION
        NEXT_CONNECTION += 1
        self.number = NEXT_CONNECTION
        self.connection = connection
        CONNECTIONS.add(connection)
        record("connect", self.number)

    def password_auth_supported(self):
        return True

    def public_key_auth_supported(self):
        return False

    def kbdint_auth_supported(self):
        return False

    def validate_password(self, username, password):
        accepted = username == "test" and secrets.compare_digest(password, PASSWORD)
        record("auth", self.number, accepted=accepted)
        return accepted

    def session_requested(self):
        return Terminal(self.number)

    def connection_lost(self, exc):
        CONNECTIONS.discard(self.connection)
        record("closed", self.number, scope="connection")


async def main():
    try:
        async with asyncssh.create_server(
                Server, "127.0.0.1", 0, server_host_keys=[HOST_KEY],
                config=None, line_editor=False) as listener:
            print(json.dumps({
                "port": listener.get_port(), "password": PASSWORD,
                "fingerprint": "ssh-ed25519 " + HOST_KEY.get_fingerprint("md5"),
            }), flush=True)
            # Ignore stdin contents; only EOF ends this fixture.
            await asyncio.to_thread(sys.stdin.buffer.read)
    finally:
        pending = list(CONNECTIONS)
        for connection in pending:
            connection.close()
        if pending:
            await asyncio.gather(*(connection.wait_closed() for connection in pending),
                                 return_exceptions=True)
        EVENTS.close()


if __name__ == "__main__":
    asyncio.run(main())
