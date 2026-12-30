#!/usr/bin/env python3
"""Real Mac account and folder clients, backed by an isolated test server."""
from pathlib import Path
from queue import Queue, Empty
from subprocess import Popen, PIPE, run
from tempfile import TemporaryDirectory
from threading import Thread
import json
import os
import sqlite3
import sys
import time

EXE = Path(sys.argv[1] if len(sys.argv)>1 else ".build/check-service/release/coset").resolve()
ENV = dict(os.environ)
processes = []
clients = []
# An emulated Windows guest may take several seconds per Git process.
# Keep the normal deadline for physical machines and the host peer.
RPC_TIMEOUT = 60 if os.name == "nt" and ENV.get("COSET_TEST_EMULATED") == "1" else 7

def wait_for(fn, timeout=9, msg="condition"):
    limit = time.monotonic() + timeout
    last = None
    while time.monotonic() < limit:
        try:
            last = fn()
        except (FileNotFoundError, ConnectionError):
            last = None
        if last:
            return last
        time.sleep(0.06)
    raise AssertionError(f"Timed out waiting for {msg}: {last}")

def launch(*args):
    p=Popen([EXE,*args],stdin=PIPE,stdout=PIPE,stderr=PIPE,env=ENV,text=True,bufsize=1)
    processes.append(p)
    return p

def stop(p):
    if p.poll() is None:
        p.terminate()
        try:p.wait(2)
        except Exception:
            p.kill()
            p.wait()

class Client:
    def __init__(self, path):
        self.path=path
        self.proc=launch("connect",path)
        self.messages=Queue()
        self.id=0
        self.status={}
        self.events=[]
        self.thread=Thread(target=self.consume, daemon=True)
        self.thread.start()
        self.hello=self.read(lambda msg: msg["type"]=="hello")
        clients.append(self)
    def consume(self):
        for line in self.proc.stdout:
            m=json.loads(line)
            self.messages.put(m)
    def read(self, test, timeout=RPC_TIMEOUT):
        until=time.monotonic()+timeout
        while time.monotonic()<until:
            try: msg=self.messages.get(timeout=0.1)
            except Empty:
                if self.proc.poll() is not None:
                    raise RuntimeError("Client stopped: "+self.proc.stderr.read())
                continue
            if msg["type"]=="status":self.status=msg
            if test(msg):return msg
            if msg["type"]=="presence":self.events.append(msg)
        raise TimeoutError(f"RPC timeout in {self.path.name}. Last service state {self.status}")
    def request(self,op,**params):
        self.id+=1
        self.proc.stdin.write(json.dumps(dict(params,op=op,rid=self.id))+"\n")
        self.proc.stdin.flush()
        m=self.read(lambda m:m["type"]=="reply" and m["rid"]==self.id)
        assert m["ok"],m.get("error")
        return m["result"]
    def synced(self):
        state=self.request("status")
        assert not state.get("error"),state
        return state["sync"].get("synced")
    def close(self):
        if self.proc.poll() is None:
            try:self.request("stop")
            finally:stop(self.proc)
        if self in clients:clients.remove(self)
        time.sleep(.09)

def public_file(folder):
    # A Windows reader can see the new name while ReplaceFileW still has
    # exclusive access. Retry only the read and propagate persistent errors.
    deadline = time.monotonic() + 1
    while True:
        try:
            return (folder/"main.tex").read_text(encoding="utf-8")
        except PermissionError:
            if os.name != "nt" or time.monotonic() >= deadline:
                raise
            time.sleep(0.02)

def import_reviewed(writer, *paths):
    """Explicit approval in fixtures which intentionally change working files."""
    status = writer.request("flush")
    if status.get("diskVersion", 0) < 12:
        return
    pending = status["reviews"]
    assert sorted(x["path"] for x in pending) == sorted(paths), (paths, pending)
    for row in pending:
        assert row["external"]
        view = writer.request("compareExternal", id=row["id"], review=row["token"])
        result = writer.request("resolveExternal", id=row["id"], review=row["token"],
                                version=view["version"], decision="file")
        assert not result.get("warning"), result
    assert not writer.request("flush")["reviews"]

def relay(db,port=0):
    proc=launch("relay","--port",str(port),"--store",db)
    msg=proc.stdout.readline().strip()
    if not msg: raise RuntimeError(proc.stderr.read())
    port=msg.split(":")[-1].split("/")[0]
    ENV["COSET_TEST_PORT"]=port
    return proc,port

def fixture(db):
    activation="".join(run([EXE,"issue-activation","--store",db],stdout=PIPE,check=True,text=True).stdout for _ in range(3))
    with sqlite3.connect(db) as store:
        assert store.execute("SELECT COUNT(*) FROM activations").fetchone()[0]==3
    helper=Popen([".build/DirectorySmoke"],env=ENV,stdin=PIPE,stdout=PIPE,text=True)
    processes.append(helper)
    helper.stdin.write(activation)
    helper.stdin.flush()
    reply=helper.stdout.readline()
    assert reply,"Directory test did not complete"
    access=json.loads(reply)
    with sqlite3.connect(db) as store:
        assert store.execute("SELECT COUNT(*) FROM activations").fetchone()[0]==0
        assert store.execute("SELECT COUNT(*) FROM accounts").fetchone()[0]==3
        store.execute("PRAGMA wal_checkpoint(PASSIVE)")
    for file in db.parent.glob(db.name+"*"):
        raw=file.read_bytes()
        assert all(k.encode() not in raw for k in activation.splitlines())
        for data in access.values():
            assert data["key"].encode() not in raw and data["ticket"].encode() not in raw
    print("ok  Server-issued keys deleted on use, collisions, username invitations, decline, accept, access checks and key envelopes",flush=True)
    return helper,access

def denied(client,op,**args):
    try: client.request(op,**args)
    except AssertionError: return
    raise AssertionError("Unexpected permission: "+op)

def exercise(tmp):
    ENV["COSET_HOME"]=str(tmp/"db")
    a,b,c,d=[tmp/name for name in ("Writer","Reviewer","Late reader","Occupied")]
    for path in [a,b,c,d]:path.mkdir()
    original="The field is quiet."
    db=tmp/"relay.sqlite"
    r,port=relay(db)
    control,access=fixture(db)
    (d/"irrelevant.bin").write_bytes(b"untouched")
    occupied=Client(d)
    denied(occupied,**access["a"])
    assert (d/"irrelevant.bin").read_bytes()==b"untouched"
    occupied.close()
    alice=Client(a)
    for old in ("share","join","invite"):
        denied(alice,old)
    denied(alice,url="ws://127.0.0.1/",**access["a"])
    denied(alice,**dict(access["a"],room="0"*64))
    alice.request(**access["a"])
    wait_for(lambda:public_file(a)==original,msg="remote creation before folder choice")
    wait_for(alice.synced)
    (a/"figures").mkdir()
    (a/"figures"/"experiment.png").write_bytes(b"secret media bytes\0"*1024)
    (a/"references.bib").write_text("@book{coset, title={Coset}}")
    (a/".env").write_text("never shared")
    # A configured Git remote must not impact offline support.
    run(["git","init","-q","-b","main",str(a)],check=True)
    run(["git","-C",str(a),"remote","add","origin",str(tmp/"unused.git")],check=True)
    import_reviewed(alice,"figures/experiment.png","references.bib")
    wait_for(alice.synced,msg="original upload")
    bob=Client(b)
    bob.request(**access["b"])
    wait_for(lambda:public_file(b)==original,msg="initial source")
    wait_for(bob.synced)
    assert (b/"figures"/"experiment.png").read_bytes()==(a/"figures"/"experiment.png").read_bytes()
    assert not (b/".env").exists() and not (b/".git").exists()
    print("ok  Initial sync, binary assets, ignored files and Git coexistence",flush=True)
    shared_id=next(x["id"] for x in bob.request("files")["files"] if x["path"]=="main.tex")
    presence=dict(file=shared_id,session="Alice-session",name="A writer",a="abc",b="def",seq=3)
    alice.request("presence",value=presence)
    got=bob.read(lambda m:m["type"]=="presence")
    assert got["value"]==dict(presence,name="ada")
    print("ok  Live presence through independent clients",flush=True)
    alice.request("pause")
    bob.request("pause")
    (a/"main.tex").write_text("The blue field is quiet.")
    (b/"main.tex").write_text("The field is very quiet.")
    import_reviewed(alice, "main.tex")
    import_reviewed(bob, "main.tex")
    alice.close()
    bob.close()
    assert public_file(a)!=public_file(b)
    alice=Client(a)
    alice.request("resume")
    wait_for(alice.synced)
    alice.close()
    # No overlap between the writers. Relay must retain the change.
    stop(r)
    r,_=relay(db,port)
    bob=Client(b)
    bob.request("resume")
    expected="The blue field is very quiet."
    wait_for(lambda:public_file(b)==expected,msg="offline merge on Bob")
    wait_for(bob.synced)
    bob.close()
    carol=Client(c)
    carol.request(**access["c"])
    wait_for(lambda:public_file(c)==expected,msg="late peer with both prior writers offline")
    assert not carol.events
    alice=Client(a)
    wait_for(lambda:public_file(a)==expected,msg="restarted original writer")
    print("ok  Offline edits, restarted relay, asynchronous catch-up, late join",flush=True)
    (c/"main.tex").rename(c/"study.tex")
    import_reviewed(carol, "study.tex")
    wait_for(lambda:(a/"study.tex").is_file() and not (a/"main.tex").is_file(),msg="external rename")
    assert next(f["id"] for f in alice.request("files")["files"] if f["path"]=="study.tex")==shared_id
    alice.request("pause")
    (c/"study.tex").write_text("Today. "+expected)
    import_reviewed(carol, "study.tex")
    wait_for(carol.synced)
    alice.request("resume")
    wait_for(lambda:(a/"study.tex").read_text()=="Today. "+expected)
    stmt=sqlite3.connect(db)
    records=stmt.execute("SELECT data FROM frames").fetchall()
    assert all(record[0][0] in [1,2] for record in records)
    for record, in records:
        for needle in (b"secret media bytes",b"main.tex",b"experiment.png",b"A writer",b"quiet."):
            assert needle not in record
    stmt.close()
    print("ok  Rename identity, persisted ciphertext, no cursor history on disk",flush=True)
    control.stdin.write("remove\n")
    control.stdin.flush()
    assert control.stdout.readline().strip()=="removed"
    wait_for(lambda:not carol.request("status")["sync"]["online"],msg="removal closes active socket")
    (c/"study.tex").write_text("Blocked edit.")
    import_reviewed(carol, "study.tex")
    bob=Client(b)
    wait_for(bob.synced)
    wait_for(lambda:(b/"study.tex").read_text()==(a/"study.tex").read_text(),msg="remaining members catch up")
    time.sleep(1.3)
    assert (b/"study.tex").read_text()=="Today. "+expected
    assert not carol.request("status")["sync"]["online"]
    print("ok  Membership removal closes live sync and blocks reconnect",flush=True)
    monitor=Path(alice.hello["state"])/"monitor.json"
    assert not monitor.exists()
    assert "background" not in alice.request("status")["sync"]
    pid=alice.request("status")["pid"]
    alice.proc.stdin.close()
    alice.proc.wait(3)
    time.sleep(1.25)
    body="Independently updated.\n"+(a/"study.tex").read_text()
    (a/"study.tex").write_text(body)
    assert not monitor.exists()
    assert (b/"study.tex").read_text()=="Today. "+expected
    alice=Client(a)
    assert pid!=alice.request("status")["pid"]
    import_reviewed(alice, "study.tex")
    wait_for(lambda:(b/"study.tex").read_text()==body,msg="reviewed while reopening")
    print("ok  Closing stops sync. Reopening offers private disk edits for review",flush=True)
    bob.close()
    alice.close()
    carol.close()
    plugin(tmp,db,port,r,access)

def plugin(tmp,db,port,server,access):
    a,b=tmp/"Plugin one",tmp/"Plugin two"
    a.mkdir(); b.mkdir()
    host=Client(a)
    guest=Client(b)
    host.request(**access["a"])
    guest.request(**access["b"])
    wait_for(lambda:host.synced() and guest.synced(),msg="two writers joined")
    created=host.request("create",seq=host.request("files")["seq"],path="draft.md",text="A 🌐 study.")
    shared=created["id"]
    wait_for(lambda:(b/"draft.md").exists())
    version=guest.request("text",id=shared)
    marker=guest.request("mark",id=shared,start=2,end=4)
    for wrong,reason in [({"seq":-1,"start":1},"seq"),({"seq":version["seq"],"start":3},"UTF-16")]:
        try:guest.request("edit",id=shared,delete=0,text="bad",**wrong)
        except AssertionError as error:assert reason in str(error),str(error)
        else:raise AssertionError("Invalid change accepted")
    stop(server)
    wait_for(lambda:not guest.request("status")["sync"]["links"][0]["online"],msg="relay drop")
    changed=host.request("text",id=shared)
    host.request("edit",id=shared,seq=changed["seq"],start=0,delete=0,text="New. ")
    assert guest.request("text",id=shared)["text"]=="A 🌐 study."
    server,_=relay(db,port)
    wait_for(lambda:guest.request("text",id=shared)["text"]=="New. A 🌐 study.",msg="server recovery")
    pos=guest.request("resolve",id=shared,a=marker["a"],b=marker["b"])
    assert (pos["start"],pos["end"])==(7,9)
    print("ok  JSON-only editor, guarded UTF-16 changes and cursor preservation during relay outage",flush=True)
    wait_for(lambda:host.synced() and guest.synced(),timeout=15,msg="service recovers")
    host.request("pause")
    wait_for(lambda:not host.request("status")["sync"]["online"],msg="pause")
    remote=guest.request("text",id=shared)
    s=guest.request("edit",id=shared,seq=remote["seq"],start=0,delete=0,text="Reviewed. ")
    seq=s["seq"]
    # More events than both the network window and the checkpoint interval.
    count=410
    t=time.monotonic()
    for _ in range(count):
        result=guest.request("edit",id=shared,seq=seq,start=0,delete=0,text="+")
        seq=result["seq"]
    guest.request("flush")
    print(f"ok  {count} journaled edits in {time.monotonic()-t:.2f} s",flush=True)
    wait_for(guest.synced)
    guest.close()
    host.request("resume")
    target="+"*count+"Reviewed. New. A 🌐 study."
    wait_for(lambda:(a/"draft.md").read_text()==target,timeout=22,msg="offline backlog over recovered relay")
    wait_for(host.synced,timeout=15,msg="reconnected")
    time.sleep(.2)
    restored=host.request("text",id=shared)
    assert restored["text"]==target,restored
    changed=host.request("rename",id=shared,seq=restored["seq"],path="notes/draft.md")
    host.request("flush")
    assert (a/"notes/draft.md").read_text()==target
    page=host.request("history",id=shared,expanded=True)
    history=page["revisions"]
    assert 0 < len(history) <= 80 and page["more"]
    while page["more"]:
        page=host.request("history",id=shared,expanded=True,before=history[-1]["first"])
        history.extend(page["revisions"])
    assert len(history)==count+4 and len({v["seq"] for v in history})==len(history)
    assert history[0]["path"]=="notes/draft.md" and history[-1]["path"]=="draft.md"
    prior=host.request("revision",id=shared,revision=history[-1]["seq"])
    assert prior["text"]=="A 🌐 study."
    assert host.request("text",id=shared)["text"]==target
    print("ok  History across a checkpoint, pagination, a rename and remote replay",flush=True)
    host.request("delete",id=shared,seq=changed["seq"])
    host.request("flush")
    assert not (a/"notes/draft.md").exists()
    denied(host,"revision",id=shared,revision=history[-1]["seq"])
    host.close()
    stop(server)
    print("ok  Server rejoin, no duplicated edits after reconnect, rename and delete",flush=True)

if __name__=="__main__":
    with TemporaryDirectory(prefix="coset-loopback-") as directory:
        try:
            exercise(Path(directory))
        finally:
            for client in clients.copy():
                try:client.close()
                except Exception:pass
            for proc in processes: stop(proc)
            for log in Path(directory).glob("db/Projects/*/agent.log"):
                if log.stat().st_size: print(log.read_text()[-1200:],file=sys.stderr)
