#!/usr/bin/env python3
"""Preserve the documented Linux command after sharing the desktop feed writer."""
from pathlib import Path
import runpy

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).with_name("desktop-update.py")), run_name="__main__")
