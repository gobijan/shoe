---
title: What is Shoe
description: Shoe is a fast, native macOS terminal emulator and multiplexer built around foot's terminal core and a lightweight background session daemon.
section: Start
order: 1
---

Your shells run inside `shoed`, so they keep going when you quit the app, install an update, or close your laptop over SSH. Open native macOS tabs and splits locally or on remote Linux servers without reaching for `tmux`.

[Install Shoe](installation.md) to get started.

## What Shoe does

**Nothing is lost when you quit or restart.** Close Shoe (<kbd>⌘Q</kbd>) or install an update, and your windows, tabs, splits, scrollback, and running programs reattach right where you left off. After a Mac reboot, your layout and scrollback return with fresh shells in each directory, and programs supporting `OSC 7577` resume automatically. See [Persistent Sessions](sessions.md).

**Remote servers feel local.** Open native tabs and splits on any Linux server or remote Mac via searchable [SSH Remotes](ssh.md) (<kbd>⇧⌘K</kbd>) with `~/.ssh/config` details and reachable Tailscale peers. Shoe auto-installs a single static `shoed` binary into `~/.local/bin` with no `sudo`, reconnects across sleep and Wi-Fi switches, forwards `localhost` ports on <kbd>⌘</kbd>-click, uploads dragged files or pasted screenshots straight to the server, and bridges your clipboard over `OSC 52` and `shoe @ copy` / `shoe @ paste` for text and images. See [Port Forwarding & File Upload](ports-and-files.md).

**Programs can tell you how they're doing.** With [Program Status](status.md) (`OSC 7501`, `OSC 9;4`, or `shoe @ status`), long-running builds and coding agents report whether they are working, waiting for input, done, or failed. Shoe shows live program icons right in tab titles alongside status badges and the titlebar switcher button, counts waiting terminals in the Dock, lets you jump across windows, tabs, and splits in a structured <kbd>⌘P</kbd> tree switcher (or straight to the next waiting terminal with <kbd>⇧⌘U</kbd>), and delivers notifications even while Shoe is quit.

**Everything can be scripted.** The [`shoe @` CLI](cli.md) opens splits and tabs, waits for exit codes, reads scrollback, sends keys, copies and pastes text or images (`shoe @ copy` / `paste`), runs any menu action, and streams JSON events, locally and over SSH. Shoe also ships a one-click skill installer for Claude Code, Codex, opencode, and Pi. See [Coding Agents](agents.md).

**One plain-text config file.** Shoe works out of the box with native macOS tabs, animated splits, **Undo Close** (<kbd>⌘Z</kbd>), a global [Quake terminal](windows-and-quake.md) (<kbd>⌥`</kbd>), and automatic shell integration for `zsh`, `bash`, and `fish`. Every menu setting, theme (86 bundled), and custom [shortcut](shortcuts.md) writes cleanly back to `~/.config/shoe/shoe.ini`, with automatic fallback to `foot.ini`. See [Configuration](configuration.md).

**Built with accessibility in mind.** Native AppKit windows and controls pair with an `AXTextArea` terminal grid API for VoiceOver, spoken Command Palette and Switcher navigation, plain-language status labels, Reduce Motion support, and WCAG AAA themes like `modus-operandi` and `modus-vivendi`. See [Accessibility](accessibility.md).

## Architecture

Shoe is written in C and Objective-C with no Electron, no web view, and no X11/Wayland shim.

| Layer | Implementation |
| --- | --- |
| Windows & UI | Native AppKit windows, titlebar tabs, splits, and Secure Keyboard Entry |
| Accessibility | [VoiceOver](accessibility.md) grid API (`AXTextArea`), spoken palette/switcher navigation, and Reduce Motion |
| Terminal core | Upstream [foot](https://codeberg.org/dnkl/foot) VT parser, grid, scrollback, sixel, and search engine |
| Rendering | CPU rendering via `pixman`, handed to Core Animation as zero-copy `IOSurface` frames |
| Frame pacing | `CADisplayLink`, paused completely when idle or hidden (zero polling) |
| Event loop | `kqueue` integrated directly into `NSRunLoop` |
| Text & fonts | CoreText with automatic Nerd Font fallback and configurable font smoothing |
| Sessions | `shoed` in plain C (macOS native + static Linux `x86_64`/`arm64` binaries bundled in `Shoe.app`) |
| Updates | Signed and notarized universal binary with Sparkle auto-updates and Homebrew Cask |
