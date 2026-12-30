#!/usr/bin/env python3
"""Mac and Qt trade .corec files and encrypted project access on a test-only loopback relay."""
import base64
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile

sys.path.insert(0, "tests")
import replicas as r
from account_recovery import wallet
from interop import qa_tool, qt_environment, test_binary


def peer(root):
    path = root / "account.corec"
    proc = subprocess.Popen([qa_tool("coset-bridge")], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            encoding="utf-8", env=qt_environment(root))
    try:
        for line in sys.stdin:
            fields = json.loads(line)
            if fields.get("op") == "receive":
                path.write_bytes(base64.b64decode(fields["data"]))
                out = {}
            elif fields.get("op") == "send":
                out = {"data": base64.b64encode(path.read_bytes()).decode()}
            else:
                if fields["op"] in ("restoreCheck","restore","verify","prepareDevice","createRecovery","removeDevice"):
                    fields["path"] = str(path)
                if fields["op"] == "createRecovery":
                    path.unlink(missing_ok=True)
                fields["feature"] = "account"
                proc.stdin.write(json.dumps(fields)+"\n")
                proc.stdin.flush()
                out = json.loads(proc.stdout.readline())
            print(json.dumps(out), flush=True)
    finally:
        proc.stdin.close()
        proc.wait(timeout=10)


def mac(root, wrapper):
    r.EXE = Path(".build/check-service/release/coset").resolve(strict=True)
    test_binary(r.EXE)
    test_binary(Path(".build/AccountRecoverySmoke"))
    store = root / "test.sqlite"
    _, port = r.relay(store)
    assert port.isdecimal() and int(port)>1024
    checkout = "parity" if os.environ.get("COSET_DEV_CHECKOUT") else "coset"
    command = (f"cd ~/src/{checkout} && COSET_TEST_PORT={port} "
               "python3 -B linux/tests/accounts.py --linux")
    proc = subprocess.Popen([wrapper,"-o","ExitOnForwardFailure=yes","-R",
                             f"127.0.0.1:{port}:127.0.0.1:{port}",command],
                            stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,bufsize=1)
    r.processes.append(proc)
    def issue():
        return subprocess.check_output(
            [r.EXE,"issue-activation","--store",store],env=r.ENV,text=True).strip()
    def call(op, failure=False, **fields):
        proc.stdin.write(json.dumps(dict(op=op,**fields))+"\n")
        proc.stdin.flush()
        if not select.select([proc.stdout],[],[],40)[0]:
            raise TimeoutError(op)
        reply = json.loads(proc.stdout.readline())
        if failure:
            assert "error" in reply, op
        elif "error" in reply:
            raise RuntimeError(f'{op} failed. {reply["error"]}')
        return reply
    assert not call("local")["active"]
    call("deny",deny=True)
    call("local",failure=True)
    call("deny",deny=False)
    # The same public identity and project key must survive both a login on
    # another OS and a password reset there. The credential itself stays local.
    text = "École de géométrie, session Δ"
    created = wallet("password", dict(name="cartan", key=issue(), password=text))
    packet = created["packet"]
    signin = call("password", action="login", name="@CARTAN", computer="Study",
                  password="E\u0301cole de ge\u0301ome\u0301trie, session Δ", remember=True)
    assert signin["remembered"] and signin["publicID"] == created["publicID"]
    second = call("access", room=packet["room"])["packet"]
    assert second["passwordSession"] and second["key"] == packet["key"]
    assert second["device"] != packet["device"] and second["ticket"] != packet["ticket"]
    call("signOut")
    replacement = "ink fog rain"  # Reset with exactly 12 characters, then sign in on Mac.
    plan = call("password", action="reset", name="cartan", computer="Study", password=replacement,
                confirm=replacement, code=created["code"], remember=False)
    assert plan["code"] != created["code"]
    assert not call("local")["active"]
    call("confirmPassword", nonce=plan["nonce"], saved=False, failure=True)
    reset = call("confirmPassword", nonce=plan["nonce"], saved=True)
    assert reset["publicID"] == created["publicID"] and not reset["remembered"]
    mac_again = wallet("password", dict(name="cartan", room=packet["room"], password=replacement))
    assert mac_again["publicID"] == created["publicID"] and mac_again["packet"]["key"] == packet["key"]
    call("signOut")
    call("password", action="login", name="cartan", computer="Study", password=text, failure=True)
    assert not call("local")["active"]
    print("ok  Mac and Linux password login, device isolation, recovery and original paper key", flush=True)
    kit = root / "mac.corec"
    original = wallet("create",dict(first=issue(),second=issue(),file=str(kit)))
    call("receive",data=base64.b64encode(kit.read_bytes()).decode())
    call("restoreCheck",code="invalid",failure=True)
    assert not call("local")["active"]
    assert call("restoreCheck",code=original["code"])["name"]=="ada"
    call("restore",code=original["code"],confirm="incorrect",failure=True)
    assert not call("local")["active"]
    restored = call("restore",code=original["code"],confirm="ada")
    assert restored["active"] and restored["publicID"].startswith("@ada#")
    projects = call("list")["projects"]
    assert len(projects)==3
    assert sum(bool(p.get("pending")) for p in projects)==1
    call("access",room=original["former"],failure=True)
    for project in projects:
        if project.get("pending"):
            call("access",room=project["id"],failure=True)
        else:
            assert call("access",room=project["id"])["packet"]["op"]=="attach"
    print("ok  Mac to Linux recovery, wrong code, locked vault, pending and revoked access",flush=True)
    other = root / "linux.corec"
    backup = call("createRecovery")
    call("verify",code=backup["code"],hash=backup["hash"])
    other.write_bytes(base64.b64decode(call("send")["data"]))
    access = wallet("restore",dict(file=str(other),code=backup["code"],former=original["former"]))
    assert access["a"]["op"]=="attach" and access["c"]["op"]=="attach"
    print("ok  Linux to Mac recovery, username invitations and access on both platforms",flush=True)
    call("reset")
    key = issue()
    user = call("activate",name="hilbert",key=key)
    assert user["name"]=="hilbert" and user["active"]
    room = call("create",name="Shared example")["room"]
    wrong_id = user["publicID"].replace("@hilbert#", "@ada#")
    call("invite",room=room,target=wrong_id,reviewer=True,failure=True)
    assert len(call("people",room=room)["members"]) == 1
    people = call("invite",room=room,target=restored["publicID"],reviewer=True)["members"]
    print("ok  Public ID matches the recovered account and a wrong recipient key shares nothing",flush=True)
    assert any(p["username"]=="ada" and p["reviewer"] for p in people)
    call("remove",room=room,target="ada")
    backup = call("createRecovery",protect=True)
    code = backup["code"]
    setup = call("prepareDevice",code=code,computer="Study",hash=backup["hash"])
    call("installDevice",nonce="different",failure=True)
    call("installDevice",nonce=setup["nonce"],failure=True)
    subprocess.run([r.EXE,"approve-device","--store",store,"--username","hilbert","--code",setup["setup"]],
                   env=r.ENV,check=True,stdout=subprocess.DEVNULL)
    active = call("installDevice",nonce=setup["nonce"])
    assert active["device"]
    call("reset")
    call("activate",name="third",key=key,failure=True)
    call("reset")
    plan = call("restoreCheck",code=code,computer="Library")
    assert len(plan["devices"])==1
    other = call("installDevice",nonce=plan["nonce"])
    assert other["device"]!=active["device"]
    assert len(call("devices")["devices"])==2
    call("removeDevice",target=other["device"],code=code,failure=True)
    # Persist a request, interrupt it twice, and recover the authoritative
    # result from the relay. The still-active computer must remain first.
    call("removeDevice",target=active["device"],code=code,interruptBeforeSend=True,failure=True)
    waiting = call("devices")
    assert waiting["pendingRemoval"]["id"] == active["device"]
    assert [p["id"] for p in waiting["devices"]] == [other["device"], active["device"]]
    call("removeDevice",target=other["device"],code=code,failure=True)
    call("removeDevice",target=active["device"],code=code,interruptAfterSend=True,failure=True)
    confirmed = call("devices")
    assert "pendingRemoval" not in confirmed
    assert [p["id"] for p in confirmed["devices"]] == [other["device"]]
    print("ok  Interrupted device removal before and after sending",flush=True)
    assert call("access",room=room)["packet"]["op"]=="attach"
    print("ok  Linux one-use activation, reviewer invitations, device enrollment and lost computer removal",flush=True)
    proc.stdin.close()
    assert proc.wait(timeout=12)==0


if __name__=="__main__":
    if len(sys.argv)!=2 or not __debug__:
        raise SystemExit("Run python3 -B linux/tests/accounts.py PATH_TO_VM_SSH_WRAPPER")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="coset-recovery-") as work:
        root=Path(work)
        r.ENV.update(HOME=str(root),COSET_HOME=str(root / "state"))
        try:
            if sys.argv[1] in ("--linux", "--qt-peer"):
                peer(root)
            else:
                mac(root,Path(sys.argv[1]).resolve(strict=True))
        finally:
            for proc in r.processes:
                r.stop(proc)
