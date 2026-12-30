<h1>
<p align="center">
  📑
  <br>fancy-cat
</h1>
  <p align="center">
    PDF viewer for terminals using the Kitty image protocol
    <br />
  </p>
</p>

> [!NOTE]
> This is a modified version of [fancy-cat](https://github.com/freref/fancy-cat)
> by [freref](https://github.com/freref) and its contributors, based on release
> 0.6.0 and last modified on 2026-12-24. It adds Zathura-like keys, continuous
> scrolling, background reloads, tmux support under Ghostty, and EPUB. All
> credit for fancy-cat itself goes to the original authors.

![fancy-cat showing a PDF in a terminal: zooming, scrolling, the table of contents, search, marks, link hints, two-page spreads and recoloring](docs/demo.gif)

```sh
fancy-cat <path-to-pdf-or-epub> <optional-page-number>
```

**Documentation:** [Keys and commands](docs/commands.md) · [Configuration](docs/config.md)

## Live preview

[hxp](https://github.com/jwKwn1028/hxp) edits Markdown, LaTeX or Typst with
fancy-cat beside the editor. [Other editors](docs/commands.md#editor-preview-integration)
can connect the same way.

![An hxp session in tmux: Helix on the left, fancy-cat on the right, jumping between source and PDF and reloading on save](docs/hxp.gif)

## Build

This version must be built from source. It needs Zig `0.15.2` and a terminal
with the Kitty image protocol, such as Kitty, Ghostty or WezTerm.

```sh
git submodule update --init --recursive
zig build --release=small
mv zig-out/bin/fancy-cat ~/.local/bin/  # macOS: /usr/local/bin/
```

If the build fails with `LLVM ERROR: Do not know how to expand the result of
this operator!`, add `-Dcpu="skylake"`
([known issue](https://github.com/freref/fancy-cat/issues/18)).

## Tests

These need [Typst](https://typst.app), `pdflatex`, `synctex` and tmux:

```sh
zig build test
typst compile tests/fixtures/test.typ
for suite in tests/test_*.py; do
  python3 -I "$suite" zig-out/bin/fancy-cat || break
done
```

## License

[AGPL-3.0-or-later](LICENSE), like the original. Contributions are welcome.
