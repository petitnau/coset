#!/usr/bin/env python3
"""Developer probe for the native page worker. Trusted fixture only.

Run after typeset/Native/build.sh. No paths or outside papers are accepted.
Compare the checkpoint with a full worker run and a clean system TeX run.
This probe launches TeX directly. The workspace tests cover the editor's
confined runner.
"""
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter
import hashlib
import select
import shutil
import struct
import subprocess as sp

from paper import paper

ROOT = Path(__file__).resolve().parents[2]
WORKER = ROOT / "typeset/.build/native/coset-tex"
ENGINE = ["-no-shell-escape", "-file-line-error", "-interaction=nonstopmode", "-halt-on-error"]
CONFIG = "/etc/texmf/web2c:/usr/share/texmf/web2c:/usr/share/texlive/texmf-dist/web2c"


def execute(argv, cwd, env):
    task = sp.run(argv, cwd=cwd, env=env, stdin=sp.DEVNULL, stdout=sp.PIPE,
                  stderr=sp.STDOUT, timeout=30)
    if task.returncode:
        raise RuntimeError(task.stdout[-1400:].decode(errors="replace"))
    return task.stdout


def reference(folder, env):
    tex = ["/usr/bin/pdflatex", *ENGINE, "-synctex=-1", "./main.tex"]
    execute(tex, folder, env)
    execute(["/usr/bin/bibtex", "main"], folder, env)
    execute(tex, folder, env)
    execute(tex, folder, env)


def result(channel):
    if not select.select([channel], [], [], 12)[0]:
        raise TimeoutError("Worker reply timed out")
    packet = channel.read(8)
    if len(packet) != 8:
        raise RuntimeError("The page worker exited during the fixture")
    return struct.unpack("<II", packet)


def render(folder, page):
    output = sp.check_output(["pdftoppm", "-r", "90", "-f", str(page), "-l", str(page),
                              "main.pdf"], cwd=folder, timeout=15)
    return hashlib.sha256(output).digest()


def text(folder):
    return sp.check_output(["pdftotext", "-layout", "main.pdf", "-"], cwd=folder, timeout=10)


def run(temp):
    env = dict(PATH="/usr/bin:/bin", HOME=str(temp), LC_ALL="C.UTF-8", TEXMFCNF=CONFIG,
               TEXMFROOT="/usr/share/texlive", MKTEXFMT="0", MKTEXPK="0", openin_any="p")
    # The worker may come from a different TeX Live year. Its format must
    # never replace the system's pdflatex.fmt.
    execute([WORKER, "-ini", "-progname=pdflatex", "-jobname=pdflatex", "-etex", *ENGINE,
             "pdflatex.ini"], temp, env)
    clean, seed, child = (temp / name for name in ("clean", "seed", "run"))
    paper(clean, 29)
    reference(clean, env)
    shutil.copytree(clean, seed)
    fmt = temp / "pdflatex.fmt"
    target = "sections/part-15.tex"
    original = (seed / target).read_text()
    offset = original.index(r"\begin{example}")
    mismatches = set()
    command = [WORKER, "-progname=pdflatex", "-fmt=" + str(fmt), *ENGINE, "-synctex=-1", "./main.tex"]
    process = sp.Popen(command, cwd=seed, env=dict(env, COSET_FOCUS=target,
                       COSET_OFFSET=str(len(original[:offset].encode()))), stdin=sp.PIPE, stdout=sp.PIPE)
    try:
        tag, prefix = result(process.stdout)
        if tag != 1:
            raise RuntimeError(f"Expected a checkpoint, got {tag} {prefix}")
        samples = []
        for n in range(7):
            modified = original.replace("Let $G=", "Let us take $G=" if n % 2 == 0 else "Take $G=")
            if child.exists():
                shutil.rmtree(child)
            start = perf_counter()
            # This deliberately works on ext4 without clonefile or reflinks.
            shutil.copytree(seed, child)
            (child / target).write_text(modified)
            process.stdin.write(struct.pack("<I", 65535))
            process.stdin.flush()
            tag, detail = result(process.stdout)
            samples.append((perf_counter() - start) * 1000)
            if (tag, detail) != (3, 0):
                raise RuntimeError(f"Worker rejected edit {n}: {tag} {detail}")
            if n < 2:
                (clean / target).write_text(modified)
                reference(clean, env)
                native = temp / f"full-{n}"
                shutil.copytree(clean, native)
                execute(command, native, env)
                actual, expected = text(child), text(clean)
                if actual != expected or actual != text(native):
                    raise RuntimeError("Worker and reference text or pagination differ")
                for page in range(1, expected.count(b"\f") + 1):
                    pixels = render(child, page)
                    if pixels != render(native, page):
                        raise RuntimeError(f"Checkpoint differs from a full worker build on page {page}")
                    if pixels != render(clean, page):
                        mismatches.add(page)
        print(f"{prefix} pages before edit, {text(child).count(bytes([12]))} pages in total")
        print("Verified both edits against system text and a full native build at 90 dpi")
        if mismatches:
            print(f"INCOMPATIBLE: {len(mismatches)} pages differ visually from system TeX. Keep the system compiler.")
        else:
            print("Both edits also match system TeX at 90 dpi.")
        print(f"Snapshot copy and checkpoint replay, median of 7: {median(samples):.1f} ms")
    finally:
        if process.poll() is None:
            process.stdin.write(bytes(4))
            process.stdin.flush()
            process.wait(timeout=10)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="coset-worker-") as directory:
        run(Path(directory))
