#!/usr/bin/env python3
"""Check Caddy, TLS and the release relay on loopback with an empty store.

Needs openssl, caddy and python3-websockets. No system trust changes.
"""
import argparse
import asyncio
import base64
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess as sp
from tempfile import TemporaryDirectory
import time

import websockets


async def exercise(port, context, key):
    async def request(value):
        async with websockets.connect(f"wss://127.0.0.1:{port}/sync", ssl=context,
                                      open_timeout=5, close_timeout=1) as socket:
            await socket.send(json.dumps(value))
            return json.loads(await asyncio.wait_for(socket.recv(), 6))

    assert await request({"type": "health", "version": 1}) == {"ready": True}
    auth = dict(type="directory", version=2, username="fixture", token=secrets.token_urlsafe(32))
    registration = dict(auth, op="activate", key=key, public=secrets.token_urlsafe(32))
    assert await request(registration) == {"ok": True, "result": {"username": "fixture"}}
    assert (await request(dict(registration, username="other")))["ok"] is False
    result = await request(dict(auth, op="list"))
    assert result["ok"] and result["result"]["projects"] == []
    assert result["result"]["deviceAccess"] == result["result"]["projectAccess"] == 1
    print("ok  TLS, HTTPS, WebSocket upgrade, private test account and single-use registration")

    def encoded(data):
        return base64.urlsafe_b64encode(data).decode().rstrip("=")

    room, ticket = secrets.token_hex(32), secrets.token_urlsafe(32)
    project = await request(dict(auth, op="create", room=room, ticket=ticket,
                                 first=encoded(b"\x01" + secrets.token_bytes(128)),
                                 sealed=secrets.token_urlsafe(80), name="Synthetic TLS test"))
    assert project["ok"]

    async def transfer(base="", body=None):
        msg = dict(type="git-v1", room=room, member=dict(username="fixture", ticket=ticket),
                   base=base, upload=body is not None)
        async with websockets.connect(f"wss://127.0.0.1:{port}/sync", ssl=context,
                                      open_timeout=10, close_timeout=2, max_size=32 * 1024**2,
                                      compression=None) as conn:
            await conn.send(json.dumps(msg))
            reply = await asyncio.wait_for(conn.recv(), 12)
            if body is not None:
                assert json.loads(reply) == {"ready": True}
                await conn.send(body)
                reply = await asyncio.wait_for(conn.recv(), 35)
            await asyncio.wait_for(conn.wait_closed(), 5)
            assert conn.close_code == 1000, conn.close_code
            return reply if isinstance(reply, bytes) else json.loads(reply)

    # Opaque records through the actual proxy. Paired clients test the contents.
    assert await transfer() == {"current": True}
    packet = b"\x02" + secrets.token_bytes(24 * 1024**2 + 72)
    tag = encoded(packet[1:33])
    receipt = await transfer(body=packet)
    assert receipt == {"ok": True, "tag": tag}
    assert await transfer(body=packet) == receipt
    assert await transfer() == packet
    assert await transfer(tag) == {"current": True}
    extra = b"\x02" + secrets.token_bytes(220)
    assert await transfer(body=extra) == {"conflict": True, "head": tag}
    assert await transfer(tag, extra) == {"ok": True, "tag": encoded(extra[1:33])}
    assert await transfer(tag) == extra
    print("ok  24 MiB Git transfer over TLS, clean close, duplicate receipt, conflicting and next commits")


def run(folder, relay, caddy):
    db = folder / "test.sqlite"
    with sp.Popen([relay, "relay", "--store", db, "--port", "0"], stdout=sp.PIPE, text=True) as server:
        try:
            address = server.stdout.readline().strip().split("ws://")[-1].split("/")[0]
            assert address.startswith("127.0.0.1:")
            key = sp.check_output([relay, "issue-activation", "--valid-hours", "1",
                                   "--store", db], text=True).strip()
            with socket.socket() as available:
                available.bind(("127.0.0.1", 0))
                port = available.getsockname()[1]
            cert, secret = folder / "local.crt", folder / "local.key"
            sp.run(["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "1",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                    "-keyout", secret, "-out", cert], stderr=sp.DEVNULL, check=True)
            template = Path("deploy/Caddyfile").read_text()
            config = folder / "Caddyfile"
            local = (f"{{\n admin off\n auto_https off\n}}\nhttps://127.0.0.1:{port} {{\n"
                     f"    bind 127.0.0.1\n    tls \"{cert}\" \"{secret}\"")
            assert template.count("coset.petitnau.com {") == template.count("127.0.0.1:7654") == 1
            config.write_text(template.replace("coset.petitnau.com {", local).replace("127.0.0.1:7654", address)
                              .replace("/usr/local/share/coset/site", '"' + str(Path("site").absolute()) + '"'))
            env = dict(os.environ, HOME=str(folder), XDG_CONFIG_HOME=str(folder), XDG_DATA_HOME=str(folder))
            context = ssl.create_default_context(cafile=str(cert))
            with sp.Popen([caddy, "run", "--config", config], env=env, stderr=sp.PIPE) as gate:
                try:
                    deadline = time.monotonic() + 8
                    while True:
                        if gate.poll() is not None:
                            raise RuntimeError(gate.stderr.read().decode())
                        try:
                            with socket.create_connection(("127.0.0.1", port), timeout=1):
                                break
                        except OSError:
                            if time.monotonic() > deadline:
                                raise
                            time.sleep(0.06)
                    for path, status in [("/healthz", 200), ("/", 200), ("/sync", 426)]:
                        con = http.client.HTTPSConnection("127.0.0.1", port, context=context, timeout=5)
                        try:
                            con.request("GET", path)
                            response = con.getresponse()
                            assert response.status == status, (path, response.status)
                            if path == "/":
                                assert response.getheader("X-Content-Type-Options") == "nosniff"
                                assert response.getheader("Content-Security-Policy")
                        finally:
                            con.close()
                    asyncio.run(exercise(port, context, key))
                finally:
                    gate.terminate()
        finally:
            server.terminate()


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--relay", type=Path, default=Path("target/release/coset"))
    cli.add_argument("--caddy", default="caddy")
    args = cli.parse_args()
    with TemporaryDirectory(prefix="coset-tls-") as home:
        run(Path(home), args.relay.resolve(), args.caddy)
