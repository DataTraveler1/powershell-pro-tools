"""One isolated SSH endpoint per disposable Actions job. No shell, PTY or port forwarding."""
import asyncio
import json
import os
import pathlib
import sys

if (os.name != "nt" or os.environ.get("GITHUB_ACTIONS") != "true"
        or os.environ.get("GITHUB_REPOSITORY") != "DataTraveler1/powershell-pro-tools"):
    raise SystemExit("Fork Windows jobs only")
root = pathlib.Path(os.environ["RUNNER_TEMP"]) / "ps-ssh"
sys.path.insert(0, str(root / "lib"))
import asyncssh

addr = "127.0.0.1"
client = asyncssh.read_public_key(root / "client.pub")


class Server(asyncssh.SSHServer):
    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        return username == "ppt" and key == client


async def powershell(channel):
    peer, source = channel.get_extra_info("peername")
    local, port = channel.get_extra_info("sockname")
    if (peer != addr or local != addr or channel.subsystem != "powershell"
            or channel.command or channel.get_extra_info("username") != "ppt"):
        channel.exit(1)
        return
    pipe = asyncio.subprocess.PIPE
    # Use the standard PowerShell SSH server mode, preserving the SSH byte streams.
    shell = await asyncio.create_subprocess_exec(
        sys.argv[1], "-NoLogo", "-NoProfile", "-sshs",
        stdin=pipe, stdout=pipe, stderr=pipe, cwd=root)
    try:
        record = dict(address=local, port=port, peer=peer, peerPort=source,
                      subsystem=channel.subsystem, pid=shell.pid,
                      client=channel.get_extra_info("client_version"))
        (root / f"connection{shell.pid}.json").write_text(json.dumps(record), encoding="utf-8")
        await channel.redirect(stdin=shell.stdin, stdout=shell.stdout, stderr=shell.stderr)
        channel.exit(await shell.wait())
    finally:
        if shell.returncode is None:
            shell.kill()
            await shell.wait()
        shell.stdin.close()


async def main():
    host = asyncssh.generate_private_key("ssh-ed25519")
    async with await asyncssh.listen(
        addr, 0, server_factory=Server, server_host_keys=[host],
        process_factory=powershell, encoding=None, allow_pty=False,
        password_auth=False, kbdint_auth=False, config=None
    ) as server:
        port = server.get_port()
        key = host.export_public_key().decode("ascii")
        (root / "known_hosts").write_text(f"[{addr}]:{port} {key}", encoding="ascii")
        ready = dict(address=addr, port=port, pid=os.getpid(), server=asyncssh.__version__)
        (root / "ready.tmp").write_text(json.dumps(ready), encoding="utf-8")
        (root / "ready.tmp").replace(root / "ready.json")
        await server.wait_closed()


asyncio.run(main())
