#!/usr/bin/env python3
"""Real Git and two connected Coset users with separate working folders."""
from subprocess import run
import os

from history import connect, edit, isolated, merged, utf16
import replicas as r


def git(path, *args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    command = ["/usr/bin/git"]
    if os.name == "nt":
        exe = env.get("COSET_TEST_GIT", "")
        if not os.path.isabs(exe) or not os.path.isfile(exe):
            raise SystemExit("Set COSET_TEST_GIT to the absolute path of Git for Windows.")
        command = [exe, "-c", "core.autocrlf=false", "-c", "core.eol=lf"]
    return run([*command, "-c", "user.name=Test Writer", "-c", "user.email=writer@example.invalid",
                "-c", "core.hooksPath=/dev/null", *args], cwd=path, env=env,
               capture_output=True, check=True, encoding="utf-8").stdout.strip()


def switch(tmp, legacy=False, nested=False):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path = [tmp / letter for letter in "ab"]
    repo = a_path
    if nested:
        a_path = repo / "chapter"
    a_path.mkdir(parents=True)
    b_path.mkdir()
    db = tmp / "server.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = connect(a_path, access["a"], legacy=legacy)
    b = connect(b_path, access["b"])
    first = "The field is quiet."
    merged([a, b], first)
    key = b.request("files")["files"][0]["id"]
    git(repo, "init", "-b", "main")
    git(a_path, "add", "main.tex")
    git(a_path, "commit", "-m", "First")
    a.request("flush")
    if nested and not legacy:
        r.denied(a, "createBranch", name="child")
        assert git(repo, "branch", "--show-current") == "main"
        assert git(repo, "branch", "--list", "child") == ""
        assert len(a.request("status")["live"]["branches"]) == 1
    git(a_path, "branch", "draft")
    latest = first + "\nTheorem."
    edit(b, key, utf16(first), "\nTheorem.")
    merged([a, b], latest)
    git(a_path, "commit", "-am", "Add theorem")
    git(a_path, "switch", "draft")
    try:
        a.request("flush")
    except AssertionError as blocked:
        assert "Return to main" in str(blocked), blocked
        print("   ", blocked, flush=True)
    else:
        raise AssertionError("Switched branch was not held")
    if not legacy:
        assert a.request("status")["checkoutBlocked"]
    proof = "\nA coauthor adds a proof while we are away."
    edit(b, key, utf16(latest), proof)
    merged([b], latest + proof)
    r.wait_for(lambda: a.request("text", id=key)["text"] == latest + proof, msg="received proof")
    assert r.public_file(a_path) == first
    assert git(a_path, "status", "--porcelain") == ""
    git(a_path, "switch", "main")
    a.request("flush")
    merged([a, b], latest + proof)
    assert not a.request("status").get("checkoutBlocked")
    assert not (b_path / ".git").exists()
    print("ok  Switched branch stays clean, other writer continues, proof arrives on return", "0.4" if legacy else "0.5", "nested" if nested else "root", flush=True)


if __name__ == "__main__":
    if os.environ.get("COSET_TEST_OLD_HELPER"):
        isolated(lambda tmp: switch(tmp, legacy=True))
    isolated(switch)
    isolated(lambda tmp: switch(tmp, nested=True))
