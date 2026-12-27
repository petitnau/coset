#!/usr/bin/python3
"""Exercise all PDF handoffs on a private session bus, with no desktop actions."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

SERVICE = "org.freedesktop.portal.Desktop"
ROOT = "/org/freedesktop/portal/desktop"


class Request(dbus.service.Object):
    @dbus.service.signal("org.freedesktop.portal.Request", signature="ua{sv}")
    def Response(self, code, options):
        pass


class FakeDialog(dbus.service.Object):
    def __init__(self, bus):
        super().__init__(bus, ROOT)
        self.calls = []
        self.bus = bus

    @dbus.service.method("org.freedesktop.portal.Settings", in_signature="ss", out_signature="v")
    def ReadOne(self, group, key):
        assert group == "org.freedesktop.appearance" and key == "color-scheme"
        return dbus.UInt32(1)

    @dbus.service.signal("org.freedesktop.portal.Settings", signature="ssv")
    def SettingChanged(self, group, key, value):
        pass

    def handoff(self, kind, sender, fd, options):
        with os.fdopen(fd.take(), "rb") as stream:
            assert stream.read() == b"%PDF-Test fixture"
            assert os.path.basename(os.readlink(f"/proc/self/fd/{stream.fileno()}")) == "Paper name.pdf"
            import fcntl
            assert fcntl.fcntl(stream, fcntl.F_GETFL) & os.O_ACCMODE == os.O_RDONLY
        token = options["handle_token"]
        path = ROOT + "/request/" + sender[1:].replace(".", "_") + "/" + token
        request = Request(self.bus, path)
        self.calls.append(kind)

        def respond():
            if kind == "open":
                self.SettingChanged("org.freedesktop.appearance", "color-scheme", dbus.UInt32(2))
            request.Response(1 if kind == "open" else 0, {})
            request.remove_from_connection()
            return False

        GLib.timeout_add(10, respond)
        return path

    @dbus.service.method("org.freedesktop.portal.Print", in_signature="ssha{sv}", out_signature="o",
                         sender_keyword="sender")
    def Print(self, parent, title, fd, options, sender=None):
        assert title == "Paper name.pdf" and "token" not in options
        return self.handoff("print", sender, fd, options)

    @dbus.service.method("org.freedesktop.portal.Email", in_signature="sa{sv}", out_signature="o",
                         sender_keyword="sender")
    def ComposeEmail(self, parent, options, sender=None):
        assert set(options) == {"attachment_fds", "handle_token"}
        assert len(options["attachment_fds"]) == 1
        return self.handoff("email", sender, options["attachment_fds"][0], options)

    @dbus.service.method("org.freedesktop.portal.OpenURI", in_signature="sha{sv}", out_signature="o",
                         sender_keyword="sender")
    def OpenFile(self, parent, fd, options, sender=None):
        assert options["ask"]
        return self.handoff("open", sender, fd, options)


def main():
    if len(sys.argv) == 2:
        os.execvp("dbus-run-session", ["dbus-run-session", "--", sys.executable, "-B",
                                       __file__, sys.argv[1], "--private"])
    assert len(sys.argv) == 3 and sys.argv[2] == "--private"
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    owned = dbus.service.BusName(SERVICE, bus, do_not_queue=True)
    assert bus.get_name_owner(owned.get_name()) == bus.get_unique_name()
    portal = FakeDialog(bus)
    loop = GLib.MainLoop()
    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, HOME=home, QT_QPA_PLATFORM="offscreen",
                   COSET_TEST_PORTAL=bus.get_unique_name(),
                   COSET_FIXTURE=str(Path(__file__).resolve().parents[2] / "demo"))
        child = subprocess.Popen([sys.argv[1], "pdfDialogs"], env=env)

        def completed():
            if child.poll() is not None:
                loop.quit()
                return False
            return True

        GLib.timeout_add(50, completed)
        GLib.timeout_add_seconds(32, loop.quit)
        try:
            loop.run()
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        assert child.returncode == 0 and portal.calls == ["print", "email", "open"]


if __name__ == "__main__":
    main()
