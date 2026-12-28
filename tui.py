#!/usr/bin/env python3
"""Interactive TUI for ios2tvos (iOS, ARM macOS, and ARM Steam macOS -> tvOS)."""

import curses
import os
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
IOS2TVOS = os.path.join(SCRIPT_DIR, "ios2tvos.py")

MODES = [
    ("iOS (.ipa / .app) -> tvOS", "Convert a decrypted iOS IPA/app to tvOS"),
    ("ARM macOS Game (.app) -> tvOS", "Convert an Apple Silicon macOS game to tvOS"),
    ("ARM Steam macOS Game (.app) -> tvOS", "Convert an ARM macOS Steam game with Steamworks shims"),
    ("Deploy .app to Apple TV (SSH)", "Copy, sign with ldid, uicache, and launch on Apple TV"),
    ("Quit", "Exit"),
]


def prompt_input(stdscr, y, label, default=""):
    curses.echo()
    curses.curs_set(1)
    stdscr.move(y, 2)
    stdscr.clrtoeol()
    stdscr.addstr(y, 2, f"{label}" + (f" [{default}]" if default else "") + ": ")
    stdscr.refresh()
    raw = stdscr.getstr(y, len(label) + (len(default) + 3 if default else 0) + 4, 256).decode("utf-8", errors="replace").strip()
    curses.noecho()
    curses.curs_set(0)
    return raw or default


def run_and_show(stdscr, cmd, title="Running..."):
    stdscr.clear()
    stdscr.addstr(1, 2, title, curses.A_BOLD)
    stdscr.addstr(2, 2, "$ " + " ".join(cmd), curses.A_DIM)
    stdscr.refresh()
    curses.def_prog_mode()
    curses.endwin()
    print(f"\n=== {title} ===")
    print("$ " + " ".join(cmd) + "\n")
    rc = subprocess.call(cmd)
    input("\nPress Enter to return to TUI...")
    curses.reset_prog_mode()
    stdscr.refresh()
    return rc


def main(stdscr):
    curses.curs_set(0)
    idx = 0
    while True:
        stdscr.clear()
        h, w = stdscr.getmaxyx()
        stdscr.addstr(1, 2, "tvOS Port Tools — iOS & ARM macOS to tvOS Porter", curses.A_BOLD)
        stdscr.addstr(2, 2, "Use Up/Down arrows and Enter to select:", curses.A_DIM)

        for i, (name, desc) in enumerate(MODES):
            y = 4 + i * 2
            if y >= h - 2:
                break
            attr = curses.A_REVERSE if i == idx else curses.A_NORMAL
            stdscr.addstr(y, 4, f" {name} ", attr)
            stdscr.addstr(y + 1, 6, desc, curses.A_DIM)

        stdscr.refresh()
        ch = stdscr.getch()
        if ch in (curses.KEY_UP, ord("k")):
            idx = (idx - 1) % len(MODES)
        elif ch in (curses.KEY_DOWN, ord("j")):
            idx = (idx + 1) % len(MODES)
        elif ch in (10, 13, curses.KEY_ENTER):
            if idx == len(MODES) - 1:
                break
            stdscr.clear()
            stdscr.addstr(1, 2, MODES[idx][0], curses.A_BOLD)
            if idx in (0, 1, 2):
                src = prompt_input(stdscr, 3, "Input path (.ipa or .app)")
                if not src:
                    continue
                base = os.path.splitext(os.path.basename(src.rstrip("/")))[0]
                jb_mode = prompt_input(stdscr, 4, "Target mode (1=Jailbreak Rootful/Rootless, 2=Jailbreakless .ipa)", "1")
                is_jailbreakless = jb_mode.strip() == "2"
                default_out = os.path.join(SCRIPT_DIR, "out", f"{base}.ipa" if is_jailbreakless else f"{base}.app")
                out = prompt_input(stdscr, 5, "Output path", default_out)
                min_tvos = prompt_input(stdscr, 6, "Minimum tvOS version", "13.0")
                cmd = [sys.executable, IOS2TVOS, src, "-o", out, "--min-tvos", min_tvos]
                if idx == 2:
                    cmd.append("--steam-compat")
                if not is_jailbreakless:
                    save_dir = prompt_input(stdscr, 7, "Persistent save dir (optional)", f"/var/mobile/Documents/{base}Saves")
                    if save_dir:
                        cmd.extend(["--steam-save-dir", save_dir])
                run_and_show(stdscr, cmd, MODES[idx][0])
            elif idx == 3:
                app_path = prompt_input(stdscr, 3, "Local .app path")
                if not app_path:
                    continue
                host = prompt_input(stdscr, 4, "Apple TV SSH target", "mobile@192.168.100.149")
                app_name = os.path.basename(app_path.rstrip("/"))
                cmd = [
                    "bash", "-c",
                    f'scp -r "{app_path}" {host}:/tmp/ && '
                    f'ssh -t {host} "sudo rm -rf /Applications/{app_name} && '
                    f'sudo mv /tmp/{app_name} /Applications/{app_name} && '
                    f'sudo ldid -S /Applications/{app_name}/* 2>/dev/null; '
                    f'uicache -p /Applications/{app_name}"'
                ]
                run_and_show(stdscr, cmd, "Deploying to Apple TV")


if __name__ == "__main__":
    curses.wrapper(main)
