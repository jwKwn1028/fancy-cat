# Configuration

On startup, fancy-cat looks for a configuration file in the following locations:

**Primary**

```
$XDG_CONFIG_HOME/fancy-cat/config.json
```

**Fallback**

```
$HOME/.config/fancy-cat/config.json
```

**Legacy**

```
$HOME/.fancy-cat
```

If no configuration file is found in any of these locations, fancy-cat creates an empty configuration file in the primary or fallback location.

## Defaults

Only the options you want to change need to be in the file. An option with an
invalid value keeps its default, and a file that is not valid JSON is ignored.
These are the defaults; the default keys are listed under [Key Map](#key-map):

```json
{
  "FileMonitor": {
    "enabled": true,
    "latency": 0.1,
    "reload_indicator_duration": 1.0
  },
  "General": {
    "colorize": false,
    "white": "#000000",
    "black": "#ffffff",
    "recolor_keephue": false,
    "recolor_reverse_video": false,
    "size": 1.0,
    "zoom_step": 1.25,
    "zoom_mult": 2.0,
    "zoom_min": 1.0,
    "scroll_step": 100.0,
    "scroll_mult": 10.0,
    "wheel_step": 24,
    "smooth_scroll": false,
    "page_gap": 8,
    "first_page_column": 2,
    "trim_margins": false,
    "trim_padding": 10,
    "incremental_search": false,
    "remember_page": true,
    "detect_dpi": true,
    "dpi": 96.0,
    "retry_delay": 0.2,
    "timeout": 5.0,
    "history": 1000,
    "progress_bar": false
  },
  "StatusBar": {
    "enabled": true,
    "style": { "bg": "#000000", "fg": "#ffffff" },
    "items": [
      " ",
      { "view": { "text": "VIS" }, "command": { "text": "CMD" } },
      "   <path> ",
      { "idle": { "text": " " }, "reload": { "text": "*" }, "watching": { "text": " " } },
      "<separator><page>:<total_pages> "
    ]
  },
  "Cache": {
    "enabled": true,
    "memory_mb": 192
  }
}
```

The rest of this reference provides detailed explanations for each configuration section. 

## Contents

- [Mouse](#mouse)
- [Live Preview](#live-preview)
- [Key Map](#key-map)
  - [Keybindings](#keybindings)
    - [Keys](#keys)
    - [Modifiers](#modifiers)
- [Maps](#maps)
- [File Monitor](#file-monitor)
- [General](#general)
  - [Color](#color)
  - [History](#history)
- [Status Bar](#status-bar)
  - [Style](#style)
    - [Underline](#underline)
  - [Items](#items)
    - [Plain Items](#plain-items)
    - [Styled Items](#styled-items)
    - [Mode-aware Items](#mode-aware-items)
     - [Reload-aware Items](#reload-aware-items)
- [Cache](#cache)

---

## Mouse

Click a link to follow it. A left drag from text highlights a range on the
starting page and copies it to the clipboard on release. Double-click a word
to select and copy it. The selection stays visible until another left press,
Escape, or a document reload. The terminal must allow OSC 52 clipboard writes.

Links to PDFs in or below the document's folder open in a tmux split, a Ghostty
(1.4+) tab, or the default viewer.

A left drag from blank space pans the view. Shift+wheel pans horizontally and
Ctrl+wheel zooms. Ctrl+click runs inverse search on release. Ctrl+L runs the
`inverse_search` action at the last pointer position over a page, or at the view
centre. If the centre is in a spread's gutter, it uses the nearest point on the
current page. Remap it with `KeyMap.inverse_search` (default `<C-l>`).

`--inverse-search PROGRAM` receives a `FILE:LINE:COL` argument. By default the
position comes from SyncTeX. With `--inverse-search-resolver PROGRAM`, the resolver
receives `PDF PAGE X Y TEXT` (1-based page, PDF coordinates and the nearest rendered
line), and prints a single `FILE:LINE:COL` location. This supports hxp's Typst prose
lookup. Exit codes 3, 4, 5 and 6 report no matching text, ambiguous text, a missing
live session and no SyncTeX location; any other failure shows
`InverseSourceLookupFailed`. No editor callback runs after a failed lookup.

In tmux, allow Ctrl+click through to mouse-aware applications:

```tmux
bind -n C-MouseDown1Pane if -F -t = '#{mouse_any_flag}' { send-keys -M } { swap-pane -s @ }
```

A hidden split can come back blank; SIGWINCH resends its images:

```tmux
set -g @fancy_cat_refresh 'for t in $(tmux list-panes -t "#{window_id}" -F "##{s|^/dev/||:pane_tty}"); do pkill -WINCH -x -t "$t" fancy-cat; done; true'
set-hook -g session-window-changed { run-shell -b '#{E:@fancy_cat_refresh}' }
set-hook -g client-attached { run-shell -b '#{E:@fancy_cat_refresh}' }
set-hook -g client-session-changed { run-shell -b '#{E:@fancy_cat_refresh}' }
set-hook -g after-resize-pane { run-shell -b '#{E:@fancy_cat_refresh}' }
```

## Live Preview

`--listen SOCKET` accepts navigation from hxp or another local editor:

```sh
fancy-cat --remote SOCKET goto-page PAGE [TEXT]
fancy-cat --remote SOCKET forward-search ABSOLUTE_SOURCE LINE [COLUMN]
```

Queued requests use the latest destination. With `FileMonitor.enabled`, a request
received while the PDF is changing waits for the background reload. A failed
reload discards the pending request after `General.timeout` and keeps the last
good document visible. Page-size changes preserve fit-width or fit-page mode;
manual zoom stays at the chosen scale.
Text focus also centres the target correctly when the last page is shorter than
the preview pane, as with slides in a narrow tmux split.

## Key Map

The `KeyMap` section binds keys to actions. The keys inside the table of contents
and for typing a link number are fixed.

| Action | Default | Description |
| :--- | :--- | :--- |
| `next` | `J`, `<PageDown>` | Next page |
| `prev` | `K`, `<PageUp>` | Previous page |
| `first_page` | `gg`, `<Home>` | First page, or page *N* with a count |
| `last_page` | `G`, `<End>` | End of the document, or page *N* with a count |
| `scroll_up` | `k` | Scroll up by `scroll_step` |
| `scroll_up_mult` | none | Scroll up by `scroll_step` × `scroll_mult` |
| `scroll_down` | `j` | Scroll down by `scroll_step` |
| `scroll_down_mult` | none | Scroll down by `scroll_step` × `scroll_mult` |
| `scroll_left` | `h` | Scroll left by `scroll_step` |
| `scroll_left_mult` | none | Scroll left by `scroll_step` × `scroll_mult` |
| `scroll_right` | `l` | Scroll right by `scroll_step` |
| `scroll_right_mult` | none | Scroll right by `scroll_step` × `scroll_mult` |
| `half_up` | `<C-u>` | Scroll up half a view |
| `half_down` | `<C-d>` | Scroll down half a view |
| `half_left` | `<C-t>` | Scroll left half a view |
| `half_right` | `<C-y>` | Scroll right half a view |
| `full_up` | `<C-b>`, `<S-Space>` | Scroll up a full view |
| `full_down` | `<C-f>`, `<Space>` | Scroll down a full view |
| `full_left` | `t` | Scroll left a full view |
| `full_right` | `y` | Scroll right a full view |
| `page_top` | `H` | Top of the current page |
| `page_bottom` | `L` | Bottom of the current page |
| `snap_to_page` | `P` | Top left of the current page |
| `jump_back` | `<C-o>` | Position before the last jump |
| `jump_forward` | `<C-i>` | Undo `jump_back` |
| `mark_set` | `m` | Set the mark named by the next letter |
| `mark_jump` | `'` | Go to the mark named by the next letter |
| `zoom_in` | `+` | Zoom in by `zoom_step` |
| `zoom_in_mult` | `<A-+>` | Zoom in by `zoom_step` × `zoom_mult` |
| `zoom_out` | `-` | Zoom out by `zoom_step` |
| `zoom_out_mult` | `<A-->` | Zoom out by `zoom_step` × `zoom_mult` |
| `width_mode` | `s` | Fit the page width |
| `best_fit` | `a` | Fit the whole page |
| `dual_page` | `d` | Toggle two-page spreads |
| `cycle_first_column` | `D` | Switch `first_page_column` between 1 and 2 |
| `rotate` | `r` | Rotate clockwise |
| `search_forward` | `/` | Search forward |
| `search_backward` | `?` | Search backward |
| `search_next` | `n` | Next match |
| `search_prev` | `N` | Previous match |
| `index` | `<Tab>` | Table of contents |
| `follow_link` | `f` | Follow a link by its number |
| `display_link` | `F` | Show a link's target |
| `copy_link` | `c` | Copy a link's target |
| `reload` | `R` | Reload the document |
| `inverse_search` | `<C-l>` | Open the source at the pointer |
| `copy_path` | `Y` | Copy the file path |
| `trim_margins` | none | Toggle `trim_margins` |
| `colorize` | `<C-r>` | Toggle recoloring |
| `quit` | `q` | Quit (`Ctrl+c` always quits) |
| `full_screen` | `<C-n>` | Toggle the status bar |
| `enter_command_mode` | `:` | Open the command line |
| `exit_command_mode` | `<Esc>` | Close the command line or search prompt |
| `execute_command` | `<Enter>` | Run the command or search |
| `history_back` | `<Up>` | Previous command in history |
| `history_forward` | `<Down>` | Next command in history |

### Keybindings

A binding is a string in Zathura's notation, a key object, or a list of up to
four of either. An empty list unbinds the action:

```json
{
  "KeyMap": {
    "first_page": "gg",
    "half_down": ["<C-d>", "<S-Down>"],
    "reload": { "key": "r", "modifiers": ["alt"] },
    "copy_path": []
  }
}
```

In the string form, plain characters stand for themselves, and capitals mean
Shift. Up to four keys can follow each other, as in `gg`. Named keys and
modifiers go in angle brackets: `<Tab>`, `<C-d>`, `<A-+>`, `<S-Space>`. The
prefixes are `C-` (Ctrl), `A-` or `M-` (Alt), `S-` (Shift) and `D-` (Super).

A key object holds one key:

| Property | Type | Description |
| :--- | :--- | :--- |
| `key` | [Key](#keys) | The key that triggers the action |
| `modifiers` (optional) | [Modifiers](#modifiers) | Other keys that must be held down to trigger the action |

#### Keys

The `key` property can be set to either a single character (like `a`, `1`, or `:`) or one of the following keys:

| Key | Description |
| :--- | :--- |
| `escape` | Escape key |
| `enter` | Enter (Return) key |
| `space` | Space bar |
| `tab` | Tab key |
| `backspace` | Backspace key |
| `delete` | Delete key |
| `insert` | Insert key |
| `home` | Home key |
| `end` | End key |
| `page_up` | Page Up key |
| `page_down` | Page Down key |
| `up` | Up arrow key |
| `down` | Down arrow key |
| `left` | Left arrow key |
| `right` | Right arrow key |
| `f1`–`f12` | Function keys |

> [!NOTE]
> This reference includes the most commonly used keys. The [complete list](https://github.com/rockorager/libvaxis/blob/main/src/Key.zig) is more extensive, though support may vary by terminal or keyboard.

#### Modifiers

The `modifiers` property can be set to an array that includes any combination of the following keys:

| Modifier | Description |
| :--- | :--- |
| `shift` | Shift key |
| `alt` | Alt (Option) key |
| `ctrl` | Control key |
| `super` | Super (Windows or Command) key |
| `hyper` | An advanced modifier key |
| `meta` | Another advanced modifier key |
| `caps_lock` | Caps Lock key |
| `num_lock` | Num Lock key |

---

## Maps

The `Maps` section binds keys, in the string form above, to
[commands](commands.md#commands) written without the leading `:`. Maps work in
view mode and take precedence over `KeyMap`:

```json
{
  "Maps": {
    "gz": "exec zathura \"$FILE\"",
    "<C-p>": "100%"
  }
}
```

---

## File Monitor

The `FileMonitor` section controls the automatic reloading feature, useful for live previews.

| Property | Type | Description |
| :--- | :--- | :--- |
| `enabled` | Boolean | Enables file change detection and automatic reloading |
| `latency` | Float (seconds) | The time interval between checking for changes (at least `0.01`) |
| `reload_indicator_duration` | Float (seconds) | How long the reload indicator remains visible (`0.0` disables it) |

---

## General

The `General` section includes various display and timing settings.

| Property | Type | Description |
| :--- | :--- | :--- |
| `colorize` | Boolean | Recolor pages on startup |
| `white` | [Color](#color) | Replacement color for white |
| `black` | [Color](#color) | Replacement color for black |
| `recolor_keephue` | Boolean | Keep each color's hue when recoloring |
| `recolor_reverse_video` | Boolean | Leave pictures unchanged when recoloring (needs `recolor_keephue`) |
| `size` | Float | Multiplier on the fitted zoom (`1.0` fits exactly) |
| `zoom_step` | Float | Zoom multiplier per keystroke |
| `zoom_mult` | Float | Extra multiplier for `zoom_in_mult` and `zoom_out_mult` |
| `zoom_min` | Float | Lowest zoom, in pixels per PDF point |
| `scroll_step` | Float (pixels) | Distance per scroll keystroke |
| `scroll_mult` | Float | Extra multiplier for the `scroll_*_mult` actions |
| `wheel_step` | Float (pixels) | Distance per mouse wheel event; terminals send several per notch |
| `smooth_scroll` | Boolean | Animate vertical scroll keys and wheel input over three frames |
| `page_gap` | Float (pixels) | Gap between pages, rounded to whole rows in tmux |
| `first_page_column` | Integer | Column that holds page 1 in two-page spreads: `1` or `2` |
| `trim_margins` | Boolean | Crop pages to their printed area |
| `trim_padding` | Float (PDF points) | Margin kept around the printed area when trimming |
| `incremental_search` | Boolean | Search while typing; Escape returns to the starting position |
| `remember_page` | Boolean | Reopen a document at its last page, unless a page is given. The last 1000 documents are kept in `positions`, beside the [history](#history) file in the state directory |
| `detect_dpi` | Boolean | Detect the pixel density, so that `:100%` is actual size |
| `dpi` | Float | Pixel density to use if `detect_dpi` is false or detection fails |
| `retry_delay` | Float (seconds) | Delay before retrying a failed reload |
| `timeout` | Float (seconds) | How long to keep retrying a reload; the last good version stays on screen |
| `history` | Integer | Maximum number of entries in command history (`0` disables it) |
| `progress_bar` | Boolean | Use a graphical progress bar as the reload indicator (requires a terminal with OSC 9;4 support) |

>[!TIP]
>The color replacement feature works by replacing white and black with custom colors, which also affects the full color range depending on contrast. By default, `white` is set to black (`#000000`) and `black` is set to white (`#ffffff`). For a seamless look, try setting `white` to match your terminal’s background color and `black` to match the foreground (text) color.

### Color

The following color formats are supported:

| Format  | Description |
| :---  | :--- |
| `"#RRGGBB"` or `"0xRRGGBB"` | `RR`, `GG`, and `BB` are two-digit hexadecimal values |
| `{ "rgb": [R, G, B] }` | `R`, `G`, and `B` are integers between 0 and 255 |

### History

To ensure persistence across sessions, fancy-cat saves its command history in one of the following locations:

**Primary**

```
$XDG_STATE_HOME/fancy-cat/history
```

**Fallback**

```
$HOME/.local/state/fancy-cat/history
```

**Legacy**

```
$HOME/.fancy-cat_history
```
>[!NOTE]
>The legacy location is only used if the [configuration file](#configuration) itself is located at `$HOME/.fancy-cat`.

---

## Status Bar

The `StatusBar` section controls the information shown on the last row of
the window. When a prompt or message uses that row, the status bar moves up
one row until it clears.

| Property | Type | Description |
| :--- | :--- |  :--- |
| `enabled` | Boolean | Enables the status bar |
| `style` | [Style](#style) | Default appearance of the entire status bar |
| `items` | [Items](#items) | Status bar items |

### Style

A `style` object can include the following properties:

| Property | Type | Description |
| :--- | :--- | :--- |
| `fg` | [Color](#color) | Foreground (text) color |
| `bg` | [Color](#color) | Background color |
| `ul` | [Color](#color) | Underline color |
| `bold` | Boolean | Bold text |
| `italic` | Boolean | Italic text |
| `ul_style` | [Underline](#underline) | Underline style |

>[!NOTE]
>This reference provides the most commonly used style properties. The [complete list](https://github.com/rockorager/libvaxis/blob/main/src/Cell.zig) includes others, though support may vary by terminal.

#### Underline

The `ul_style` property can be set to one of the following styles:

| Style | Description |
| :--- | :--- |
| `off` | No underline |
| `single` | Single underline |
| `double` | Double underline |
| `curly` | Curly underline |
| `dotted` | Dotted underline |
| `dashed` | Dashed underline |

### Items

The `items` property can be set to an array of status bar items, which include:

* **[plain items](#plain-items)**: text with default styling
* **[styled items](#styled-items)**: text with custom [styling](#style)
* **[mode-aware items](#mode-aware-items)**: styled items to be displayed depending on the current mode
* **[reload-aware items](#reload-aware-items)**: styled items to be displayed depending on the file monitor state and the reload activity
#### Plain Items

Plain items are just strings that may include placeholders (e.g., `<page>:<total_pages>`). These placeholders are replaced with dynamic content at runtime.

| Placeholder | Description |
| :--- | :--- |
| `<path>` | The file path |
| `<page>` | The current page number |
| `<total_pages>` | The total number of pages |
| `<separator>` | Inserts a space to separate the left and right sides of the status bar |

#### Styled Items

Each styled item is an object containing:

| Property | Type | Description |
| :--- | :--- | :--- |
| `text` | [Plain item](#plain-items) | Text to display |
| `style` (optional) | [Style](#style) | Overrides the default appearance |

**Example:** Underline the file path with a single green line:

```json
{ "text": "<path>", "style": { "ul": "#00ff00", "ul_style": "single" } }
```
>[!NOTE]
>If no style is provided, a styled item behaves just like a plain item.

#### Mode-aware Items

Mode-aware items switch their content based on the current mode. Each item must include at least one of:

| Property | Type | Description |
| :--- | :--- | :--- |
| `view` | [Styled item](#styled-items) | Item to display in view mode |
| `command` | [Styled item](#styled-items) | Item to display in command mode |

**Example:** Display a bold red "VIS" in view mode and a bold blue "CMD" in command mode:

```json
{
  "view": { "text": "VIS", "style": { "fg": "#ff0000", "bold": true } },
  "command": { "text": "CMD", "style": { "fg": "#0000ff", "bold": true } }
}
```

#### Reload-aware Items

Reload-aware items switch their content based on the file monitor state and the reload activity. Each item must include at least one of:

| Property | Type | Description |
| :--- | :--- | :--- |
| `idle` | [Styled item](#styled-items) | Item to display when the file monitor is disabled |
| `reload` | [Styled item](#styled-items) | Item to display when the file monitor is enabled and the reload indicator is on |
| `watching` | [Styled item](#styled-items) | Item to display when the file monitor is enabled and the reload indicator is off |

>[!TIP]
>Try using placeholders in mode- and reload-aware items to enhance feedback!

---

## Cache

The `Cache` section controls how many rendered parts of pages stay in the terminal
for reuse. A local terminal reads them from shared memory or `$TMPDIR`; over SSH
they go through the connection.

| Property | Type | Description |
| :--- | :--- | :--- |
| `enabled` | Boolean | Keep rendered parts that are off screen |
| `memory_mb` | Integer | Memory limit in megabytes; Ghostty holds up to 320 MB of images |
