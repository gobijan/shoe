---
title: Remote Control (shoe @)
description: Script windows, splits, text input, keys, scrollback inspection, menu actions, and live JSON events from any shell, locally and over SSH.
section: Automate
order: 1
---

`shoe @ COMMAND` communicates with the running Shoe application over its control socket (`~/Library/Application Support/shoe/control.sock`). It works identically inside local windows, external scripts, and [SSH Remote](ssh.md) sessions.

> [!NOTE]
> Remote control is enabled by default. To disable it, set `macos-remote-control=no` in [shoe.ini](configuration.md) and restart Shoe.

## How targeting works

Every terminal (window, tab, or split) has a numeric `id` returned by `shoe @ ls`.

- **Default target:** When invoked inside a Shoe terminal, commands target **that terminal**. When invoked outside Shoe (for example from a background script or launch agent), commands target the **focused terminal**.
- **Focus rules:** A caller running inside a background terminal never steals focus from the user when opening splits or tabs. Use `--keep-focus` explicitly if you are focused and want to keep focus where it is.
- **SSH scoping:** Inside an SSH session, `shoe @` is routed over `shoed --bridge` back to your Mac and scoped strictly to **that remote machine's terminals**. Launches happen on that server, and local macOS menus (`commands`, `run`) are unavailable there.

### Target selection flags

| Flag | Behavior |
| --- | --- |
| `--id=ID` | Target the terminal with this numeric ID. |
| `--self` | Target the calling terminal only (exits with an error if not called inside Shoe). |
| `--focused` | Target the currently focused terminal, even when called from another terminal. |
| `--match=FIELD:REGEX` | Match terminals by regular expression on `title`, `cwd`, `program`, `host`, `status` (e.g. `status:blocked`), or `id`. Applies to **all** matches for `send-text`, `send-key`, `set-title`, `status`, and `close`, and the **first** match for other commands. |

## Command reference

### `ls`

Lists terminals as JSON with `id`, `title`, `cwd`, `program`, `size`, `focused`, `self`, `host`, `status`, and (when finished) `exited` and `exit_status`.

```sh
shoe @ ls
shoe @ ls --self
shoe @ ls --match=status:blocked
```

### `launch [OPTIONS] [COMMAND...]`

Opens a new terminal running `COMMAND` (or your default shell if omitted) in the current directory and environment, and prints its new numeric ID.

| Option | Description |
| --- | --- |
| `--type=window\|tab\|split` | Where to open (default: `window`). |
| `--direction=right\|down\|left\|up` | Split direction when `--type=split`. |
| `--cwd=DIR` | Working directory (default: caller's directory). |
| `--title=TITLE` | Window/tab title. |
| `--hold` | Keep the terminal open after the command exits so output remains readable. |
| `--wait` | Wait until the command exits and return its exit status (`128 + signal` if killed by a signal). |
| `--timeout=SECONDS` | Maximum seconds to wait with `--wait` (exits with status `124` on timeout; the command keeps running). |
| `--keep-focus` | Keep keyboard focus on the current terminal. |

```sh
# Run tests in a split, wait for completion, and keep the pane open
id=$(shoe @ launch --wait --hold --type=split --title=tests make test)
```

### `wait`

Waits for an existing terminal's program to exit and returns its exit status. Supports `--timeout=SECONDS` (exit status `124` if still running).

```sh
shoe @ wait --id=4 --timeout=30
```

### `send-text [OPTIONS] [TEXT...]`

Types text into a terminal. Recognizes escape sequences `\r` (Return), `\n`, `\t`, `\e`, `\\`, and `\xHH`.

- `--stdin`: Reads literal bytes from standard input without escape parsing.
- `--paste`: Sends the text using bracketed paste so multi-line blocks are pasted as a single paste event rather than separate Return presses.

```sh
shoe @ send-text --id=4 'git status\r'
printf '%s' "$prompt" | shoe @ send-text --id=4 --paste --stdin
```

### `send-key KEY...`

Sends key presses using the active terminal keyboard protocol (works reliably in full-screen TUIs, editors, and REPLs):

```sh
shoe @ send-key --id=4 ctrl+c up enter
shoe @ send-key --id=4 shift+tab alt+x f5
```

### `get-text [OPTIONS]`

Prints the visible text of a terminal.

- `--scrollback`: Includes the entire scrollback buffer.
- `--command-output`: Prints only the output of the last command (requires shell integration).

```sh
shoe @ get-text --match=title:tests --scrollback
shoe @ get-text --id=4 --command-output
```

### `focus`, `set-title`, `close`

- `shoe @ focus --id=ID`: Brings the terminal to the front and focuses it (over SSH, only while keyboard focus is already on a terminal of that same machine).
- `shoe @ set-title [TITLE]`: Overrides the terminal's title; omit `TITLE` to let programs control it again.
- `shoe @ close [--force]`: Closes the terminal (prompts if a program is running unless `--force` is passed).

### `copy [OPTIONS] [TEXT...]` and `paste [OPTIONS]`

Accesses your Mac's clipboard directly over the control socket, or over `shoed --bridge` from an [SSH Remote](ssh.md) session without going through the terminal's VT stream or requiring `tmux` passthrough.

- `shoe @ copy [TEXT...]` copies literal text arguments (joined with spaces) or stdin (when no arguments are given or `--stdin` is passed), up to **15 MB** without VT/base64 overhead, including inside `tmux` and subshells. Magic bytes for **PNG**, **JPEG**, and **TIFF** images are auto-detected, or pass `--mime=TYPE` (`text/plain`, `text/html`, `image/png`, `image/jpeg`, `image/tiff`). Pass `--clear` to clear the clipboard. Over SSH, copying requires **both** keyboard focus on the calling remote terminal and `[security] osc52` set to `enabled` or `copy-enabled`.
- `shoe @ paste [--mime=TYPE]` writes the Mac's clipboard to stdout (defaults to `text/plain`; converts images between PNG, JPEG, and TIFF as requested). Over SSH, reading the clipboard requires **both** keyboard focus on the calling remote terminal and `[security] osc52` set to `enabled` or `paste-enabled` (the default, `copy-enabled`, only allows copying).

```sh
journalctl -n 200 | shoe @ copy
shoe @ copy < chart.png
shoe @ paste --mime=image/png > pasted.png
shoe @ copy --clear
```

### `open URL`

Opens an `http://` or `https://` URL in your Mac's default browser. When called on a remote SSH server with a `localhost` URL (for example `http://localhost:3000`), Shoe automatically forwards the port over `shoed --bridge` first.

### `commands` and `run COMMAND`

- `shoe @ commands` lists every menu item and Command Palette action by title.
- `shoe @ run COMMAND` executes any menu, setting, or theme action by title:

```sh
shoe @ run New Tab
shoe @ run Zoom Split
shoe @ run Settings: Cursor: Beam
shoe @ run Theme: Dark: nord
```

### `events [--timeout=SECONDS]`

Streams terminal lifecycle and activity events as newline-delimited JSON until interrupted (<kbd>Ctrl+C</kbd>) or until `--timeout` elapses. Filter with `--id` or `--match`.

Event types: `opened`, `title`, `cwd`, `command-started`, `command-finished`, `status`, `bell`, `notification`, `exited`, `closed`.

```sh
shoe @ events --match=title:build
```

### `status STATE [TEXT...]`

Reports program status for a terminal (tab indicator, Dock count, notifications, and `shoe @ ls` / `events`). See [Program Status & Notifications](status.md) for all states and flags.

### `skill [--install]`

- `shoe @ skill` prints the built-in coding agent guide.
- `shoe @ skill --install` installs the Shoe skill into detected coding agents on the current machine (especially useful on remote Linux servers).
