"""Links to nearby PDFs.

Usage: python3 -I tests/test_links.py zig-out/bin/fancy-cat
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import ROWS, Viewer  # noqa: E402

BIN = str(Path(sys.argv[1]).resolve())
FIXTURE = Path(__file__).resolve().parent / "fixtures/test.pdf"
ODD = "It's $(touch pwned) \"#1: a;b.pdf"
# Link, file or notice, page.
LINKS = [
    (r"\href{sub/paper.pdf}", "sub/paper.pdf", "1"),
    (r"\href[page=4]{sub/paper.pdf}", "sub/paper.pdf", "4"),
    (r"\href[page=99]{sub/paper.pdf}", "sub/paper.pdf", None),
    (r"\href{run:sub/paper.pdf}", "sub/paper.pdf", "1"),
    (r"\href{sub/odd.PDF}", "sub/odd.PDF", None),
    (r"\href{sub/Part 1: Intro.pdf}", "sub/Part 1: Intro.pdf", None),
    (r"\href{sub/text.pdf}", "not a readable PDF", None),
    (r"\href{sub/html.pdf}", "not a readable PDF", None),
    (r"\href{sub/svg.pdf}", "not a readable PDF", None),
    (r"\href{sub/escape.pdf}", "outside this document's folder", None),
    (r"\href{../outside.pdf}", "outside this document's folder", None),
    (r"\href{/etc/absolute.pdf}", "Only HTTP, HTTPS, mailto and nearby PDF links", None),
]


def follow(root, document, count, terminal, ssh=""):
    """Each link's opener command, or its notice."""
    log = root / "log"
    env = {"HOME": str(root), "XDG_CONFIG_HOME": str(root / "config"), "XDG_STATE_HOME": str(root / "state"),
           "PATH": f"{root / 'bin'}:/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "C.UTF-8",
           "TERM_PROGRAM": terminal, "SSH_CONNECTION": ssh, "LOG": str(log)}
    viewer = Viewer(BIN, [str(document)], env)
    viewer.pump(1.5)
    results = []
    for number in range(1, count + 1):
        log.write_text("")
        # Enter ends an ambiguous number.
        viewer.send(f"f{number}" + ("\r" if number * 10 <= count else ""), 0.4)
        results.append(log.read_text().split("\0")[:-1] or viewer.line(ROWS - 1))
        viewer.send("\x1b", 0.1)
    viewer.send("q", 0)
    assert viewer.wait_exit() == 0, "clean exit"
    os.close(viewer.fd)
    return results


with tempfile.TemporaryDirectory(prefix="fancy-cat-links-") as directory:
    root = Path(directory).resolve()
    folder = root / "documents"
    (folder / "sub").mkdir(parents=True)
    for name in ("sub/paper.pdf", "sub/odd.PDF", "sub/Part 1: Intro.pdf", "../outside.pdf", f"sub/{ODD}"):
        shutil.copyfile(FIXTURE, folder / name)
    (folder / "sub/text.pdf").write_text("not a PDF")
    (folder / "sub/html.pdf").write_text("<!doctype html><html><body>not a PDF</body></html>")
    (folder / "sub/svg.pdf").write_text('<svg xmlns="http://www.w3.org/2000/svg" width="9" height="9"/>')
    (folder / "sub/escape.pdf").symlink_to(root / "outside.pdf")
    config = root / "config/fancy-cat/config.json"
    config.parent.mkdir(parents=True)
    config.write_text(json.dumps({"StatusBar": {"enabled": True, "items": ["P<page>"]},
                                  "FileMonitor": {"enabled": False}, "General": {"remember_page": False}}))
    (root / "bin").mkdir()
    for name in ("xdg-open", "ghostty"):
        opener = root / "bin" / name
        opener.write_text(f'#!/bin/sh\nprintf "%s\\0" {name} "$@" >> "$LOG"\n')
        opener.chmod(0o755)

    (folder / "latex.tex").write_text(
        "\\documentclass{article}\\usepackage[hidelinks]{hyperref}\\begin{document}\\noindent\n"
        + "\\\\\n".join(link + "{link}" for link, _, _ in LINKS) + "\n\\end{document}\n")
    subprocess.run(["pdflatex", "-interaction=batchmode", "latex.tex"], cwd=folder, check=True, stdout=subprocess.DEVNULL)
    for terminal in ("", "ghostty"):
        for (link, target, page), got in zip(LINKS, follow(root, folder / "latex.pdf", len(LINKS), terminal)):
            if not (folder / target).is_file():
                assert target in got, (link, got)
                continue
            path = str(folder / target)
            want = ["ghostty", "+new-tab", "-e", BIN, path] + ([page] if page else []) if terminal else ["xdg-open", path]
            assert got == want, (link, got, want)

    # Percent-encoded, as in Typst.
    encoded = "".join(char if char.isalnum() or char == "." else f"%{ord(char):02X}" for char in ODD)
    (folder / "typst.typ").write_text(f'#link("sub/{encoded}")[link]\n')
    subprocess.run(["typst", "compile", "typst.typ"], cwd=folder, check=True)
    assert follow(root, folder / "typst.pdf", 1, "ghostty") == [["ghostty", "+new-tab", "-e", BIN, str(folder / "sub" / ODD)]]

    # No tab over SSH.
    default = [["xdg-open", str(folder / "sub" / ODD)]]
    assert follow(root, folder / "typst.pdf", 1, "ghostty", ssh="10.0.0.1 1 10.0.0.2 22") == default

    # Ghostty without +new-tab.
    (root / "bin/ghostty").write_text("#!/bin/sh\nexit 1\n")
    assert follow(root, folder / "typst.pdf", 1, "ghostty") == default
    assert not list(root.rglob("pwned")), "a file name ran as a command"

print("PASS: LaTeX and Typst links, linked pages, odd names, refused links, Ghostty tabs and the default viewer")
