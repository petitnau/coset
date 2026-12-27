#!/usr/bin/env python3
"""Check an extracted .deb or installed Coset using a private home and display."""
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time


def wait(check, message, seconds=9):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.06)
    raise RuntimeError(message)


def desktop(system=False):
    # Always run on the throwaway X server below, with no inherited session bus.
    root = Path.cwd()
    if (root != Path.home() or not root.name.startswith("coset-deb-") or
            not os.environ.get("DISPLAY") or "DBUS_SESSION_BUS_ADDRESS" in os.environ):
        raise SystemExit("Expected a disposable display and private home")
    binary = (Path("/") if system else root) / "usr/bin/coset-linux"
    paper = root / "On disk"
    paper.mkdir()
    original = r"""\documentclass{article}
\begin{document}
A local example.
\end{document}
"""
    main = paper / "main.tex"
    main.write_text(original)
    # The first window must still work when Secret Service is unavailable.
    # An explicit missing bus also prevents autolaunch from touching a user's
    # login session. Test the real keyring in the separate private-bus suite.
    os.environ["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={root}/no-session-bus"
    os.environ["COSET_DISABLE_UPDATE_CHECKS"] = "1"
    first = sp.Popen([binary])

    def x(*args):
        return sp.check_output(["xdotool", *args], text=True, timeout=4).strip()

    def find(title):
        if first.poll() is not None:
            raise RuntimeError("The installed application stopped early")
        try:
            return x("search", "--onlyvisible", "--all", "--pid", str(first.pid), "--name", title).splitlines()[0]
        except (sp.CalledProcessError, IndexError):
            return None

    try:
        projects = wait(lambda: find("^Projects"), "Projects did not open")
        x("windowfocus", "--sync", projects)
        x("key", "ctrl+comma")
        settings = wait(lambda: find("^Settings"), "Settings unavailable in Projects")
        x("windowfocus", "--sync", settings)
        x("key", "Escape")
        wait(lambda: not find("^Settings"), "Settings did not close")
        sp.run([binary, main], check=True, timeout=7)
        window = wait(lambda: find("^On disk"), "Project window did not appear")
        wait(lambda: not find("^Projects"), "Project selector remained on top")
        print("PASS  Projects to Settings to local paper without account or session bus", flush=True)
        x("windowfocus", "--sync", window)
        time.sleep(1.0)
        x("key", "ctrl+Home")
        x("type", "--delay", "28", "uniqueletters")
        expected = "uniqueletters" + original
        wait(lambda: main.read_text() == expected, "The installed editor did not save typed text")
        x("key", "ctrl+z")
        wait(lambda: main.read_text() == original, "The installed editor did not undo the edit")
        # A second launch goes to the first process. Both must still see the
        # bundled runtime when there is no Swift compiler or Cargo on PATH.
        sp.run([binary, main], check=True, timeout=7)
        x("windowfocus", "--sync", window)
        # With Ubuntu 26.04's XKB map, xdotool can synthesize Alt+F1 for
        # the name "F1". Send the physical key on our private Xvfb display.
        xvfb_f1 = 67  # Linux KEY_F1 (59) plus the X11 keycode offset.
        x("key", str(xvfb_f1))
        guide = wait(lambda: find("^Coset Guide"), "Guide did not open")
        x("windowfocus", "--sync", guide)
        x("key", "Escape")
        wait(lambda: not find("^Coset Guide"), "Guide did not close")
        x("windowfocus", "--sync", window)
        x("key", "ctrl+shift+w")
        if first.wait(timeout=8):
            raise RuntimeError("Coset failed to exit normally")
        assert main.read_text() == original
        print("PASS  Installed application, keyboard editing, undo, second launch, guide and normal close")
    finally:
        if first.poll() is None:
            first.terminate()
            first.wait(timeout=5)


def architecture(package, app, env):
    native = sp.check_output(["dpkg", "--print-architecture"], text=True, env=env).strip()
    if package is not None:
        declared = sp.check_output(["dpkg-deb", "-f", package, "Architecture"], text=True, env=env).strip()
    else:
        status = sp.check_output(["dpkg-query", "-W", "-f=${db:Status-Status} ${Architecture}", "coset-linux"],
                                 text=True, env=env).split()
        assert len(status) == 2 and status[0] == "installed", status
        declared = status[1]
    assert declared == native, (declared, native)
    # Check every executable and private library. Qt can open even when a
    # separately launched preview worker was built for the other processor.
    machine = {"amd64": 62, "arm64": 183}[native]  # ELF EM_X86_64 and EM_AARCH64
    images = [app / name for name in ("coset-linux", "coset", "coset-tex-run")]
    if (app / "coset-tex").exists():
        images.append(app / "coset-tex")
    images.extend(sorted(app.glob("*.so*")))
    for path in images:
        assert path.resolve(strict=True).is_relative_to(app), path
        with path.open("rb") as binary:
            header = binary.read(20)
        assert header[:6] == b"\x7fELF\x02\x01" and int.from_bytes(header[18:20], "little") == machine, path
    print(f"PASS  {native} package and {len(images)} matching executables and private libraries", flush=True)


def verify(package, workspace_test):
    with tempfile.TemporaryDirectory(prefix="coset-deb-") as directory:
        home = Path(directory)
        if package is None:
            if workspace_test is not None:
                raise ValueError("A test binary may only be added to an extracted copy")
            root = Path("/")
        else:
            root = home
            sp.run(["dpkg-deb", "--extract", package, root], check=True)
        app = root / "usr/libexec/coset"
        env = {"HOME": directory, "LANG": "C.UTF-8", "PATH": "/usr/bin:/bin",
               "COSET_HOME": str(home / "state"), "COSET_FIXTURE": str(app / "Example"),
               "QT_ACCESSIBILITY": "0", "NO_AT_BRIDGE": "1"}
        for k in ("XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"):
            folder = home / k
            folder.mkdir(mode=0o700)
            env[k] = str(folder)
        architecture(package, app, env)
        deb_version = sp.check_output(
            (["dpkg-deb", "-f", package, "Version"] if package else
             ["dpkg-query", "-W", "-f=${Version}", "coset-linux"]),
            text=True, env=env).strip()
        app_version = sp.check_output([root / "usr/bin/coset-linux", "--version"], text=True,
                                      env=dict(env, QT_QPA_PLATFORM="offscreen"), timeout=25).strip()
        assert app_version == "Coset " + deb_version.replace("~", "-"), (app_version, deb_version)
        print(f"PASS  {app_version} matches the installed package", flush=True)
        for file in ("coset", "coset-linux", "coset-tex-run", "Example/main.tex",
                     "libCosetFeatures.so", "libcoset_desktop.so", "libswiftCore.so", "libFoundation.so"):
            assert (app / file).is_file(), file
        for file in ("applications/studio.coset.linux.desktop", "icons/hicolor/128x128/apps/studio.coset.linux.png",
                     "doc/coset/ThirdParty.txt", "doc/coset/swift/LICENSE.txt", "doc/coset/swift-crypto/NOTICE.txt"):
            assert (root / "usr/share" / file).is_file(), file
        if (app / "coset-tex").exists():
            tex = root / "usr/share/doc/coset/tex"
            for item in ("Coset.txt", "GPL-2.txt", "Source.txt"):
                assert (tex / item).is_file()
            # A package for a different TeX Live year must ship the
            # matching source entry, even when both archives are cached.
            source = (tex / "Source.txt").read_text().strip()
            pins = Path(__file__).resolve().parents[2] / "typeset/Native/sources.txt"
            assert source in pins.read_text().splitlines()
        assert not (app / "coset-bridge").exists()
        assert b"COSET_TEST_PORT" not in (app / "coset").read_bytes()
        for exe in ("coset-linux", "libCosetFeatures.so"):
            dynamic = sp.check_output(["readelf", "-d", app / exe], text=True, env=env)
            paths = [line for line in dynamic.splitlines() if "RPATH" in line or "RUNPATH" in line]
            assert len(paths) == 1 and "[$ORIGIN]" in paths[0], paths
        deps = sp.check_output(["ldd", app / "coset-linux"], text=True, env=env)
        assert "not found" not in deps
        for name in ("libswiftCore.so", "libFoundation.so", "libCosetFeatures.so", "libcoset_desktop.so"):
            assert deps.count(f"{name} => {app / name}") == 1, name
        # A stale second copy of the Rust engine in these binaries would
        # bypass changes to one side of the session/feature bridge.
        for image in ("coset-linux", "libCosetFeatures.so"):
            imports = sp.check_output(["readelf", "-d", app / image], text=True, env=env)
            assert "Shared library: [libcoset_desktop.so]" in imports, image
        print("PASS  App, tools, icons, example, notices and private Swift runtime", flush=True)
        sp.run(["xvfb-run", "-a", "-s", "-screen 0 1420x960x24", "/usr/bin/python3", "-B",
                str(Path(__file__).resolve()), "--desktop-system" if package is None else "--desktop"],
               check=True, cwd=directory, env=env, timeout=70)
        if workspace_test:
            # Add only the test harness to the extracted copy, beside all
            # packaged binaries. The harness resolves its helpers by location.
            env["QT_QPA_PLATFORM"] = "offscreen"
            test = app / "coset-check"
            shutil.copy2(workspace_test, test)
            names = ["documentAndNavigation", "helpAndReport", "gitOperations", "frozenPdfEditions",
                     "fastTypesetting", "externalDeletion", "visibleDeletions", "closingAfterLastKey"]
            sp.run([test, *names], check=True, cwd=directory, env=env, timeout=140)
            print("PASS  Shipping binaries used by the desktop test harness", flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    if sys.argv[1:] == ["--desktop"]:
        desktop()
    elif sys.argv[1:] == ["--desktop-system"]:
        desktop(system=True)
    elif sys.argv[1:] == ["--installed"]:
        verify(None, None)
    elif len(sys.argv) in (2, 3):
        verify(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True) if len(sys.argv) == 3 else None)
    else:
        raise SystemExit("Usage: installed.py --installed | built-package.deb [path/to/coset-check]")
