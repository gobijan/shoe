#!/usr/bin/env python3
"""Reproducibly captures Shoe's website and README screenshots, demo video, and OG card.

    macos/site/capture.py              # splits, switcher, demo, og (everything)
    macos/site/capture.py splits       # .github/splits.png + themes/icons/splits*.webp
    macos/site/capture.py switcher     # macos/site/switcher*.webp
    macos/site/capture.py demo         # macos/site/demo.mp4 + demo.webp
    macos/site/capture.py og           # macos/site/og.jpg (1200x630 social preview)

Runs an isolated Shoe instance (with its own shoed and control socket) driven
by macos/site/capture-driver.m. Captures true 2x Retina frames directly from
Shoe's own NSWindow and floating panels without requiring macOS Screen
Recording permission or touching your running Shoe windows.

Requirements: a built Shoe (make build), Xcode command-line tools (xcrun cc),
rsvg-convert, cwebp, ffmpeg (for demo/og), and Chrome/Chromium (for og).
"""

import argparse
import base64
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SITE = Path(__file__).resolve().parent
ROOT = SITE.parent.parent
TIMEOUT = 60

# Matches .github/splits.png: 1150x630 logical pt + 40pt shadow padding -> 2460x1420 at 2x
WIN_W = 1150
WIN_H = 630

# Exact 1:1 native macOS Retina capture for demo.mp4 matching .hero-shot (1152px max-width):
# 1152x648 logical pt (exact 16:9) @ 2x -> 2304x1296 unscaled physical Retina pixels
DEMO_W = 1152
DEMO_H = 648
DEMO_PX_W = DEMO_W * 2
DEMO_PX_H = DEMO_H * 2

# ANSI helpers for crisp terminal scenes
DIM = "\033[2m"
BOLD = "\033[1m"
GREEN = "\033[32m"
CYAN = "\033[36m"
PURPLE = "\033[35m"
AMBER = "\033[33m"
RED = "\033[31m"
RESET = "\033[0m"


def find_shoe(explicit=None):
    if explicit:
        p = Path(explicit).resolve()
        if p.is_file():
            return p
        raise SystemExit(f"shoe binary not found: {p}")

    candidates = [
        ROOT / "build/macos/shoe",
        ROOT / "build-release/macos/Shoe.app/Contents/MacOS/shoe",
    ]
    for c in candidates:
        if c.is_file():
            return c
    raise SystemExit("No built Shoe found. Run `make build` or `make release` first.")


def find_shoed(shoe_path):
    p = shoe_path.parent / "shoed"
    if p.is_file():
        return p
    for c in (
        ROOT / "build-release/macos/shoed",
        ROOT / "build/macos/shoed",
    ):
        if c.is_file():
            return c
    raise SystemExit(f"shoed not found next to {shoe_path}")


def compile_tools(tmp: Path):
    driver = tmp / "capture-driver.dylib"
    subprocess.run(
        [
            "xcrun", "cc", "-dynamiclib", "-fobjc-arc", "-O2",
            "-framework", "AppKit", "-framework", "CoreImage", "-framework", "CoreText",
            "-o", str(driver), str(SITE / "capture-driver.m"),
        ],
        check=True,
    )
    composer = tmp / "capture-compose"
    subprocess.run(
        [
            "xcrun", "cc", "-fobjc-arc", "-O2",
            "-framework", "AppKit", "-framework", "CoreText",
            "-o", str(composer), str(SITE / "capture-compose.m"),
        ],
        check=True,
    )
    return driver, composer


def to_webp(src_png: Path, dst_webp: Path, width: int = 0, quality: int = 88):
    cmd = ["cwebp", "-quiet", "-q", str(quality), "-alpha_q", "92", "-m", "6"]
    if width > 0:
        cmd += ["-resize", str(width), "0"]
    cmd += [str(src_png), "-o", str(dst_webp)]
    subprocess.run(cmd, check=True)


class ShoeSession:
    """An isolated Shoe + optional shoed instance controlled by capture-driver.m."""

    def __init__(self, shoe: Path, driver: Path, tmp: Path, *,
                 persistent: bool = False, titlebar_style: str = "tabs",
                 font_size: float = 13.5, win_w: int = WIN_W, win_h: int = WIN_H):
        self.shoe = shoe
        self.driver = driver
        self.tmp = tmp
        self.persistent = persistent
        self.win_w = win_w
        self.win_h = win_h
        self.cap_dir = tmp / "cap"
        self.cap_dir.mkdir(parents=True, exist_ok=True)
        self.ctrl_sock = tmp / "control.sock"
        self.sess_sock = tmp / "sessions.sock"
        self.shoed_proc = None
        self.shoe_proc = None

        self.config = tmp / "shoe.ini"
        self.config.write_text(
            f"shell=/bin/sh\n"
            f"login-shell=no\n"
            f"font=monospace:size={font_size:g}\n"
            f"pad=10x10\n"
            f"macos-confirm-close=no\n"
            f"macos-titlebar-style={titlebar_style}\n"
            f"macos-follow-appearance=no\n"
        )

        self.base_env = dict(
            os.environ,
            SHOE_QUIET_CRASH="1",
            SHOE_UNDO_CLOSE="0",
            SHOE_FORCE_SCALE="2",
            SHOE_CONTROL_SOCKET=str(self.ctrl_sock),
            TERM="xterm-256color",
            PS1="\\[\\033[35m\\]shoe\\[\\033[0m\\] \\[\\033[2m\\]>\\[\\033[0m\\] ",
        )
        if persistent:
            self.base_env["SHOE_SESSIONS_SOCKET"] = str(self.sess_sock)
        else:
            self.base_env.pop("SHOE_SESSIONS_SOCKET", None)

    def start_shoed(self):
        if not self.persistent or self.shoed_proc is not None:
            return
        shoed = find_shoed(self.shoe)
        self.shoed_proc = subprocess.Popen(
            [str(shoed), f"--socket={self.sess_sock}"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + TIMEOUT
        while not self.sess_sock.exists():
            if time.time() > deadline:
                raise RuntimeError("shoed socket did not appear")
            time.sleep(0.05)

    def launch(self, *extra_args):
        if self.persistent:
            self.start_shoed()
        env = dict(
            self.base_env,
            DYLD_INSERT_LIBRARIES=str(self.driver),
            SHOE_CAPTURE_DIR=str(self.cap_dir),
        )
        args = [str(self.shoe), f"--config={self.config}", "--window-size-chars=132x34", *extra_args]
        self.shoe_proc = subprocess.Popen(
            args,
            cwd=str(ROOT),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        # Wait for control socket to answer `ls`
        deadline = time.time() + TIMEOUT
        while True:
            if self.shoe_proc.poll() is not None:
                err = self.shoe_proc.stderr.read() if self.shoe_proc.stderr else ""
                raise RuntimeError(f"shoe exited early ({self.shoe_proc.returncode}): {err}")
            try:
                res = self.ls()
                if res:
                    break
            except Exception:
                pass
            if time.time() > deadline:
                raise RuntimeError("shoe control socket did not become ready")
            time.sleep(0.05)

        self.cmd("activate")
        self.cmd(f"frame {self.win_w} {self.win_h}")
        time.sleep(0.25)

    def cmd(self, text: str):
        done = self.cap_dir / "done"
        cmd_file = self.cap_dir / "cmd"
        if done.exists():
            done.unlink()
        tmp_file = self.cap_dir / "cmd.tmp"
        tmp_file.write_text(text + "\n")
        tmp_file.replace(cmd_file)
        deadline = time.time() + TIMEOUT
        while not done.exists():
            if self.shoe_proc and self.shoe_proc.poll() is not None:
                if text == "quit":
                    return
                err = self.shoe_proc.stderr.read() if self.shoe_proc.stderr else ""
                raise RuntimeError(f"shoe exited ({self.shoe_proc.returncode}) during command: {text}\n{err}")
            if time.time() > deadline:
                raise RuntimeError(f"timed out waiting for driver command: {text}")
            time.sleep(0.02)
        done.unlink(missing_ok=True)

    def at(self, *args, check=True):
        proc = subprocess.run(
            [str(self.shoe), "@", *args],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=TIMEOUT,
            env=self.base_env,
        )
        if check and proc.returncode != 0:
            raise RuntimeError(f"shoe @ {args}: {proc.returncode}: {proc.stderr or proc.stdout}")
        return proc.stdout

    def ls(self):
        out = self.at("ls")
        return json.loads(out)

    def wait_panes(self, count: int):
        deadline = time.time() + TIMEOUT
        while len(self.ls()) < count:
            if time.time() > deadline:
                raise RuntimeError(f"expected {count} panes, got {len(self.ls())}")
            time.sleep(0.05)
        return self.ls()

    def send_text(self, text: str, pane_id=None):
        args = ["send-text"]
        if pane_id is not None:
            args.append(f"--id={pane_id}")
        args.append(text)
        self.at(*args)

    def snap(self, path: Path, tight: bool = False):
        mode = "snap-tight" if tight else "snap"
        self.cmd(f"{mode} {path}")
        return path

    def quit_shoe(self):
        if self.shoe_proc is not None and self.shoe_proc.poll() is None:
            try:
                self.cmd("quit")
            except Exception:
                pass
            try:
                self.shoe_proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.shoe_proc.terminate()
                self.shoe_proc.wait(timeout=5)
        self.shoe_proc = None

    def close(self):
        self.quit_shoe()
        if self.shoed_proc is not None and self.shoed_proc.poll() is None:
            self.shoed_proc.terminate()
            try:
                self.shoed_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.shoed_proc.kill()
        self.shoed_proc = None


def clean_prompt_cmd(banner_or_cmd: str, title: str = "Shoe") -> str:
    """Builds a shell snippet that sets a clean title, clears screen, and runs a command."""
    return (
        f"printf '\\033]2;{title}\\007\\033[H\\033[2J'; "
        f"{banner_or_cmd}; "
        f"printf '\\n\\033[35mshoe\\033[0m \\033[2m>\\033[0m '"
    )


def has_cmd(name: str) -> bool:
    return shutil.which(name) is not None


# ---------------------------------------------------------------------------
# Scene 1: .github/splits.png (+ splits.webp & splits-small.webp)
# ---------------------------------------------------------------------------

def capture_splits(shoe: Path, driver: Path, tmp: Path):
    print("[splits] Capturing three-pane native splits screenshot...")
    work = tmp / "splits"
    work.mkdir()
    sess = ShoeSession(shoe, driver, work, persistent=False, titlebar_style="tabs")
    try:
        sess.launch()
        p0 = sess.ls()[0]["id"]

        # Pane 1 (left): Helix on macos/splits.c (or colorized snippet fallback)
        if has_cmd("hx"):
            sess.send_text("exec hx macos/splits.c +150\r", p0)
        else:
            sess.send_text(
                "printf '\\033]2;Shoe\\007\\033[H\\033[2J'; nl -ba macos/splits.c | sed -n '145,184p'\r",
                p0,
            )
        time.sleep(0.5)

        # Pane 2 (top right): gitui Log view (or crisp git log)
        sess.cmd("action splitRight:")
        panes = sess.wait_panes(2)
        p1 = [p["id"] for p in panes if p["id"] != p0][0]
        if has_cmd("gitui"):
            sess.send_text("exec gitui\r", p1)
            time.sleep(0.7)
            # Switch gitui to Log tab [2]
            sess.send_text("2", p1)
        else:
            sess.send_text(
                clean_prompt_cmd("git log --color=always --format='%C(yellow)%h%Creset %C(dim)%cr%Creset %s' -n 14") + "\r",
                p1,
            )
        time.sleep(0.5)

        # Pane 3 (bottom right): Shoe banner + clean prompt
        sess.cmd("action splitDown:")
        panes = sess.wait_panes(3)
        p2 = [p["id"] for p in panes if p["id"] not in (p0, p1)][0]
        sess.send_text(
            "printf '\\033]2;Shoe\\007\\033[H\\033[2J'; sh macos/banner.sh Shoe\r",
            p2,
        )
        time.sleep(0.6)

        # Ensure crisp title & focus on bottom-right pane
        sess.at("focus", f"--id={p2}")
        sess.cmd("activate")
        time.sleep(0.35)

        out_png = ROOT / ".github/splits.png"
        sess.snap(out_png, tight=False)
        print(f"  wrote {out_png.relative_to(ROOT)}")
    finally:
        sess.close()

    # Regenerate splits.webp + splits-small.webp via make-assets.py
    subprocess.run([sys.executable, str(SITE / "make-assets.py")], check=True)


# ---------------------------------------------------------------------------
# Scene 2: macos/site/switcher.webp (+ switcher-small.webp)
# ---------------------------------------------------------------------------

def capture_switcher(shoe: Path, driver: Path, tmp: Path):
    print("[switcher] Capturing Switch Terminal (Cmd+P) + titlebar status badge...")
    work = tmp / "switcher"
    work.mkdir()
    sess = ShoeSession(shoe, driver, work, persistent=False, titlebar_style="tabs")
    try:
        sess.launch()
        p0 = sess.ls()[0]["id"]

        # Tab 1: Helix on macos/switcher.m + split right with git log
        if has_cmd("hx"):
            sess.send_text("printf '\\033]2;macos/switcher.m\\007'; exec hx macos/switcher.m +540\r", p0)
        else:
            sess.send_text("printf '\\033]2;macos/switcher.m\\007\\033[H\\033[2J'; head -n 32 macos/switcher.m\r", p0)
        time.sleep(0.45)

        sess.cmd("action splitRight:")
        panes = sess.wait_panes(2)
        p1 = [p["id"] for p in panes if p["id"] != p0][0]
        sess.send_text(
            "printf '\\033]2;~/Work/shoe\\007\\033[H\\033[2J'; "
            "git log --color=always --format='%C(yellow)%h%Creset %C(dim)%cr%Creset  %s' -n 22\r",
            p1,
        )
        time.sleep(0.35)

        # Tab 2: background Claude agent waiting for input (OSC 7501 blocked -> amber dot)
        p2 = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(3)
        sess.send_text(
            "printf '\\033]2;claude · api-server\\007\\033[H\\033[2J"
            "\\033[1mclaude\\033[0m \\033[2m~/Work/api-server\\033[0m\\n\\n"
            "  Ready to apply migration 014_sessions.sql.\\n"
            "  \\033[33m● Waiting for approval [y/N]\\033[0m '\r",
            p2,
        )
        time.sleep(0.25)

        # Tab 3: background Antigravity agent actively working with progress ring
        p3 = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(4)
        sess.send_text(
            "printf '\\033]2;agy · release-docs\\007\\033[H\\033[2J"
            "\\033[1magy\\033[0m \\033[2m~/Work/shoe\\033[0m\\n\\n"
            "  Building site assets and verifying links (68%)...\\n'\r",
            p3,
        )
        time.sleep(0.25)

        # Tab 4: background test run with error (OSC 7501 error -> red cross)
        p4 = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(5)
        sess.send_text(
            "printf '\\033]2;make sanitize\\007\\033[H\\033[2J"
            "  \\033[31m✕ FAIL\\033[0m test_upload_timeout (exit 1)\\n'\r",
            p4,
        )
        time.sleep(0.25)

        # Window 2: separate OS window so Cmd+P showcases multi-window tree grouping
        p5 = sess.at("launch", "--type=window").strip()
        sess.wait_panes(6)
        sess.send_text(
            "printf '\\033]2;docker · prod-stack\\007\\033[H\\033[2J"
            "  \\033[32m●\\033[0m api-gateway  Up 14d\\n'\r",
            p5,
        )
        time.sleep(0.25)

        # Return to Window 1 Tab 1 BEFORE emitting status on background tabs so they stay unseen!
        sess.at("focus", f"--id={p1}")
        sess.cmd("selectTab 0")
        time.sleep(0.25)

        # Emit OSC 7501 statuses via `shoe @ status` on the three unfocused tabs
        sess.at("status", f"--id={p2}", "blocked", "Approve migration 014_sessions.sql")
        sess.at("status", f"--id={p3}", "working", "--progress=68", "Updating docs and screenshots")
        sess.at("status", f"--id={p4}", "error", "1 test failed")
        time.sleep(0.35)

        # Open Switch Terminal (Cmd+P) showing window/tab/split tree, tab icons & live status badges
        sess.cmd("activate")
        sess.cmd("switcher")
        time.sleep(0.35)

        raw_png = work / "switcher.png"
        sess.snap(raw_png, tight=False)

        to_webp(raw_png, SITE / "switcher.webp", quality=88)
        to_webp(raw_png, SITE / "switcher-small.webp", width=1230, quality=88)
        print("  wrote macos/site/switcher.webp & macos/site/switcher-small.webp")
    finally:
        sess.close()


# ---------------------------------------------------------------------------
# Scene 3: macos/site/demo.mp4 (1080p60) + macos/site/demo.webp (poster)
# ---------------------------------------------------------------------------

def capture_demo(shoe: Path, driver: Path, composer: Path, tmp: Path):
    print("[demo] Capturing live persistent Shoe scenes for 1080p60 demo.mp4...")
    work = tmp / "demo"
    work.mkdir()
    frames_dir = work / "frames"
    frames_dir.mkdir()

    frame_counter = 0

    def next_frame(sess: ShoeSession) -> str:
        nonlocal frame_counter
        frame_counter += 1
        p = frames_dir / f"f{frame_counter:03d}.png"
        sess.snap(p, tight=True)
        return str(p)

    # Helper script for the live background job that survives Cmd+Q!
    stop_flag = work / "stop-watch"
    job_script = work / "watch-job.sh"
    job_script.write_text(
        "#!/bin/sh\n"
        "printf '\\033]2;make · watch\\007\\033[H\\033[2J\\033[?25l\\n'\n"
        "printf '  \\033[1mwatching build\\033[0m\\n\\n'\n"
        "n=1\n"
        f"while [ $n -le 60 ] && [ ! -f {shlex.quote(str(stop_flag))} ]; do\n"
        "  printf '  \\033[32m✓\\033[0m build #%02d   \\033[2m%s\\033[0m\\n' \"$n\" \"$(date +%H:%M:%S)\"\n"
        "  n=$((n + 1))\n"
        "  sleep 0.45\n"
        "done\n"
    )
    job_script.chmod(0o755)

    storyboard = []
    poster_segment_index = None

    sess = ShoeSession(
        shoe, driver, work,
        persistent=True, titlebar_style="tabs",
        font_size=13.5, win_w=DEMO_W, win_h=DEMO_H,
    )
    try:
        # ---- Scene 1: Native splits (Cmd+D, Shift+Cmd+D) ----
        print("  scene 1/4: native splits")
        sess.launch()
        p0 = sess.ls()[0]["id"]
        sess.send_text(
            "printf '\\033]2;~/Work/shoe\\007\\033[H\\033[2J\\n'; "
            "sh macos/banner.sh '\\033[1mShoe\\033[0m' 'Persistent terminal for Mac'; "
            "echo\r",
            p0,
        )
        time.sleep(0.55)
        sess.cmd("activate")
        time.sleep(0.25)

        img_s1_a = next_frame(sess)
        storyboard.append({
            "image": img_s1_a, "frames": 132,
            "caption": "Native splits that glide into place.", "keys": ["⌘", "D"],
            "capAlpha0": 0.0, "capAlpha1": 1.0,
        })

        # Split right -> calm minimal dev server
        sess.cmd("action splitRight:")
        panes = sess.wait_panes(2)
        p1 = [p["id"] for p in panes if p["id"] != p0][0]
        sess.send_text(
            "PS1=''; printf '\\033]2;vite · web\\007\\033[H\\033[2J\\033[?25l\\n"
            "  \\033[35mshoe\\033[0m \\033[2m>\\033[0m npm run dev\\n\\n"
            "  \\033[32mVITE\\033[0m \\033[2mv6.2.0\\033[0m  ready in \\033[1m142 ms\\033[0m\\n\\n"
            "  \\033[32m➜\\033[0m  \\033[1mLocal:\\033[0m   \\033[36mhttp://localhost:3000/\\033[0m\\n"
            "  \\033[2m➜  Network: use --host to expose\\033[0m\\n'\r",
            p1,
        )
        time.sleep(0.5)
        sess.cmd("activate")
        time.sleep(0.1)
        img_s1_b = next_frame(sess)
        storyboard.append({
            "fromImage": img_s1_a, "image": img_s1_b, "transition": "splitRight", "frames": 24,
            "caption": "Native splits that glide into place.", "keys": ["⌘", "D"],
        })
        storyboard.append({
            "image": img_s1_b, "frames": 110,
            "caption": "Native splits that glide into place.", "keys": ["⌘", "D"],
        })

        # Split down -> clean git status
        sess.cmd("action splitDown:")
        panes = sess.wait_panes(3)
        p2 = [p["id"] for p in panes if p["id"] not in (p0, p1)][0]
        sess.send_text(
            "PS1=''; printf '\\033]2;git · main\\007\\033[H\\033[2J\\033[?25l\\n"
            "  \\033[35mshoe\\033[0m \\033[2m>\\033[0m git status -sb\\n\\n"
            "  \\033[32m##\\033[0m \\033[1mmain\\033[0m...origin/main\\n"
            "  \\033[2mworking tree clean\\033[0m\\n'\r",
            p2,
        )
        time.sleep(0.5)
        sess.cmd("activate")
        time.sleep(0.1)
        img_s1_c = next_frame(sess)
        storyboard.append({
            "fromImage": img_s1_b, "image": img_s1_c, "transition": "splitDownRight", "frames": 24,
            "caption": "Native splits that glide into place.", "keys": ["⇧", "⌘", "D"],
        })
        poster_segment_index = len(storyboard)
        storyboard.append({
            "image": img_s1_c, "frames": 156,
            "caption": "Native splits that glide into place.", "keys": ["⇧", "⌘", "D"],
        })

        # ---- Scene 2: Persistent sessions across Cmd+Q ----
        print("  scene 2/4: persistent sessions across Cmd+Q")
        sess.at("focus", f"--id={p1}")
        sess.send_text(f"{shlex.quote(str(job_script))}\r", p1)
        time.sleep(0.65)
        sess.cmd("activate")
        time.sleep(0.1)

        for i in range(4):
            img_tick = next_frame(sess)
            storyboard.append({
                "image": img_tick, "frames": 48,
                "caption": "Start a job, then quit Shoe.", "keys": ["⌘", "Q"],
            })
            time.sleep(0.45)

        # Fade/shrink Shoe cleanly onto the NASA desktop wallpaper (real Cmd+Q!)
        img_before_quit = next_frame(sess)
        storyboard.append({
            "image": img_before_quit, "frames": 28,
            "zoom0": 1.0, "zoom1": 0.96,
            "alpha0": 1.0, "alpha1": 0.0,
            "caption": "Start a job, then quit Shoe.", "keys": ["⌘", "Q"],
        })

        sess.quit_shoe()
        # Calm view of the clean NASA Artemis II desktop while shoed keeps the real job ticking
        time.sleep(1.5)
        storyboard.append({
            "image": None, "frames": 150,
            "caption": "Shoe is quit. Sessions keep running in the background.", "keys": [],
        })

        # Reopen Shoe smoothly over the wallpaper attached to the SAME shoed socket!
        sess.launch()
        time.sleep(0.45)
        sess.cmd("activate")
        sess.cmd(f"frame {DEMO_W} {DEMO_H}")
        time.sleep(0.2)
        img_reopen_0 = next_frame(sess)
        storyboard.append({
            "image": img_reopen_0, "frames": 28,
            "zoom0": 0.96, "zoom1": 1.0,
            "alpha0": 0.0, "alpha1": 1.0,
            "caption": "Reopen Shoe. Your job never stopped.", "keys": [],
        })
        for i in range(4):
            time.sleep(0.45)
            img_reopen = next_frame(sess)
            storyboard.append({
                "image": img_reopen, "frames": 42,
                "caption": "Reopen Shoe. Your job never stopped.", "keys": [],
            })

        # Let the build watcher stop cleanly before Scene 3 so it doesn't show `sleep` in Cmd+P
        stop_flag.write_text("1")
        time.sleep(0.5)

        # ---- Scene 3: Status badge & Switch Terminal (Cmd+P) ----
        print("  scene 3/4: status indicator & Switch Terminal (Cmd+P)")
        existing = {p["id"] for p in sess.ls()}

        # Open tab 2: waiting Claude/deploy agent
        t_deploy = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(len(existing) + 1)
        existing.add(t_deploy)
        sess.send_text(
            "printf '\\033]2;claude · deploy-api\\007\\033[H\\033[2J"
            "\\033[1mclaude\\033[0m \\033[2m~/Work/api-server\\033[0m\\n\\n"
            "  Deployment plan ready for production (3 replicas).\\n"
            "  \\033[33m● Waiting for confirmation [y/N]\\033[0m '\r",
            t_deploy,
        )
        time.sleep(0.25)

        # Open tab 3: working Antigravity agent
        t_agy = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(len(existing) + 1)
        existing.add(t_agy)
        sess.send_text(
            "printf '\\033]2;agy · docs-review\\007\\033[H\\033[2J"
            "\\033[1magy\\033[0m \\033[2m~/Work/shoe\\033[0m\\n\\n"
            "  Verifying release notes and docs (72%)...\\n'\r",
            t_agy,
        )
        time.sleep(0.25)

        # Open tab 4: failing test run
        t_err = sess.at("launch", "--type=tab").strip()
        sess.wait_panes(len(existing) + 1)
        existing.add(t_err)
        sess.send_text(
            "printf '\\033]2;make sanitize\\007\\033[H\\033[2J"
            "  \\033[31m✕ FAIL\\033[0m test_upload_timeout\\n'\r",
            t_err,
        )
        time.sleep(0.25)

        # Open Window 2 so Cmd+P showcases multi-window tree grouping cleanly
        t_win2 = sess.at("launch", "--type=window").strip()
        sess.wait_panes(len(existing) + 1)
        existing.add(t_win2)
        sess.send_text(
            "printf '\\033]2;docker · prod-stack\\007\\033[H\\033[2J"
            "  \\033[32m●\\033[0m api-gateway  Up 14d\\n'\r",
            t_win2,
        )
        time.sleep(0.25)

        # Back to Window 1 Tab 1 (focus left Shoe pane so Tab 1 title stays ~/Work/shoe)
        sess.at("focus", f"--id={p0}")
        sess.cmd("selectTab 0")
        sess.cmd("activate")
        time.sleep(0.25)
        sess.at("status", f"--id={t_deploy}", "blocked", "Approve production deploy")
        sess.at("status", f"--id={t_agy}", "working", "--progress=72", "Reviewing release docs")
        sess.at("status", f"--id={t_err}", "error", "1 test failed")
        time.sleep(0.35)

        # Give the viewer calm time to notice the tab icons, status badges and titlebar switcher
        img_badge = next_frame(sess)
        storyboard.append({
            "image": img_badge, "frames": 138,
            "caption": "Live program icons and status badges right in the titlebar.", "keys": [],
        })

        # Open Tree Switcher at steady 1.0x with smooth panel fade-in
        sess.cmd("switcher")
        time.sleep(0.25)
        img_sw_open = next_frame(sess)
        storyboard.append({
            "fromImage": img_badge, "image": img_sw_open, "transition": "crossfade", "frames": 10,
            "caption": "See every window, tab, and split in one tree.", "keys": ["⌘", "P"],
        })
        storyboard.append({
            "image": img_sw_open, "frames": 156,
            "caption": "See every window, tab, and split in one tree.", "keys": ["⌘", "P"],
        })

        typed = ""
        for ch in "deploy":
            typed += ch
            sess.cmd(f"switcher {typed}")
            time.sleep(0.08)
            img_ch = next_frame(sess)
            storyboard.append({
                "image": img_ch, "frames": 14,
                "caption": "Fuzzy-switch any split, tab, or waiting agent.", "keys": ["⌘", "P"],
            })

        # Hold filtered result long enough to read, then jump to the waiting tab
        storyboard[-1]["frames"] = 84
        img_last_sw = storyboard[-1]["image"]
        sess.cmd("switcherConfirm")
        time.sleep(0.3)
        img_jumped = next_frame(sess)
        storyboard.append({
            "fromImage": img_last_sw, "image": img_jumped, "transition": "crossfade", "frames": 10,
            "caption": "Jump straight to the agent waiting on you.", "keys": ["↩"],
        })
        storyboard.append({
            "image": img_jumped, "frames": 126,
            "caption": "Jump straight to the agent waiting on you.", "keys": ["↩"],
        })

        # ---- Scene 4: Command Palette (Shift+Cmd+P) ----
        print("  scene 4/4: Command Palette (Shift+Cmd+P)")
        sess.cmd("selectTab 0")
        sess.cmd("activate")
        time.sleep(0.25)
        img_back = next_frame(sess)
        sess.cmd("palette")
        time.sleep(0.25)
        img_pal = next_frame(sess)
        storyboard.append({
            "fromImage": img_back, "image": img_pal, "transition": "crossfade", "frames": 10,
            "caption": "Every setting, theme, and command in one palette.", "keys": ["⇧", "⌘", "P"],
        })
        storyboard.append({
            "image": img_pal, "frames": 90,
            "caption": "Every setting, theme, and command in one palette.", "keys": ["⇧", "⌘", "P"],
        })

        typed = ""
        for ch in "theme":
            typed += ch
            sess.cmd(f"palette {typed}")
            time.sleep(0.08)
            img_ch = next_frame(sess)
            storyboard.append({
                "image": img_ch, "frames": 14,
                "caption": "Every setting, theme, and command in one palette.", "keys": ["⇧", "⌘", "P"],
            })
        storyboard[-1]["frames"] = 132
        img_last_pal = storyboard[-1]["image"]

        # Close palette cleanly to end calmly on the 3-split workspace before looping
        sess.cmd("panelClose")
        time.sleep(0.2)
        img_end = next_frame(sess)
        storyboard.append({
            "fromImage": img_last_pal, "image": img_end, "transition": "crossfade", "frames": 10,
            "caption": "Every setting, theme, and command in one palette.", "keys": ["⇧", "⌘", "P"],
        })
        storyboard.append({
            "image": img_end, "frames": 42,
            "caption": "Every setting, theme, and command in one palette.", "keys": ["⇧", "⌘", "P"],
            "capAlpha0": 1.0, "capAlpha1": 0.0,
        })
        storyboard.append({
            "image": img_end, "frames": 36,
            "caption": "", "keys": [],
            "capAlpha0": 0.0, "capAlpha1": 0.0,
        })
    finally:
        sess.close()

    # Guard against accidental camera jumps between consecutive visible segments
    prev = None
    for idx, seg in enumerate(storyboard):
        if seg.get("image") is None:
            prev = None
            continue
        z0 = seg.get("zoom0", 1.0)
        z1 = seg.get("zoom1", z0)
        fx0 = seg.get("focusX0", seg.get("focusX", 0.5))
        fx1 = seg.get("focusX1", fx0)
        fy0 = seg.get("focusY0", seg.get("focusY", 0.5))
        fy1 = seg.get("focusY1", fy0)
        if prev is not None:
            pz1, pfx1, pfy1 = prev
            if abs(z0 - pz1) > 1e-6:
                raise RuntimeError(f"storyboard zoom jump at seg {idx}: {pz1} -> {z0}")
            if z0 > 1.0001 and (abs(fx0 - pfx1) > 1e-6 or abs(fy0 - pfy1) > 1e-6):
                raise RuntimeError(
                    f"storyboard focus jump at seg {idx}: ({pfx1},{pfy1}) -> ({fx0},{fy0})"
                )
        prev = (z1, fx1, fy1)

    story_path = work / "storyboard.json"
    story_path.write_text(json.dumps(storyboard, indent=2))

    # Render poster frame (demo.webp) at exact 1:1 Retina dimensions
    poster_png = work / "poster.png"
    size_arg = f"{DEMO_PX_W}x{DEMO_PX_H}"
    bg_path = SITE / "demo-bg.jpg"
    bg_args = ["--bg", str(bg_path)] if bg_path.is_file() else []
    subprocess.run(
        [str(composer), str(story_path), "--size", size_arg, *bg_args,
         "--poster", str(poster_png), str(poster_segment_index), "1.0"],
        check=True,
    )
    to_webp(poster_png, SITE / "demo.webp", quality=88)
    print("  wrote macos/site/demo.webp")

    # Pipe raw 2304x1296 60fps BGRA frames from capture-compose into ffmpeg
    out_mp4 = SITE / "demo.mp4"
    tmp_mp4 = work / "demo.mp4"
    total_frames = sum(s["frames"] for s in storyboard)
    print(f"  encoding {total_frames} frames ({total_frames / 60.0:.1f}s @ {size_arg} 60fps) -> macos/site/demo.mp4...")

    comp_proc = subprocess.Popen(
        [str(composer), str(story_path), "--size", size_arg, *bg_args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    ff_proc = subprocess.Popen(
        [
            "ffmpeg", "-y", "-v", "error",
            "-f", "rawvideo", "-pix_fmt", "bgra",
            "-s", size_arg, "-r", "60",
            "-i", "pipe:0",
            "-an",
            "-c:v", "libx264", "-preset", "slow", "-crf", "18",
            "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
            str(tmp_mp4),
        ],
        stdin=comp_proc.stdout,
        stderr=subprocess.PIPE,
    )
    comp_proc.stdout.close()
    _, ff_err = ff_proc.communicate()
    _, comp_err = comp_proc.communicate()
    if comp_proc.returncode != 0:
        raise RuntimeError(f"capture-compose failed: {comp_err.decode()}")
    if ff_proc.returncode != 0:
        raise RuntimeError(f"ffmpeg failed: {ff_err.decode()}")

    shutil.move(str(tmp_mp4), str(out_mp4))
    size_mb = out_mp4.stat().st_size / (1024 * 1024)
    print(f"  wrote macos/site/demo.mp4 ({size_mb:.2f} MB)")


# ---------------------------------------------------------------------------
# Scene 4: macos/site/og.jpg (1200x630 Open Graph / social preview card)
# ---------------------------------------------------------------------------

def capture_og(tmp: Path):
    print("[og] Rendering 1200x630 Open Graph social preview card...")
    chrome = None
    for cand in (
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        shutil.which("google-chrome"),
        shutil.which("chromium"),
    ):
        if cand and Path(cand).is_file():
            chrome = str(cand)
            break
    if not chrome:
        raise RuntimeError("No Chromium-based browser found to render og.jpg")

    work = tmp / "og"
    work.mkdir()
    icon_b64 = base64.b64encode((SITE / "apple-touch-icon.png").read_bytes()).decode()
    shot_b64 = base64.b64encode((SITE / "switcher.webp").read_bytes()).decode()
    html_src = f"""<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
  html, body {{
    width: 1200px;
    height: 630px;
    overflow: hidden;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", sans-serif;
    -webkit-font-smoothing: antialiased;
    background: radial-gradient(120% 100% at 15% 15%, #ffffff 0%, #f5f5f7 65%, #ededf0 100%);
    color: #0a0a0a;
  }}
  .card {{
    position: relative;
    width: 1200px;
    height: 630px;
    padding: 64px 0 46px 68px;
    display: flex;
    flex-direction: column;
    justify-content: space-between;
  }}
  .left {{
    width: 454px;
    z-index: 2;
  }}
  .brand {{
    display: flex;
    align-items: center;
    gap: 14px;
    margin-bottom: 34px;
    margin-top: 40px;
  }}
  .brand img {{
    width: 56px;
    height: 56px;
    border-radius: 13px;
    box-shadow: 0 6px 18px rgba(0,0,0,0.14);
  }}
  .brand-name {{
    font-size: 27px;
    font-weight: 700;
    letter-spacing: -0.025em;
  }}
  .brand-pill {{
    margin-left: 2px;
    padding: 4px 11px;
    border-radius: 999px;
    background: #e9e9ec;
    color: #57575c;
    font-family: "SF Mono", ui-monospace, Menlo, monospace;
    font-size: 13px;
    font-weight: 500;
  }}
  h1 {{
    font-size: 56px;
    font-weight: 760;
    line-height: 1.04;
    letter-spacing: -0.038em;
    margin-bottom: 20px;
  }}
  .sub {{
    max-width: 432px;
    font-size: 21px;
    line-height: 1.42;
    color: #4f4f55;
    margin-bottom: 34px;
    letter-spacing: -0.01em;
  }}
  .pills {{
    display: flex;
    gap: 10px;
    align-items: center;
  }}
  .pill {{
    padding: 9px 15px;
    border-radius: 999px;
    font-family: "SF Mono", ui-monospace, Menlo, monospace;
    font-size: 13px;
    font-weight: 500;
    white-space: nowrap;
  }}
  .pill-dark {{
    background: #0a0a0a;
    color: #ffffff;
  }}
  .pill-light {{
    background: #ffffff;
    color: #242428;
    border: 1px solid #dedee3;
    box-shadow: 0 2px 6px rgba(0,0,0,0.03);
  }}
  .foot {{
    font-family: "SF Mono", ui-monospace, Menlo, monospace;
    font-size: 15px;
    color: #7c7c84;
    letter-spacing: 0.01em;
  }}
  .shot {{
    position: absolute;
    top: 38px;
    left: 530px;
    width: 790px;
    height: auto;
    z-index: 1;
    pointer-events: none;
  }}
</style>
</head>
<body>
  <div class="card">
    <div class="left">
      <div class="brand">
        <img src="data:image/png;base64,{icon_b64}" alt="">
        <span class="brand-name">Shoe</span>
        <span class="brand-pill">macOS 14+</span>
      </div>
      <h1>The persistent<br>terminal for Mac.</h1>
      <p class="sub">Local &amp; SSH sessions keep running when you quit, sleep, or switch networks.</p>
      <div class="pills">
        <span class="pill pill-dark">75 ms startup</span>
        <span class="pill pill-light">31 MiB idle</span>
        <span class="pill pill-light">MIT open source</span>
      </div>
    </div>
    <div class="foot">screenisland.com/shoe</div>
    <img class="shot" src="data:image/webp;base64,{shot_b64}" alt="">
  </div>
</body>
</html>"""

    html_file = work / "og.html"
    png_file = work / "og.png"
    out_jpg = SITE / "og.jpg"
    html_file.write_text(html_src, "utf-8")

    subprocess.run([
        chrome, "--headless=new", "--disable-gpu", "--hide-scrollbars",
        "--force-device-scale-factor=2", "--window-size=1200,630",
        f"--screenshot={png_file}", html_file.as_uri(),
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    subprocess.run([
        "ffmpeg", "-y", "-v", "error", "-i", str(png_file),
        "-vf", "scale=1200:630:flags=lanczos", "-q:v", "3", str(out_jpg),
    ], check=True)
    size_kb = out_jpg.stat().st_size // 1024
    print(f"  wrote macos/site/og.jpg ({size_kb} KB)")


def main():
    parser = argparse.ArgumentParser(description="Capture Shoe screenshots and demo video.")
    parser.add_argument(
        "targets",
        nargs="*",
        default=["all"],
        choices=["all", "splits", "switcher", "demo", "og"],
        help="Which media assets to regenerate (default: all).",
    )
    parser.add_argument("--bin", dest="shoe_bin", help="Path to shoe binary.")
    args = parser.parse_args()

    targets = ["splits", "switcher", "demo", "og"] if "all" in args.targets else args.targets
    need_shoe = any(t in ("splits", "switcher", "demo") for t in targets)
    shoe = find_shoe(args.shoe_bin) if need_shoe else None
    if shoe is not None:
        print(f"Using Shoe binary: {shoe}")

    with tempfile.TemporaryDirectory(prefix="shoe-capture-") as td:
        tmp = Path(td)
        driver = composer = None
        if need_shoe:
            driver, composer = compile_tools(tmp)
        if "splits" in targets:
            capture_splits(shoe, driver, tmp)
        if "switcher" in targets:
            capture_switcher(shoe, driver, tmp)
        if "demo" in targets:
            capture_demo(shoe, driver, composer, tmp)
        if "og" in targets:
            capture_og(tmp)


if __name__ == "__main__":
    main()
