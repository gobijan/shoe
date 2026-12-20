---
title: Program Status & Notifications
description: Tab status indicators, Dock counts, jump-to-waiting, detached notifications, shoe @ status, OSC 7501, and OSC 9;4 progress support.
section: Automate
order: 3
---

Long-running builds, tests, and coding agents often run in background tabs or even while Shoe is quit. Shoe tracks what programs report about their state and surfaces it cleanly without noisy animation.

## How status appears in Shoe

- **Tab badge & titlebar switcher button:** Each tab displays a quiet monochrome micro-glyph for the most urgent state among its splits (urgency order: `blocked` > `error` > `working` > `done`). In the titlebar, the **Switch Terminal** (<kbd>⌘P</kbd>) button expands into a compact accent-tinted counter pill showing how many unfocused terminals are `blocked`, `error`, or `done`.
- **Dock count:** Shoe's Dock icon counts unfocused terminals that are `blocked`, `done`, or `error`.
- **Notifications:** When an unfocused terminal becomes `blocked`, `done`, or `error`, Shoe sends a native macOS notification.
- **Jump to waiting (<kbd>⇧⌘U</kbd>) & Switch Terminal (<kbd>⌘P</kbd>):** **Window › Show Next Waiting Terminal** jumps straight to the next terminal that is waiting for input, finished, or failed. **Window › Switch Terminal** shows every open terminal in a stable window/tab/split order with live status badges and lets you filter by status (`waiting`, `error`, `done`, `working`).
- **Auto-clear on view:** As soon as a `done` or `error` terminal receives keyboard focus, Shoe marks it as seen and clears it (in `shoed` as well).
- **Notifications when Shoe is quit:** Because status lives inside `shoed`, a detached session that finishes, fails, or blocks while `Shoe.app` is quit still delivers a macOS notification via `shoe @ --notify`.

![Monochrome tab status glyphs, the titlebar switcher counter pill, and Switch Terminal with inline status pills](../../switcher.webp)

## Reporting status with `shoe @ status`

Any script or coding agent can report status directly from the CLI:

```sh
shoe @ status working --title="Fix auth flow" "Building release"
shoe @ status working --progress=65 "Running tests (13/20)"
shoe @ status blocked --kind=permission "Approve file write?"
shoe @ status blocked --kind=question "Which branch?"
shoe @ status blocked --kind=auth "Sign in required"
shoe @ status done "Build succeeded"
shoe @ status error "3 tests failed"
shoe @ status idle
shoe @ status clear
```

Other scripts can inspect status via `shoe @ ls` (which includes a `status` object with `state`, `message`, and `progress`), filter with `shoe @ ls --match=status:blocked`, or stream changes live with `shoe @ events`.

## OSC 7501 protocol specification

Programs that write directly to the terminal can report structured status using **OSC 7501**, supported natively by both `shoe` and `shoed` (including across snapshots and SSH):

```text
ESC ] 7501 ; key=value:key=value ST
```

Either `ST` (`\x1b\\`) or `BEL` (`\x07`) terminates the sequence.

### Supported keys

| Key | Format | Description |
| --- | --- | --- |
| `state` | `idle`, `working`, `done`, `blocked`, `error`, `clear` | **Required.** Status state (`clear` removes the record and any child IDs beneath it). |
| `id` | Hierarchical path (e.g. `build/tests`) | Optional task identifier (up to 8 `/`-separated segments, max 128 chars, `[A-Za-z0-9_.+-]+`). Empty ID targets the root program record. |
| `kind` | `permission`, `question`, `auth` | Optional sub-type when `state=blocked`. |
| `progress` | Integer `0`–`100` | Optional completion percentage when `state=working` or `state=blocked`. |
| `app` | `[A-Za-z0-9_.+-]+` (max 32 chars) | Optional application identifier. |
| `title` | Base64-encoded single-line UTF-8 (max 192 bytes decoded) | Optional session/task title. On the root record (empty `id`), Shoe shows it as the tab, window, and Switch Terminal title until the next shell prompt (`OSC 133;A`), program exit, or root `clear` (unless overridden by a manual title). |
| `msg` | Base64-encoded single-line UTF-8 (max 2048 bytes decoded) | Optional human-readable message shown in notifications and `shoe @ ls`. |

### Capability query

Programs can probe Shoe for OSC 7501 support by sending `ESC ] 7501 ; ? ST`. Shoe replies with:

```text
ESC ] 7501 ; ?:states=idle,working,done,blocked,error:kinds=permission,question,auth ST
```

### Example in shell

```sh
msg=$(printf 'Deploy to prod?' | base64 | tr -d '\n')
printf '\033]7501;state=blocked:kind=question:msg=%s\033\\' "$msg"
```

## OSC 9;4 progress compatibility

Shoe also supports ConEmu-style progress reporting (`ESC ] 9 ; 4 ; STATE ; PROGRESS ST`):

| `STATE` | Meaning | Mapped Shoe status |
| --- | --- | --- |
| `0` | Clear progress | Clears root progress record |
| `1` | Normal progress (`0`–`100`) | `working` with `progress` |
| `2` | Error | `error` |
| `3` | Indeterminate | `working` (no percentage) |
| `4` | Paused (`0`–`100`) | `working` with `progress` |

If a program sends an OSC 7501 report in the same terminal, OSC 9;4 updates are ignored until reset so richer structured status is never overwritten.

## Long-running command notifications

With [shell integration](installation.md#shell-integration) enabled, Shoe can also notify you automatically whenever any regular shell command takes longer than a threshold and finishes while the terminal is unfocused.

Configure via **Shoe › Settings › Notify When a Command Finishes** or in `~/.config/shoe/shoe.ini`:

```ini
[main]
macos-notify-on-command-finish=10
```
