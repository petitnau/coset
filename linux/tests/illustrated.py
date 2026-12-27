"""Build a multi-file, 15-page typesetting workload with late TikZ figures."""
from pathlib import Path


def drawing(size):
    # Many distinct paths and nodes. Count TeX instructions, not PDF bytes.
    lines = [r"\begin{tikzpicture}[x=4.2mm,y=5mm,every node/.style={inner sep=.6pt,font=\tiny}]"]
    for i in range(size):
        x, y = i % 23, i // 23
        if i % 4:
            lines.append(fr"\draw[black!65,thin] ({x},{y}) -- ++(.65,.25);")
        else:
            lines.append(fr"\node[draw,circle,fill=white] at ({x},{y}) {{$p_{{{i % 7}}}$}};")
    return "\n".join([*lines, r"\end{tikzpicture}", ""])


def illustrated(root: Path):
    """Edit a text page before, between or after large illustrations."""
    root.mkdir(exist_ok=True, parents=True)

    def put(path, data):
        file = root / path
        file.parent.mkdir(exist_ok=True, parents=True)
        file.write_text(data, encoding="utf-8")

    put("config.tex", r"\newcommand{\N}{\mathbb N}" + "\n")
    put("preamble.tex", r"""\usepackage[T1]{fontenc}
\usepackage[utf8]{inputenc}
\usepackage{newtxtext}
\usepackage{amsmath,amssymb,mathtools}
\usepackage{newtxmath}
\usepackage{graphicx,booktabs,tabularx,float,tikz}
\usetikzlibrary{petri,arrows.meta,positioning,fit,backgrounds,shapes.symbols}
\usepackage{algorithm2e}
\usepackage{hyperref}
""")
    put("macros.tex", r"\newcommand{\orbit}[1]{G\cdot #1}" + "\n")
    put("references.bib", "@book{example,author={J. Example},title={Group Actions},year={2025},publisher={Test}}\n")
    master = [r"""\documentclass{llncs}
\input{config}
\input{preamble}
\input{macros}
\usepackage{placeins,fancyvrb}
\begin{document}"""]
    figures = {5: (95, 55), 6: (210,), 11: (426,), 12: (614,)}
    paragraph = r"""The stabilizer fixes the chosen vertex. Every other vertex lies on an orbit
whose size divides the order of the group. To count the vertices we choose a
representative for each orbit and record the cosets of its stabilizer.\par
"""
    for first, last in [(1, 1), (2, 4), (5, 6), (7, 9), (10, 10), (11, 15)]:
        path = f"sections/part-{first}.tex" if first < 11 else "appendices/details.tex"
        body = []
        for page in range(first, last + 1):
            if page != 1:
                body.append(r"\clearpage")
            if page == first:
                body.append(fr"\section{{Orbits and stabilizers {page}}}")
            if page == 1:
                body.append(r"For the conventions, see~\cite{example}.")
            if page == 10:
                body.append(r"\bibliographystyle{plain}" + "\n" + r"\bibliography{references}")
            if page in figures:
                for i, size in enumerate(figures[page]):
                    name = f"figures/graph-{page}-{i}.tex"
                    body.append(r"\noindent\input{" + name + r"}\par")
                    put(name, drawing(size))
            else:
                body.append(paragraph * 2)
            if page in (3, 5, 8, 12, 14):
                body.append(fr"\label{{bench:{page}}}")
                body.append(r"Let $G=\{g_1,\ldots,g_n\}$ act on a set $X$.")
            if page not in figures:
                body.append(r"\[ |\orbit{x}| = [G:G_x]. \]")
                body.append(paragraph * 3)
        master.append(r"\input{" + path + "}")
        put(path, "\n".join(body) + "\n")
    put("main.tex", "\n".join([*master, r"\end{document}", ""]))
