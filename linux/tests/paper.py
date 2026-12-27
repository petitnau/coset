"""Build an expanded copy of the bundled paper. No network or personal documents."""
from pathlib import Path
import re
import shutil

DEMO = Path(__file__).resolve().parents[2] / "demo"


def paper(root, copies, single_source=False):
    shutil.copytree(DEMO, root)
    main = root / "main.tex"
    body = main.read_text()
    template = (root / "sections/counting.tex").read_text()
    parts = []
    for n in range(1, copies + 1):
        content = re.sub(r"\\(?:label|ref)\{(?!cor:partition)([^{}]+)\}",
                         lambda m: m[0][:-1] + f"-{n}" + "}", template)
        if single_source:
            parts.append(content)
            continue
        part = f"sections/part-{n}.tex"
        (root / part).write_text(content)
        parts.append(r"\clearpage\input{" + part + "}")
    main.write_text(body.replace(r"\input{sections/counting}", "\n".join(parts)))
    (root / "sections/counting.tex").unlink()
