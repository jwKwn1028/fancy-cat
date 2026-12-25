"""Recoloring that leaves pictures alone, also on tiles that a picture does not reach.

A page zoomed past the widest strip is drawn in columns. A picture in the first
column lies wholly left of the next one, whose pixels must still be recolored.

Usage: python3 -I tests/test_recolor.py zig-out/bin/fancy-cat
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import ROWS, XPIX, YPIX, Viewer, write_png  # noqa: E402

BIN = os.path.abspath(sys.argv[1])
VIEW = YPIX - YPIX // ROWS  # all but the status bar
WHITE, PAPER, PICTURE = b"\xff\xff\xff", bytes.fromhex("1a1b26"), bytes((40, 180, 90))
SOURCE = """#set page(width: 16cm, height: 10cm, margin: 0pt)
#place(dx: 5mm, dy: 5mm, image("picture.png", width: 40mm, height: 90mm, fit: "stretch"))
"""
failures = []


def check(name, ok):
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)


def share(viewer, color):
    """The part of the view that has exactly this color."""
    canvas = viewer.compose(None)[:XPIX * VIEW * 3]
    return sum(canvas[i:i + 3] == color for i in range(0, len(canvas), 3)) / (XPIX * VIEW)


with tempfile.TemporaryDirectory(prefix="fancy-cat-test-") as directory:
    root = Path(directory)
    write_png(root / "picture.png", 8, 8, PICTURE * 64)
    (root / "page.typ").write_text(SOURCE)
    subprocess.run(["typst", "compile", str(root / "page.typ")], check=True)
    config = root / "config/fancy-cat/config.json"
    config.parent.mkdir(parents=True)
    config.write_text(json.dumps({
        "FileMonitor": {"enabled": False},
        "General": {"remember_page": False, "colorize": True, "white": "#1a1b26", "black": "#c8d3f5",
                    "recolor_keephue": True, "recolor_reverse_video": True}}))
    env = {"HOME": directory, "XDG_CONFIG_HOME": directory + "/config", "XDG_STATE_HOME": directory + "/state",
           "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "C.UTF-8"}
    v = Viewer(BIN, [str(root / "page.pdf")], env)
    v.pump(2)
    check("the picture keeps its colors", 0.15 < share(v, PICTURE) < 0.3)
    check("the page around it is recolored", share(v, PAPER) > 0.65 and share(v, WHITE) == 0)

    # 1.25 ** 8 of the fitted width is 5960 pixels, in 2048-pixel columns. The view keeps its center.
    for _ in range(8):
        v.send("+", 0.15)
    v.pump(1.5)
    check("a column right of the picture is recolored", share(v, PAPER) == 1)
    v.send("q", 0)
    check("quits cleanly", v.wait_exit() == 0)

sys.exit(1 if failures else 0)
