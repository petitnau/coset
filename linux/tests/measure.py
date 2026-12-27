#!/usr/bin/env python3
"""Measure a cold open and 20 edits in visible passages in a generated paper."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from illustrated import illustrated
from paper import paper

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("build", nargs="?", type=Path, default=Path(".build/linux"))
parser.add_argument("--illustrated", action="store_true", help="Require incremental previews in a 15-page LLNCS paper")
parser.add_argument("--tour", action="store_true", help="Visit five passages including the TikZ appendix")
parser.add_argument("--idle", action="store_true", help="Let the checkpoint expire before returning to the first passage")
parser.add_argument("--single-source", action="store_true", help="Put the sections in main.tex")
parser.add_argument("--sections", type=int, help="Number of copies of the example section")
parser.add_argument("--detail", action="store_true", help="Print timings for each edit")
args = parser.parse_args()
if args.illustrated and (args.single_source or args.sections is not None):
    parser.error("The illustrated paper has a fixed layout")
if (args.tour or args.idle) and not args.illustrated:
    parser.error("--tour and --idle require --illustrated")
if args.sections is None:
    args.sections = 29
if not 3 <= args.sections <= 150:
    parser.error("Choose between 3 and 150 sections")
with tempfile.TemporaryDirectory(prefix="coset-measure-") as directory:
    fixture = Path(directory) / "Paper"
    if args.illustrated:
        illustrated(fixture)
    else:
        paper(fixture, args.sections, single_source=args.single_source)
    env = dict(os.environ, COSET_FIXTURE=str(fixture), COSET_BENCHMARK="1",
               COSET_BENCHMARK_ILLUSTRATED=str(int(args.illustrated)),
               COSET_BENCHMARK_TOUR=str(int(args.tour)), COSET_BENCHMARK_IDLE=str(int(args.idle)),
               COSET_BENCHMARK_SECTIONS=str(args.sections),
               COSET_BENCHMARK_SINGLE="1" if args.single_source else "0")
    if args.detail:
        env["COSET_BENCHMARK_DETAIL"] = "1"
    executable = "coset-check.exe" if os.name == "nt" else "coset-check"
    budget = 420 if args.illustrated else 180
    if os.name == "nt" and env.get("COSET_TEST_EMULATED") == "1":
        budget *= 5
        env.setdefault("QTEST_FUNCTION_TIMEOUT", str(budget * 1000))
    subprocess.run([args.build.resolve() / executable, "performance"], env=env, check=True, timeout=budget)
