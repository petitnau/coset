#!/usr/bin/env python3
"""Exercise private whole-paper merges through real folder services and Git."""
from base64 import urlsafe_b64decode
from pathlib import Path
import os
from branches import Writer, repository
from checkout import git
from history import isolated, connect, edit, utf16, merged
import replicas as r


def preview(w, source, target):
    return w.request("previewMerge", **{"from": source, "to": target})


def arguments(plan, live=None, commits=None):
    a = {"from": plan["from"]["id"], "to": plan["to"]["id"],
         "token": plan["token"], "resolutions": live or {}}
    if commits is not None:
        a.update(gitToken=plan["git"]["token"], gitResolutions=commits)
    return a


def apply(w, plan, live=None, commits=None):
    result = w.request("mergeBranches", **arguments(plan, live, commits))
    assert "warning" not in result, result
    assert result["to"] == plan["to"]["id"]
    assert bool(result.get("commit")) == (commits is not None)
    return result


def writer(tmp, original, repo=False):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    path = tmp / "Paper"
    path.mkdir()
    (path / "main.tex").write_text(original)
    w = Writer(r.Client(path))
    w.request("flush")
    if repo:
        repository(w, "trunk")
        git(path, "config", "user.name", "Reviewer")
        git(path, "config", "user.email", "reviewer@example.invalid")
    return w


def set_source(w, text, commit=None):
    (w.path / "main.tex").write_text(text)
    r.import_reviewed(w, "main.tex")
    assert r.public_file(w.path) == text
    if commit:
        git(w.path, "commit", "-am", commit)
        return git(w.path, "rev-parse", "HEAD")


def unrelated(w):
    return (git(w.path, "rev-parse", "HEAD"), git(w.path, "ls-files", "-s"),
            git(w.path, "status", "--porcelain"), r.public_file(w.path))


def by_name(plan, layer="live"):
    return {f["path"]: f for f in plan[layer]["files"]}


def conflicts(file):
    return [p for p in file["parts"] if "key" in p]


def repeated(tmp):
    w = writer(tmp, "A\nB\nC\n")
    w.request("createBranch", name="proof")
    proof = w.active
    set_source(w, "A\nproof one\nC\n")
    w.choose("main")
    set_source(w, "A\nB\nmain one\n")
    p = preview(w, proof, "")
    assert not p["git"] and by_name(p)["main.tex"]["result"]["text"] == "A\nproof one\nmain one\n"
    original = r.public_file(w.path)
    before = w.request("status")["seq"]
    assert before == p["seq"] and r.public_file(w.path) == original
    r.denied(w, "mergeBranches", **arguments(p, {"made-up": {"choice": "theirs"}}))
    assert before == w.request("status")["seq"]
    done = apply(w, p)
    assert done["live"] and done["seq"] == before + 1 and w.active == ""
    assert r.public_file(w.path) == "A\nproof one\nmain one\n"
    mark = w.request("timeline", sessions=True)["versions"][0]
    assert mark["kind"] == "merge" and mark["name"] == "proof" and mark["count"] == 1 and mark["prior"], mark
    r.denied(w, "mergeBranches", **arguments(p))
    assert not preview(w, proof, "")["record"]
    w.choose("proof")
    set_source(w, "A\nproof two\nC\n")
    p = preview(w, proof, "")
    assert by_name(p)["main.tex"]["result"]["text"] == "A\nproof two\nmain one\n"
    assert not conflicts(by_name(p)["main.tex"])
    apply(w, p)
    assert w.active == proof and r.public_file(w.path) == "A\nproof two\nC\n"
    p = preview(w, "", proof)
    assert by_name(p)["main.tex"]["result"]["text"] == "A\nproof two\nmain one\n"
    apply(w, p)
    assert r.public_file(w.path) == "A\nproof two\nmain one\n"
    assert not preview(w, "", proof)["record"]
    w.request("createBranch", name="short")
    nested = w.active
    set_source(w, "short\nproof two\nmain one\n")
    p = preview(w, nested, "")
    assert by_name(p)["main.tex"]["result"]["text"] == "short\nproof two\nmain one\n"
    apply(w, p)
    w.choose("main")
    assert r.public_file(w.path) == "short\nproof two\nmain one\n"
    print("ok  Repeated edits, reverse and nested merges follow recorded ancestry without Git", flush=True)


def both(tmp, on_source):
    original = "A\none\nB\ntwo\nC\n"
    w = writer(tmp, original, True)
    w.request("createBranch", name="proof")
    proof = w.active
    s = set_source(w, "A\nproof\nB\ntwo\nC\n", "Proof")
    set_source(w, "A\nproof plus WIP\nB\ntwo\nC\n")
    w.choose("main")
    t = set_source(w, "A\none\nB\nmain\nC\n", "Conclusion")
    set_source(w, "A\none\nB\nmain plus WIP\nC\n")
    if on_source:
        w.choose("proof")
    before = unrelated(w)
    p = preview(w, proof, "")
    assert p["git"]["mode"] == "merge", p["git"]
    assert unrelated(w) == before
    assert p["git"]["source"] == "proof" and p["git"]["target"] == "trunk"
    assert by_name(p, "git")["main.tex"]["result"]["text"] == "A\nproof\nB\nmain\nC\n"
    paper = "A\nproof plus WIP\nB\nmain plus WIP\nC\n"
    assert by_name(p)["main.tex"]["result"]["text"] == paper
    assert git(w.path, "rev-parse", "trunk") == t
    done = apply(w, p, commits={})
    assert done["live"] and git(w.path, "rev-parse", "trunk") == done["commit"]
    assert git(w.path, "rev-parse", "proof") == s
    assert git(w.path, "show", "trunk:main.tex") == "A\nproof\nB\nmain\nC"
    assert git(w.path, "log", "-1", "--format=%P", "trunk") == t + " " + s
    if on_source:
        assert unrelated(w) == before
        w.choose("main")
    assert git(w.path, "branch", "--show-current") == "trunk"
    assert r.public_file(w.path) == paper
    assert git(w.path, "diff", "--cached") == ""
    assert "plus WIP" in git(w.path, "diff")
    assert not (w.path / ".git/index.lock").exists()
    assert preview(w, proof, "")["git"]["mode"] == "current"
    print("ok  True two-parent merge, unstaged overlays on both sides, initiated on",
          "source" if on_source else "destination", flush=True)


def conflicts_and_stale(tmp):
    w = writer(tmp, "base\ncontext\nsecond\n", True)
    w.request("createBranch", name="proof")
    proof = w.active
    s = set_source(w, "proof\ncontext\ntheirs\n", "Proof")
    w.choose("main")
    t = set_source(w, "main\ncontext\nours\n", "Main")
    p = preview(w, proof, "")
    assert p["git"]["mode"] == "merge", p["git"]
    live = conflicts(by_name(p)["main.tex"])
    commits = conflicts(by_name(p, "git")["main.tex"])
    assert live == commits and len(live) == 2
    answers = {live[0]["key"]: {"choice": "edit", "text": "joint\n"},
               live[1]["key"]: {"choice": "theirs"}}
    r.denied(w, "mergeBranches", **arguments(p))
    r.denied(w, "mergeBranches", **arguments(p, live=answers, commits={}))
    set_source(w, "main\nupdated\ngap\nours\n")
    r.denied(w, "mergeBranches", **arguments(p, live=answers, commits=answers))
    set_source(w, "main\ncontext\nours\n")
    p = preview(w, proof, "")
    git(w.path, "commit", "--allow-empty", "-m", "New tip")
    r.denied(w, "mergeBranches", **arguments(p, live=answers, commits=answers))
    p = preview(w, proof, "")
    (w.path / "private.bin").write_bytes(b"do not stage me")
    git(w.path, "add", "private.bin")
    r.denied(w, "mergeBranches", **arguments(p, live=answers, commits=answers))
    assert "private.bin" in git(w.path, "diff", "--cached", "--name-only")
    assert preview(w, proof, "")["git"]["mode"] == "unavailable"
    assert git(w.path, "rev-parse", "HEAD^") == t
    assert git(w.path, "rev-parse", "proof") == s
    assert r.public_file(w.path) == "main\ncontext\nours\n"
    apply(w, p, live=answers)
    assert r.public_file(w.path) == "joint\ncontext\ntheirs\n"
    assert "private.bin" in git(w.path, "diff", "--cached", "--name-only")
    git(w.path, "restore", "--staged", "--", "private.bin")
    p = preview(w, proof, "")
    assert not p["record"] and p["git"]["mode"] == "merge"
    alternate = dict(answers)
    alternate[live[0]["key"]] = {"choice": "ours"}
    result = apply(w, p, commits=alternate)
    assert not result["live"]
    assert git(w.path, "show", "HEAD:main.tex") == "main\ncontext\ntheirs"
    assert r.public_file(w.path) == "joint\ncontext\ntheirs\n"
    assert git(w.path, "diff", "--cached") == ""
    print("ok  Conflict decisions explicit in each layer, stale plans refused, staged files safe, Git can wait", flush=True)


def files_and_assets(tmp):
    w = writer(tmp, "Welcome\n")
    for path in ["proof.tex", "old.tex", "remove.tex"]:
        (w.path / path).write_text("begin\n")
    (w.path / "plot.pdf").write_bytes(b"old")
    r.import_reviewed(w, "proof.tex", "old.tex", "remove.tex", "plot.pdf")
    ids = {f["path"]: f["id"] for f in w.request("files")["files"]}
    w.request("createBranch", name="proof")
    branch = w.active
    w.request("rename", id=ids["proof.tex"], path="sections/proof.tex", seq=w.request("files")["seq"])
    for path in ["old.tex", "remove.tex"]:
        w.request("delete", id=ids[path], seq=w.request("files")["seq"])
    w.request("flush")
    (w.path / "plot.pdf").write_bytes(b"proof")
    (w.path / "refs.bib").write_text("@book{Lang}\n")
    (w.path / "new.tex").write_text("one")
    r.import_reviewed(w, "plot.pdf", "refs.bib", "new.tex")
    bibliography = next(f["id"] for f in w.request("files")["files"] if f["path"] == "refs.bib")
    w.choose("main")
    (w.path / "proof.tex").write_text("updated on main\n")
    (w.path / "old.tex").write_text("keep\n")
    (w.path / "new.tex").write_text("two")
    (w.path / "plot.pdf").write_bytes(b"main")
    r.import_reviewed(w, "proof.tex", "old.tex", "new.tex", "plot.pdf")
    p = preview(w, branch, "")
    f = by_name(p)
    assert f["sections/proof.tex"]["result"]["text"] == "updated on main\n"
    assert f["remove.tex"]["result"] is None
    h = f["plot.pdf"]["theirs"]["blob"]
    assert urlsafe_b64decode(w.request("mergeAsset", hash=h)["data"] + "==") == b"proof"
    choices = {f[path]["key"]: {"choice": side} for path, side in [
               ("old.tex", "ours"), ("new.tex", "theirs"), ("plot.pdf", "theirs")]}
    r.denied(w, "mergeBranches", **arguments(p))
    before = w.request("status")["seq"]
    done = apply(w, p, live=choices)
    assert done["seq"] == before + 1
    step = w.request("timeline", sessions=True)["versions"][0]
    assert step["kind"] == "merge" and step["fileCount"] >= 4
    assert (w.path / "sections/proof.tex").read_text() == "updated on main\n"
    assert not (w.path / "proof.tex").exists()
    assert not (w.path / "remove.tex").exists()
    assert (w.path / "old.tex").read_text() == "keep\n"
    assert (w.path / "new.tex").read_text() == "one"
    assert (w.path / "plot.pdf").read_bytes() == b"proof"
    assert (w.path / "refs.bib").read_text() == "@book{Lang}\n"
    assert next(f["id"] for f in w.request("files")["files"] if f["path"] == "refs.bib") == bibliography
    w.choose("proof")
    (w.path / "refs.bib").write_text("@book{Lang, year=2002}\n")
    r.import_reviewed(w, "refs.bib")
    w.choose("main")
    p = preview(w, branch, "")
    assert list(by_name(p)) == ["refs.bib"]
    apply(w, p)
    assert "2002" in (w.path / "refs.bib").read_text()
    print("ok  One history step for a rename, deletion, figure, same-name additions and bibliography", flush=True)


def fast_forward(tmp):
    w = writer(tmp, "base\n", True)
    w.request("createBranch", name="proof")
    proof = w.active
    s = set_source(w, "committed\n", "Latest proof")
    set_source(w, "working\n")
    w.choose("main")
    p = preview(w, proof, "")
    assert p["git"]["mode"] == "fastForward", p
    assert apply(w, p, commits={})["commit"] == s
    assert git(w.path, "rev-parse", "HEAD") == s
    assert git(w.path, "show", ":main.tex") == "committed"
    assert r.public_file(w.path) == "working\n"
    assert git(w.path, "diff", "--cached") == ""
    row = w.request("timeline", sessions=True)["versions"][0]
    r.denied(w, "revertMerge", version=row["version"], prior=row["version"])
    w.request("revertMerge", version=row["version"], prior=row["prior"])
    assert r.public_file(w.path) == "base\n" and git(w.path, "rev-parse", "HEAD") == s
    assert git(w.path, "show", ":main.tex") == "committed"
    r.denied(w, "revertMerge", version=row["version"], prior=row["prior"])
    assert w.request("timeline", sessions=True)["versions"][0]["kind"] == "restore"
    print("ok  Git fast-forward reuses the commit and preserves uncommitted text", flush=True)


def coauthors(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path = [tmp / letter for letter in "ab"]
    a_path.mkdir()
    b_path.mkdir()
    db = tmp / "server.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = Writer(connect(a_path, access["a"]))
    b = Writer(connect(b_path, access["b"]))
    original = "The field is quiet."
    merged([a, b], original)
    key = a.request("files")["files"][0]["id"]
    other = repository(b)
    a.request("createBranch", name="proof")
    proof = a.active
    edit(a, key, 0, "Lemma.\n")
    r.wait_for(lambda: "proof" in b.branches()
               and bool(preview(b, proof, "")["live"]["files"]), msg="proof edit delivered to the main folder")
    edit(b, key, utf16(original), "\nTheorem.")
    merged([a], "Lemma.\n" + original)
    merged([b], original + "\nTheorem.")
    r.wait_for(lambda: "proof" in b.branches())
    p = preview(a, proof, "")
    edit(b, key, utf16(original + "\nTheorem."), "\nMore.")
    merged([b], original + "\nTheorem.\nMore.")
    r.wait_for(lambda: preview(a, proof, "")["token"] != p["token"])
    r.denied(a, "mergeBranches", **arguments(p))
    p = preview(a, proof, "")
    assert p["git"] is None
    apply(a, p)
    merged([b], "Lemma.\n" + original + "\nTheorem.\nMore.")
    merged([a], "Lemma.\n" + original)
    assert b.active == "" and a.active == proof
    assert git(b.path, "rev-parse", "HEAD") == other and not git(b.path, "diff", "--cached")
    r.wait_for(lambda: b.request("timeline", sessions=True)["versions"][0]["kind"] == "merge")
    row = b.request("timeline", sessions=True)["versions"][0]
    assert row["uploader"] == "ada" and row["name"] == "proof", row
    p = preview(a, "", proof)
    apply(a, p)
    merged([a, b], "Lemma.\n" + original + "\nTheorem.\nMore.")
    edit(a, key, 0, "Another ")
    merged([a], "Another Lemma.\n" + original + "\nTheorem.\nMore.")
    r.wait_for(lambda: bool(preview(b, proof, "")["live"]["files"]))
    p = preview(b, proof, "")
    apply(b, p)
    merged([a, b], "Another Lemma.\n" + original + "\nTheorem.\nMore.")
    assert git(b.path, "rev-parse", "HEAD") == other and git(b.path, "branch", "--show-current") == "main"
    r.denied(b, "revertMerge", version=row["version"], prior=row["prior"])
    print("ok  Two writers, late edits, encrypted relay, reverse sync and independent Git checkouts", flush=True)


def binary_and_undo(tmp):
    w = writer(tmp, "A\n", True)
    figure = w.path / "figure.pdf"
    figure.write_bytes(b"\0base")
    r.import_reviewed(w, "figure.pdf")
    git(w.path, "add", "figure.pdf")
    git(w.path, "commit", "-m", "Figure")
    w.request("createBranch", name="proof")
    branch = w.active
    figure.write_bytes(b"\0proof")
    (w.path / "chapter.tex").write_text("Proof.\n")
    r.import_reviewed(w, "figure.pdf", "chapter.tex")
    git(w.path, "add", "figure.pdf", "chapter.tex")
    git(w.path, "commit", "-m", "Proof")
    w.choose("main")
    figure.write_bytes(b"\0main")
    r.import_reviewed(w, "figure.pdf")
    git(w.path, "commit", "-am", "Main")
    p = preview(w, branch, "")
    assert p["git"]["mode"] == "merge", p["git"]
    a = by_name(p)["figure.pdf"]
    b = by_name(p, "git")["figure.pdf"]
    args = {"from": branch, "to": "", "gitToken": p["git"]["token"], "hash": b["theirs"]["blob"]}
    image = w.request("mergeGitAsset", **args)
    assert urlsafe_b64decode(image["data"] + "==") == b"\0proof" and image["digest"] == a["theirs"]["blob"]
    r.denied(w, "mergeGitAsset", **dict(args, hash=git(w.path, "rev-parse", "HEAD:main.tex")))
    pending = Path(w.client.hello["projectState"]) / "Drafts" / branch / "Outbox" / "example.pending"
    pending.parent.mkdir(parents=True, exist_ok=True)
    pending.write_text("Test only")
    choices = {a["key"]: {"choice": "theirs"}}
    commits = {b["key"]: {"choice": "ours"}}
    r.denied(w, "mergeBranches", **arguments(p, choices, commits))
    assert figure.read_bytes() == b"\0main" and not (w.path / "chapter.tex").exists()
    pending.unlink()
    result = apply(w, p, live=choices, commits=commits)
    assert (w.path / "chapter.tex").read_text() == "Proof.\n"
    assert figure.read_bytes() == b"\0proof" and git(w.path, "show", ":figure.pdf") == "\0main"
    row = w.request("timeline", sessions=True)["versions"][0]
    w.request("revertMerge", version=row["version"], prior=row["prior"])
    assert not (w.path / "chapter.tex").exists() and figure.read_bytes() == b"\0main"
    assert git(w.path, "rev-parse", "HEAD") == result["commit"]
    assert git(w.path, "show", ":chapter.tex") == "Proof."
    print("ok  Committed figure preview, queued edits, independent binary choices and one-step paper revert", flush=True)


if __name__ == "__main__":
    isolated(repeated)
    isolated(lambda d: both(d, False))
    isolated(lambda d: both(d, True))
    isolated(conflicts_and_stale)
    isolated(files_and_assets)
    isolated(fast_forward)
    isolated(binary_and_undo)
    isolated(coauthors)
