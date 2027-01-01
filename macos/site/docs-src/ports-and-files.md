---
title: Port Forwarding & File Upload
description: One-click localhost URL forwarding, on-demand TCP port forwarding, and drag-and-drop file or screenshot upload over SSH.
section: Features
order: 3
---

When working in an [SSH Remote](ssh.md) window, Shoe integrates remote web apps, TCP services, and local files directly into your Mac workflow, without manually running `ssh -L` or `scp`.

## Zero-config port forwarding

### Click any `localhost` URL

Start a dev server on a remote host (for example `npm run dev` listening on `http://localhost:3000` or `http://0.0.0.0:8080`).

Hold <kbd>⌘</kbd> and click the URL in the terminal:
1. Shoe recognizes that the URL targets the remote machine itself (`localhost`, `127.0.0.1`, `::1`, `0.0.0.0`, or `[::]`).
2. Your local `shoed` opens a matching loopback listener on your Mac and tunnels each connection over the existing `shoed --bridge` SSH stream.
3. Your Mac's default browser opens the forwarded URL immediately.

If the same local port is already in use on your Mac, Shoe transparently binds a free local port and rewrites the URL for your browser.

### Forward any listening TCP port

For non-HTTP services (databases like Postgres/Redis, debuggers, metrics endpoints):

1. Focus a remote window and choose **Shell › Open Port…** (or open **Shell › Connections…** with <kbd>⇧⌘K</kbd>).
2. Shoe asks the remote `shoed` for all TCP ports currently listening on that host.
3. Pick any port to forward it to your Mac's loopback address, copy the local `host:port`, or close active forwards.

> [!NOTE]
> Forwarded TCP streams are multiplexed and flow-controlled inside `shoed`, so heavy downloads or large API responses never stall your interactive typing latency.

### `$BROWSER` on remote servers

Inside a remote Shoe session, `$BROWSER` points to `shoe-open` (which runs `shoe @ open URL`). When a remote CLI triggers an OAuth callback or opens a local preview URL (`http://localhost:3000`), Shoe forwards the port if needed and opens the page in your Mac's browser. Only `http://` and `https://` web URLs are allowed.

## Drag-and-drop file & screenshot upload

In a local terminal, dragging a file or pasting an image pastes its local path. In a **remote SSH window**, Shoe automatically transfers the file over the SSH bridge first:

- **Drag and drop files** from Finder onto a remote Shoe pane.
- **Paste files or screenshots** (<kbd>⌘V</kbd>) copied to your Mac's clipboard (for example after taking a screenshot with <kbd>⌃⇧⌘4</kbd>).

Shoe streams the file in chunks over `shoed --bridge` to the remote server and pastes the **remote file path** directly into your shell, editor, or coding agent.

### Where uploaded files are stored

- **Directory:** Inside a private `dropped/` folder (`0700`) next to the remote `shoed` socket, typically `~/.local/state/shoe/dropped/` on Linux (or `$XDG_STATE_HOME/shoe/dropped/`) and `~/Library/Application Support/shoe/dropped/` on remote Macs.
- **Size limit:** Up to **4 GB** per file (up to 32 concurrent uploads).
- **Automatic cleanup:** Uploaded copies older than **30 days** (and unfinished partial files older than 24 hours) are automatically cleaned up on subsequent uploads.

## Remote clipboard (OSC 52 & `shoe @ copy` / `paste`)

Copying from remote editors and TUIs (Neovim, Helix, `tmux`) via **OSC 52** works directly through `shoed --bridge` with no small byte cap. Invalid UTF-8 bytes are replaced with `U+FFFD` rather than dropping the copy silently.

For large CLI outputs, `tmux`/subshells, or **images** (remote to Mac):

```sh
journalctl -n 500 | shoe @ copy
shoe @ copy < screenshot.png
shoe @ paste --mime=image/png > clipboard.png
```

Both OSC 52 and remote `shoe @ copy` / `shoe @ paste` honor `[security] osc52` in `shoe.ini` (also configurable live under **Shoe › Settings › Clipboard (OSC 52)**). By default, programs can copy to your Mac's clipboard, but not read it (`osc52=copy-enabled`, **Copy Only**): on a server, anything you run could otherwise read what you last copied. To use `shoe @ paste` there, or paste in a remote editor via OSC 52, choose **Copy and Paste** (`osc52=enabled`). Over SSH, both copying to and reading from the Mac's clipboard also require keyboard focus on the calling terminal.
