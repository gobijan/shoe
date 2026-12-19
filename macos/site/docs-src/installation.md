---
title: Installation & Updates
description: Install Shoe via Homebrew or direct download on macOS 14+, set up the CLI, and keep Shoe updated.
section: Start
order: 2
---

Shoe runs on **macOS 14 (Sonoma) or later** as a signed, notarized universal binary supporting both Apple silicon and Intel Macs.

## Install with Homebrew (recommended)

```sh
brew install --cask gobijan/tap/shoe
```

The Homebrew cask installs `Shoe.app` into `/Applications` and links the `shoe` and `shoeclient` binaries into your `$PATH` so you can immediately use [Remote Control (`shoe @`)](cli.md) from any shell.

## Direct download

1. Download the latest `Shoe-<version>.dmg` from [GitHub Releases](https://github.com/gobijan/shoe/releases/latest) (a `.zip` archive is also attached for Sparkle updates and automation).
2. Open the disk image and drag `Shoe.app` to `Applications`.
3. Launch `Shoe.app`. On a fresh install, the welcome assistant walks you through appearance, window style (**Classic** or **Glass**), tab layout, curated themes, coding agent setup, system permissions (Full Disk Access, Screen Recording, Notifications), one-click CLI installation, and optional config migration (reopen anytime via **Shoe › Welcome to Shoe…**).

If you installed manually and want `shoe` in your `$PATH`, symlink the binary inside the app bundle:

```sh
ln -sf /Applications/Shoe.app/Contents/MacOS/shoe /usr/local/bin/shoe
```

> [!NOTE]
> Inside any Shoe terminal session (local or over SSH), `shoed` automatically prepends a tiny `bin/` directory to `$PATH` containing `shoe`, so `shoe @` commands work out of the box even without a global symlink.

## Updates

- **Automatic updates:** Shoe includes built-in Sparkle updates via **Shoe › Check for Updates…**. Because your running shells live in `shoed`, installing an update and restarting Shoe preserves your open windows, splits, scrollback, and running programs.
- **Homebrew updates:** Run `brew upgrade --cask shoe`.

## Shell integration

Out of the box, Shoe automatically loads its built-in shell integration for **zsh**, **bash**, and **fish** with zero modifications to your `.zshrc`, `.bashrc`, or `config.fish`.

Shell integration enables:
- Current working directory tracking (new tabs and splits open in the same folder)
- Prompt jumping with <kbd>⌘↑</kbd> and <kbd>⌘↓</kbd>
- **Copy Command Output** and **Show Command Output in Pager** (<kbd>⌃⇧G</kbd>)
- `shoe @ get-text --command-output`
- Long-running command notifications (`macos-notify-on-command-finish`)

To turn it off for new windows, toggle **Shoe › Settings › Shell Integration (New Windows)** or set `macos-shell-integration=no` in [shoe.ini](configuration.md).

## Building from source

Requires Xcode Command Line Tools and `meson`, `ninja`, and `bison`. All C dependencies (`pixman`, `utf8proc`, `libxkbcommon`) are built from source and linked statically.

```sh
git clone https://github.com/gobijan/shoe.git
cd shoe
make deps       # brew install meson ninja bison
make install    # builds Shoe.app and installs it to /Applications
```

Run `make` with no arguments to see all development targets (`build`, `release`, `pgo`, `test`, `smoke`, `sanitize`, `linux`, `bench`).
