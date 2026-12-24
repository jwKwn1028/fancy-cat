"""Every page jump is drawn whole, even when the render thread is slow to wake.

The viewer shares one crowded core with busy loops, so its threads often wake
late. A lost wake-up leaves the old page on screen until another key is pressed.

Usage: python3 -I tests/test_render.py zig-out/bin/fancy-cat
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import ROWS, XPIX, YPIX, Viewer  # noqa: E402

BIN = os.path.abspath(sys.argv[1])
PDF = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "test.pdf")
JUMPS = 60
CELL_HEIGHT = YPIX // ROWS
VIEW = YPIX - CELL_HEIGHT  # all but the status bar


def complete(viewer):
    """Whether full-width strips cover every line of the view."""
    lines = set()
    for row, _, _, offset, _, _, width, height in viewer.placements.values():
        if width == XPIX:
            top = row * CELL_HEIGHT + offset
            lines.update(range(top, top + height))
    return lines.issuperset(range(VIEW))


def wait_until(viewer, condition, seconds):
    deadline = time.time() + seconds
    while not condition():
        if time.time() > deadline:
            return False
        viewer.pump(0.01)
    return True


def reference(viewer, previous=None):
    """The next whole view that differs from `previous`, or None."""
    if not wait_until(viewer, lambda: complete(viewer) and viewer.compose(None) != previous, 10):
        return None
    viewer.pump(0.3)
    return viewer.compose(None)


# Run the cleanup below when a time limit stops this test.
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
pin = hasattr(os, "sched_setaffinity")  # macOS has none; there the core is not crowded.
cores = os.sched_getaffinity(0) if pin else set()
missed, busy = 0, []
with tempfile.TemporaryDirectory(prefix="fancy-cat-test-") as home:
    os.makedirs(os.path.join(home, "config/fancy-cat"))
    with open(os.path.join(home, "config/fancy-cat/config.json"), "w") as f:
        # Without a cache, every jump has to render.
        json.dump({"FileMonitor": {"enabled": False}, "Cache": {"enabled": False},
                   "General": {"remember_page": False}}, f)
    env = {"HOME": home, "XDG_CONFIG_HOME": home + "/config", "XDG_STATE_HOME": home + "/state",
           "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "C.UTF-8"}
    try:
        # The viewer and the loops inherit this core.
        if pin:
            os.sched_setaffinity(0, {min(cores)})
        v = Viewer(BIN, [PDF], env)

        # Both pages, drawn before the core gets busy.
        first = reference(v)
        v.send("2J", 0)
        third = reference(v, first)
        v.send("2K", 0)
        whole = None not in (first, third) and wait_until(v, lambda: v.compose(None) == first, 10)

        for _ in range(4 if pin and whole else 0):
            # The CPU limit ends a loop even if this test is killed outright.
            busy.append(subprocess.Popen(["sh", "-c", "ulimit -t 30; while :; do :; done"]))
        if pin:
            os.sched_setaffinity(0, cores)
        for i in range(JUMPS if whole else 0):
            page = first if i % 2 else third
            v.send("2K" if i % 2 else "2J", 0.01)
            if not wait_until(v, lambda: v.compose(None) == page, 3):
                missed += 1
                if missed == 3:
                    break
    finally:
        for process in busy:
            process.kill()
            process.wait()
    v.send("q", 0)
    exited = v.wait_exit() == 0

ok = whole and missed == 0 and exited
print(("ok   " if ok else "FAIL ") + "every page jump is drawn whole on a busy core "
      + (f"({missed} missed)" if whole else "(the view was incomplete before it got busy)"))
sys.exit(0 if ok else 1)
