"""EPUB books, checked in an emulated Kitty-graphics terminal.

Usage: python3 -I tests/test_epub.py zig-out/bin/fancy-cat
"""
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import ROWS, Viewer  # noqa: E402

BIN = os.path.abspath(sys.argv[1])
TEXT = ("Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod "
        "tempor incididunt ut labore et dolore magna aliqua. ") * 6
failures = []


def check(name, ok):
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)


def paragraphs(count):
    return f"<p>{TEXT}</p>" * count


def write_epub(path, appendices=0):
    """An EPUB 3 book whose outline nests Calibration under Methods."""
    chapters = [
        ("introduction", "Introduction",
         "<p>See <a href='methods.xhtml#calibration'>the calibration</a>.</p>" + paragraphs(8)),
        ("methods", "Methods",
         "<p>We measure quantum noise.</p>" + paragraphs(6) +
         "<h2 id='calibration'>Calibration</h2><p>Then quantum again.</p>" + paragraphs(6)),
        ("results", "Results", "<p>The results mention quantum once.</p>" + paragraphs(4)),
    ] + [(f"appendix{n}", f"Appendix {n}", paragraphs(4)) for n in range(1, appendices + 1)]
    outline = [(title, f"{name}.xhtml", []) for name, title, _ in chapters]
    outline[1][2].append(("Calibration", "methods.xhtml#calibration", []))

    order = 0

    def nav_points(entries):
        nonlocal order
        points = ""
        for title, href, children in entries:
            order += 1
            points += (f'<navPoint id="p{order}" playOrder="{order}"><navLabel><text>{title}</text>'
                       f'</navLabel><content src="{href}"/>{nav_points(children)}</navPoint>')
        return points

    def nav_list(entries):
        items = "".join(f'<li><a href="{href}">{title}</a>{nav_list(children) if children else ""}</li>'
                        for title, href, children in entries)
        return f"<ol>{items}</ol>"

    def xhtml(title, body, head=""):
        return ('<?xml version="1.0" encoding="utf-8"?>\n<!DOCTYPE html>\n'
                '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
                f"<head><title>{title}</title></head><body>{head}{body}</body></html>")

    uid = "urn:uuid:7d5c1f0e-3b2a-4c6d-9e8f-0a1b2c3d4e5f"
    manifest = "".join(f'<item id="{name}" href="{name}.xhtml" media-type="application/xhtml+xml"/>'
                       for name, _, _ in chapters)
    spine = "".join(f'<itemref idref="{name}"/>' for name, _, _ in chapters)
    files = {
        "META-INF/container.xml":
            '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>'
            "</rootfiles></container>",
        "OEBPS/content.opf":
            '<?xml version="1.0" encoding="utf-8"?>'
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">'
            f'<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">{uid}</dc:identifier>'
            "<dc:title>fancy-cat EPUB test</dc:title><dc:language>en</dc:language>"
            '<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>'
            '<manifest><item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
            f'<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{manifest}'
            f'</manifest><spine toc="ncx">{spine}</spine></package>',
        "OEBPS/toc.ncx":
            '<?xml version="1.0" encoding="utf-8"?>'
            '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">'
            f'<head><meta name="dtb:uid" content="{uid}"/></head>'
            f"<docTitle><text>fancy-cat EPUB test</text></docTitle><navMap>{nav_points(outline)}</navMap></ncx>",
        "OEBPS/nav.xhtml": xhtml("Contents", f'<nav epub:type="toc">{nav_list(outline)}</nav>'),
    }
    for name, title, body in chapters:
        files[f"OEBPS/{name}.xhtml"] = xhtml(title, body, f"<h1>{title}</h1>")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as book:
        # The mimetype entry goes first, uncompressed.
        book.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip")
        for name, content in files.items():
            book.writestr(name, content)


def page(v):
    for row in (ROWS - 1, ROWS - 2):
        match = re.fullmatch(r"P(\d+)/(\d+)", v.line(row).strip())
        if match:
            return int(match[1]), int(match[2])
    return 0, 0


def settle(v, seconds=3.0):
    """Waits for renders to finish."""
    frame = v.compose(None)
    deadline = time.time() + seconds
    while time.time() < deadline:
        v.pump(0.2)
        latest = v.compose(None)
        if latest == frame:
            break
        frame = latest
    return frame


def press(v, *keys):
    for key in keys:
        v.send(key, 0.3)
    return settle(v)


def ink(frame):
    """Counts near-black pixels: text, not the background."""
    return sum(1 for i in range(0, len(frame), 6) if max(frame[i:i + 3]) < 24)


def outline(v):
    """Outline titles and their page numbers."""
    entries = {}
    for row in range(ROWS):
        match = re.fullmatch(r"\s*[▸▾]?\s*(\S.*?)\s+(\d+)", v.line(row))
        if match:
            entries[match[1]] = int(match[2])
    return entries


with tempfile.TemporaryDirectory(prefix="fancy-cat-epub-test-") as directory:
    root = Path(directory)
    book = root / "book.epub"
    write_epub(book)
    config = root / "config/fancy-cat/config.json"
    config.parent.mkdir(parents=True)
    config.write_text(json.dumps({
        "StatusBar": {"enabled": True, "items": ["P<page>/<total_pages>"]},
        "FileMonitor": {"enabled": True, "latency": 0.03},
        "General": {"remember_page": False, "smooth_scroll": False},
    }))
    env = {"HOME": directory, "XDG_CONFIG_HOME": directory + "/config", "XDG_STATE_HOME": directory + "/state",
           "TMPDIR": directory, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "C.UTF-8"}

    v = Viewer(BIN, [str(book)], env)
    v.pump(2.0)
    first = settle(v)
    current, total = page(v)
    check("an EPUB opens on its first page", current == 1)
    check("its chapters fill several pages", total > 3)
    check("the page shows its text", ink(first) > 500)

    # l opens Methods in case MuPDF left it closed.
    press(v, "\t", "j", "l")
    listed = outline(v)
    check("the outline lists every chapter and section",
          list(listed) == ["Introduction", "Methods", "Calibration", "Results"])
    pages = [listed.get(title, 0) for title in ("Introduction", "Methods", "Calibration", "Results")]
    check("the outline gives each entry its page", pages[0] == 1 and pages == sorted(set(pages))
          and pages[-1] <= total)
    calibration = listed.get("Calibration", -1)
    via_outline = press(v, "j", "\r")
    outline_jump = page(v) == (calibration, total)
    check("Enter on a section jumps to its page", outline_jump)
    if page(v) == (0, 0):
        press(v, "\x1b")  # Close a stuck outline so later checks stand alone.

    press(v, "gg")
    press(v, "f")
    via_link = press(v, "1")
    link_jump = page(v) == (calibration, total)
    check("a link hint follows the link into the next chapter", link_jump)
    check("the outline and the link show the section at the same place",
          outline_jump and link_jump and via_link == via_outline)
    press(v, "\x0f")
    check("Ctrl+o returns from the link", page(v) == (1, total))

    press(v, "/")
    press(v, "quantum\r")
    hits = [page(v)[0]]
    for _ in range(2):
        press(v, "n")
        hits.append(page(v)[0])
    check("search finds the first match at the start of Methods", hits[0] == listed.get("Methods"))
    check("n finds the match after the Calibration heading",
          listed.get("Methods", 0) < hits[1] < listed.get("Results", 0))
    check("n finds the match at the start of Results", hits[2] == listed.get("Results"))

    staged = root / "staged.epub"
    write_epub(staged, appendices=2)
    os.replace(staged, book)
    deadline = time.time() + 5
    while page(v)[1] == total and time.time() < deadline:
        v.pump(0.1)
    check("replacing the book reloads it with its new pages", page(v)[1] > total)

    v.send("q")
    check("quits cleanly", v.wait_exit() == 0)
    check("no panic", not any(n in bytes(v.raw) for n in (b"panic", b"Segmentation")))
    check("no temporary copy of the book is left", not list(root.glob("fancy-cat-*")))

    upper = root / "BOOK.EPUB"
    shutil.copyfile(book, upper)
    v = Viewer(BIN, [str(upper)], env)
    v.pump(1.5)
    check("an upper-case extension opens too", page(v)[0] == 1)
    v.send("q")
    check("quits cleanly", v.wait_exit() == 0)

    notes = root / "notes.txt"
    shutil.copyfile(book, notes)
    v = Viewer(BIN, [str(notes)], env)
    v.wait_exit()
    check("other extensions are still refused", b"UnsupportedFileFormat" in bytes(v.raw))

sys.exit(1 if failures else 0)
