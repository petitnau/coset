#!/usr/bin/env python3
"""Check the real libsecret bridge on a private D-Bus with a disposable keyring.

Start both the bus and the daemon with empty, private directories. Never
inherit the desktop session or pass any login material to this test.
"""
import ctypes
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile


def roundtrip(module):
    api = ctypes.CDLL(str(module))
    api.coset_secret_read.argtypes = [ctypes.POINTER(ctypes.c_int)]
    api.coset_secret_read.restype = ctypes.c_void_p
    api.coset_secret_release.argtypes = [ctypes.c_void_p]
    api.coset_secret_release.restype = None
    api.coset_secret_write.argtypes = [ctypes.c_char_p]
    api.coset_secret_write.restype = ctypes.c_int

    api.coset_session_read.argtypes = [ctypes.POINTER(ctypes.c_int)]
    api.coset_session_read.restype = ctypes.c_void_p
    api.coset_session_write.argtypes = [ctypes.c_char_p]
    api.coset_session_write.restype = ctypes.c_int
    api.coset_session_clear.argtypes = []
    api.coset_session_clear.restype = ctypes.c_int

    def read(session=False):
        error = ctypes.c_int()
        value = (api.coset_session_read if session else api.coset_secret_read)(ctypes.byref(error))
        try:
            if error.value:
                raise RuntimeError("Private keyring lookup failed")
            return ctypes.string_at(value) if value else None
        finally:
            api.coset_secret_release(value)

    if read() is not None:
        raise RuntimeError("Expected a fresh test keyring")
    for step in range(2):
        test = secrets.token_hex(32).encode()
        if not api.coset_secret_write(test) or read() != test:
            raise RuntimeError("Keyring readback failed")
    signin = secrets.token_hex(32).encode()
    if read(True) is not None or not api.coset_session_write(signin) or read(True) != signin:
        raise RuntimeError("Independent sign-in slot failed")
    if not api.coset_session_clear() or read(True) is not None or read() != test:
        raise RuntimeError("Signing out did not preserve the original login")
    print("ok  Separate account and sign-in records in an isolated GNOME keyring")


def run():
    with tempfile.TemporaryDirectory(prefix="coset-keyring-") as work:
        root = Path(work)
        env = {"HOME": work, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"}
        for k in ("XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"):
            directory = root / k
            directory.mkdir(mode=0o700)
            env[k] = str(directory)
        module = Path(sys.argv[1]).resolve(strict=True)
        cmd = ["dbus-run-session", "--", sys.executable, "-B", str(Path(__file__).resolve()), str(module)]
        env["COSET_DISPOSABLE_VAULT"] = root.name
        subprocess.run(cmd, check=True, env=env, cwd=work, timeout=30)


if __name__ == "__main__":
    os.umask(0o077)
    if os.environ.get("COSET_DISPOSABLE_VAULT") != Path.cwd().name:
        run()
    else:
        root = Path.cwd()
        if not root.name.startswith("coset-keyring-") or root != Path.home() or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
            raise SystemExit("Expected a private test home")
        subprocess.run(["gnome-keyring-daemon", "--unlock", "--components=secrets",
                        "--control-directory", str(root / "XDG_RUNTIME_DIR/keyring")],
                       check=True, input=secrets.token_hex(21).encode(), stdout=subprocess.DEVNULL, timeout=8)
        roundtrip(Path(sys.argv[1]))
