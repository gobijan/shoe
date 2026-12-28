---
title: SSH Remotes
description: Open native tabs and splits on Linux servers and remote Macs that survive sleep, Wi-Fi changes, and Mac restarts.
section: Features
order: 2
---

Shoe brings the exact same native tabs, splits, scrollback, and persistence to remote machines, without running `tmux` or `screen` on the server.

## Connecting to a remote host

Shoe reads your existing `~/.ssh/config` hosts automatically (including `Include` with quoted paths, `Host = alias`, and first-match-wins display metadata for `HostName`, `User`, `Port`, and `ProxyJump`).

- **Shell › Connections…** (<kbd>⇧⌘K</kbd>) opens the searchable connections window showing `~/.ssh/config` hosts, saved servers, live connection state, active sessions, forwarded ports, and reachable **Tailscale** peers when Tailscale is running (deduplicated against your SSH config; fetched asynchronously only when the window opens or regains focus).
- **Shell › New Window on** and **Shell › New Tab on** let you open a remote shell in one click (and are searchable in the Command Palette with <kbd>⇧⌘P</kbd>). Tailscale-only peers stay in **Connections…** so the menus stay compact until you connect to them.
- Inside a remote window or tab, pressing <kbd>⌘T</kbd>, <kbd>⌘D</kbd>, or <kbd>⇧⌘D</kbd> opens new tabs and splits on that same remote host.

## How it works (`shoed --bridge`)

For each remote host, your local `shoed` opens a single SSH transport:

```sh
ssh <host> shoed --bridge
```

All terminal windows, tabs, splits, [forwarded ports](ports-and-files.md), [uploaded files](ports-and-files.md), and [`shoe @` remote-control commands](cli.md) for that server are multiplexed over that single SSH stream.

### Automatic, zero-sudo installation

`Shoe.app` bundles statically linked Linux `shoed` binaries (`x86_64` and `arm64`). When you connect to a Linux server that does not have `shoed` installed (or has an older bridge protocol version):

1. Shoe asks for confirmation directly in the terminal window.
2. Once confirmed, it copies a single static binary to `~/.local/bin/shoed` over SSH (**no root or `sudo` required**, and no system packages modified).

Remote Macs running Shoe use their local `shoed` installation directly.

### Removing `shoed` from a server

To uninstall `shoed` and clean up its state on a remote host, focus any window on that host and choose **Shell › Remove shoed…**. This stops `shoed`, removes `~/.local/bin/shoed`, and deletes its state files in `${XDG_STATE_HOME:-~/.local/state}/shoe`.

## Sleep, Wi-Fi switches, and reboots

Because the remote shells live inside the server's `shoed`, your Mac's network state never kills remote work:

- **Lid close / Wi-Fi switch / VPN reconnect:** The local `shoed` detects the broken SSH transport, marks the host as reconnecting in **Connections…**, and automatically re-establishes the bridge and reattaches every open pane.
- **Mac restart:** Your local `shoed` records which remote sessions were open in `sessions-<uid>.sock.kept`. After a reboot, Shoe restores your remote windows and reattaches to the live sessions still running on the server.

## Passwords, passphrases, and Keychain

Shoe launches `ssh` with `shoed` acting as `SSH_ASKPASS`. When a server requests a password, passphrase, or host key confirmation, Shoe prompts natively in a macOS dialog and can store credentials securely in your **macOS Keychain**.

## Remote environment

Inside a remote Shoe session:
- `shoe` is placed on `$PATH` so [`shoe @` commands](cli.md) work transparently on the server (scoped to that server's terminals).
- `$BROWSER` is set to `shoe-open` (an alias for `shoe @ open`), so CLIs and tools that open URLs (like OAuth logins or dev server links) automatically open in your **Mac's browser**, even for `http://localhost:...` URLs on the server.
- Built-in [shell integration](installation.md#shell-integration) works automatically for `zsh`, `bash`, and `fish` on the remote host.
