---
title: Configuration (shoe.ini)
description: Configure Shoe with one plain-text INI file, live reload, the Settings menu, bundled themes, and all macOS-specific options.
section: Customize
order: 1
---

Shoe keeps all configuration in a single plain-text file: **`~/.config/shoe/shoe.ini`**. The file is always the single source of truth: changing an option via **Shoe › Settings**, **View › Theme**, **Shoe › Change a Shortcut…**, or the Command Palette writes cleanly back to `shoe.ini` (preserving your comments and formatting) and reloads open windows live.

## Config file lookup order

Shoe checks for a configuration file in the following order (respecting `$XDG_CONFIG_HOME` when set):

1. `~/.config/shoe/shoe.ini`
2. `~/.config/foot/foot.ini` (automatic fallback for existing `foot` users)
3. `/etc/xdg/shoe/shoe.ini` and `/etc/xdg/foot/foot.ini` (or `$XDG_CONFIG_DIRS`)

- Press <kbd>⌘,</kbd> (**Shoe › Edit shoe.ini…**) to open your config file in your default editor (creating it if it doesn't exist yet).
- Press <kbd>⇧⌘,</kbd> (**Shoe › Reload Configuration**) to reload open windows immediately.

## Shoe › Settings menu

Common options can be changed without editing the file manually via **Shoe › Settings** (or the Command Palette <kbd>⇧⌘P</kbd>):

- **Font** (all installed fixed-pitch families, defaulting to SF Mono via `monospace`), **Font Size** (9–28 pt, plus **This Window's** to persist your current <kbd>⌘+</kbd>/<kbd>⌘-</kbd> zoom), and **Font Smoothing** (`Off`, `25%`–`100%`)
- **Opacity** (`100%` down to `50%`) and **Blur What's Behind**
- **Padding** (`None`, `2 pt`–`32 pt`)
- **Cursor** (`Block`, `Beam`, `Underline`, `Hollow`, plus `Blink`)
- **Scrollback (New Windows)** (`1,000` to `1,000,000` lines)
- **Bell** (`Sound`, `Flash`, `Notification`, `Bounce in the Dock`)
- **Notify When a Command Finishes** (`Never`, `5s`, `10s`, `30s`, `60s`)
- **Option as Alt**, **Hide the Mouse Pointer While Typing**, **Ask Before Closing a Running Program**, **Animate Splits**, **Focus Follows the Mouse (Splits)**, **Tabs in the Titlebar (New Windows)**
- **Shell Integration**, **Persistent Sessions**, **Program Resume**, **Remote Control**, **Clipboard (OSC 52)** (`Copy Only` by default, `Copy and Paste`, `Paste Only`, `Disabled`)
- **Quake Terminal** position and auto-hide

## Themes & Light/Dark appearance

Shoe ships with **86 bundled themes** under **View › Theme** (also searchable in the Command Palette as `Theme: Dark: ...` and `Theme: Light: ...`). To preview themes live while browsing, open **View › Theme › Select Theme…** (or pick `Theme: Select Theme…` in the Command Palette, <kbd>⇧⌘P</kbd>): use arrow keys or type to filter, press <kbd>↩</kbd> to save your choice, or press <kbd>⎋</kbd> to revert.

By default, Shoe uses **Grok Night** in `[colors-dark]` and **Grok Day** in `[colors-light]`, and follows macOS system appearance automatically (`macos-follow-appearance=yes`).

To enable translucent backgrounds with native macOS vibrancy blur, configure `alpha` and `blur` inside `[colors-dark]` and/or `[colors-light]`:

```ini
[colors-dark]
alpha=0.9
blur=yes

[colors-light]
alpha=0.95
blur=yes
```

## macOS settings reference

All options below belong under the `[main]` section of `shoe.ini`.

| Option | Values | Default | Description |
| --- | --- | --- | --- |
| `macos-option-as-alt` | `auto`, `none`, `left`, `right`, `both` | `auto` | Controls whether Option acts as Meta/Alt. `auto` decides based on your active keyboard layout. |
| `macos-font-smoothing` | `yes`, `no` | `yes` | Enables CoreText font smoothing (slightly bolder glyph weight on macOS). |
| `macos-font-smoothing-strength` | `0.0` – `1.0` | `1.0` | Intensity of macOS font smoothing when `macos-font-smoothing=yes`. |
| `macos-follow-appearance` | `yes`, `no` | `yes` | Automatically switches between `[colors-dark]` and `[colors-light]` when macOS toggles Dark Mode. |
| `macos-confirm-close` | `yes`, `no` | `yes` | Prompts before closing a window or pane that has a running foreground program. |
| `macos-split-animations` | `yes`, `no` | `yes` | Animates opening, closing, and zooming splits. |
| `macos-focus-follows-mouse` | `yes`, `no` | `no` | Focuses splits automatically when moving the mouse pointer over them. |
| `macos-titlebar-style` | `tabs`, `native` | `tabs` | Places tabs directly in the titlebar on macOS 26+ (`tabs`) or uses a separate native tab bar (`native`). Applies to new windows. |
| `macos-sessions` | `yes`, `no` | `yes` | Runs new terminals inside persistent `shoed` sessions. Applies to new windows. |
| `macos-program-resume` | `yes`, `no` | `yes` | Allows programs to report a resume command via OSC 7577 so they come back automatically inside your shell after a Mac restart. Applies to new windows. |
| `macos-shell-integration` | `yes`, `no` | `yes` | Automatically injects Shoe's built-in shell integration for `zsh`, `bash`, and `fish`. Applies to new windows. |
| `macos-remote-control` | `yes`, `no` | `yes` | Enables the `shoe @` control socket. Takes effect after restarting Shoe. |
| `macos-pager` | Command string | *(default pager)* | Custom pager command used by **Show Scrollback in Pager** (<kbd>⌃⇧H</kbd>) and **Show Command Output in Pager** (<kbd>⌃⇧G</kbd>). |
| `macos-notify-on-command-finish` | `never` or seconds (`>= 0`) | `never` | Sends a macOS notification when a command in an unfocused terminal finishes after running at least this many seconds (requires shell integration). |

## Quake terminal settings

All Quake options also belong under `[main]` in `shoe.ini`.

| Option | Values | Default | Description |
| --- | --- | --- | --- |
| `macos-quake-position` | `top`, `bottom`, `left`, `right`, `center` | `top` | Screen edge (or center) where the Quake terminal appears. |
| `macos-quake-size` | `HEIGHT` or `WIDTHxHEIGHT` (`1`–`100`%) | `50` | Size as a percentage of the screen area. When only `HEIGHT` is given, width defaults to twice the height. |
| `macos-quake-alpha` | `0.0` – `1.0` | *(theme alpha)* | Background opacity override specifically for the Quake terminal. |
| `macos-quake-dim` | `0.0` – `1.0` | `0.6` | How much to dim the screen behind the Quake terminal (`0.0` disables dimming). |
| `macos-quake-auto-hide` | `yes`, `no` | `yes` | Automatically hides the Quake terminal when it loses keyboard focus. |
| `macos-quake-animation-duration` | `SECONDS` or `IN,OUT` (`0.0`–`10.0`) | `0.3,0.2` | Slide-in and slide-out animation durations in seconds. Set to `0` for instant toggle. |
| `macos-quake-hotkey` | `[Mods+]Key` or `none` | `Option+grave` | Global hotkey to toggle the Quake terminal. Modifiers: `Shift`, `Control`/`Ctrl`, `Option`/`Alt`/`Mod1`, `Command`/`Cmd`/`Super`/`Mod4`, followed by an XKB key name (for example `grave`, `space`, `F12`). |
| `macos-quake-area` | `screen` or `X,Y,WIDTH,HEIGHT` | `screen` | Restricts the Quake overlay to a custom coordinate rectangle instead of the full screen. |

## Shoe defaults vs. upstream `foot`

Shoe supports all upstream [foot.ini(5)](https://codeberg.org/dnkl/foot/src/branch/master/doc/foot.ini.5.scd) sections (`[main]`, `[scrollback]`, `[cursor]`, `[colors-dark]`, `[colors-light]`, `[bell]`, `[url]`, `[mouse]`, `[key-bindings]`, `[environment]`, etc.), with macOS-friendly defaults:

- `font=monospace` resolves to **SF Mono** via CoreText, with automatic Nerd Font fallback.
- `pad=8x8` gives breathing room around terminal text.
- `login-shell=yes` ensures your login shell initializes `$PATH` and Homebrew environment variables.
- `[colors-dark]` and `[colors-light]` default to **Grok Night** and **Grok Day** and include the macOS `blur` option.
- `[macos-shortcuts]` lets you rebind any macOS menu item (see [Keyboard Shortcuts](shortcuts.md)).

## Example `shoe.ini`

```ini
[main]
font=SF Mono:size=13
pad=10x10
macos-option-as-alt=left
macos-notify-on-command-finish=15
macos-quake-position=top
macos-quake-size=75x45

[scrollback]
lines=50000

[cursor]
style=beam
blink=no

[colors-dark]
alpha=0.92
blur=yes

[macos-shortcuts]
Zoom Split=Cmd+Shift+z
Send Input to All Splits=Cmd+Shift+i
```
