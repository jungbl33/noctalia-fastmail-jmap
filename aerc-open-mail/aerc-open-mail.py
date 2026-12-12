#!/usr/bin/env python3
"""Open aerc (optionally focusing a specific JMAP email UID) inside Niri."""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from typing import Literal

APP_CLASS = "com.jungbl33.aerc"
IpcStatus = Literal["ok", "not_ready", "error", "unreachable"]


def default_sock_path() -> str:
    runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return os.path.join(runtime_dir, "aerc.sock")


def resolve_executable(candidate: str | None, fallback_name: str) -> str | None:
    return shutil.which(candidate or fallback_name)


def validate_email_id(email_id: str | None) -> str | None:
    if email_id is None:
        return None
    # aerc expands templates before parsing the quoted IPC arguments.
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,255}", email_id):
        raise ValueError(f"invalid email ID: {email_id!r}")
    return email_id


def send_ipc(sock_path: str, arguments: list[str]) -> tuple[IpcStatus, str | None]:
    payload = (json.dumps({"arguments": arguments}) + "\n").encode("utf-8")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(2.0)
        try:
            conn.connect(sock_path)
        except (FileNotFoundError, ConnectionRefusedError) as exc:
            return "unreachable", str(exc)
        except OSError as exc:
            return "error", f"IPC connection error: {exc}"
        try:
            conn.sendall(payload)
            with conn.makefile("r", encoding="utf-8") as reader:
                line = reader.readline()
        except (OSError, UnicodeDecodeError) as exc:
            return "error", f"IPC read/write error: {exc}"

    if not line:
        return "error", "empty IPC response"

    try:
        resp = json.loads(line)
    except json.JSONDecodeError as exc:
        return "error", f"invalid IPC JSON response: {exc}"

    if not isinstance(resp, dict):
        return "error", f"unexpected IPC JSON response type: {type(resp).__name__}"

    raw_err = resp.get("error")
    if not isinstance(raw_err, str):
        return "error", f"unexpected IPC error field type: {type(raw_err).__name__}"
    if raw_err == "":
        return "ok", None
    if raw_err == "message store not ready":
        return "not_ready", raw_err
    return "error", raw_err


def find_aerc_window_id(windows: object) -> int | None:
    if not isinstance(windows, list):
        return None

    fallback_id: int | None = None
    for win in windows:
        if not isinstance(win, dict):
            continue
        win_id = win.get("id")
        if not isinstance(win_id, int):
            continue
        app_id = win.get("app_id")
        if app_id == APP_CLASS:
            return win_id
        title = str(win.get("title") or "").lower()
        if fallback_id is None and app_id == "com.mitchellh.ghostty" and "aerc" in title:
            fallback_id = win_id
    return fallback_id


def focus_aerc_window(niri_bin: str | None) -> bool:
    if not niri_bin:
        return False
    try:
        out = subprocess.check_output(
            [niri_bin, "msg", "--json", "windows"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=2.0,
        )
        windows = json.loads(out)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return False

    win_id = find_aerc_window_id(windows)
    if win_id is None:
        return False

    try:
        res = subprocess.run(
            [niri_bin, "msg", "action", "focus-window", "--id", str(win_id)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2.0,
            check=False,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def launch_aerc(ghostty_bin: str | None, aerc_bin: str | None) -> None:
    if not ghostty_bin:
        raise RuntimeError("ghostty executable not found")
    if not aerc_bin:
        raise RuntimeError("aerc executable not found")

    subprocess.Popen(
        [
            ghostty_bin,
            f"--class={APP_CLASS}",
            "--gtk-single-instance=false",
            "--title=aerc",
            "-e",
            aerc_bin,
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="aerc-open-mail",
        description="Focus or launch aerc and optionally open a specific JMAP email UID.",
    )
    parser.add_argument("--account", default="Fastmail", help="aerc account name (default: Fastmail)")
    parser.add_argument("--folder", default="Inbox", help="Mailbox name containing the email (default: Inbox)")
    parser.add_argument("email_id", nargs="?", help="Optional JMAP email ID to open via :view-uid")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        email_id = validate_email_id(args.email_id)
    except ValueError as exc:
        print(f"aerc-open-mail: {exc}", file=sys.stderr)
        return 2

    sock_path = default_sock_path()
    ghostty_bin = resolve_executable(os.environ.get("AERC_OPEN_MAIL_GHOSTTY"), "ghostty")
    aerc_bin = resolve_executable(os.environ.get("AERC_OPEN_MAIL_AERC"), "aerc")
    niri_bin = shutil.which("niri")

    raw_wait = os.environ.get("AERC_OPEN_MAIL_WAIT_SECONDS", "12.0")
    try:
        wait_seconds = float(raw_wait)
    except ValueError:
        print(f"aerc-open-mail: invalid AERC_OPEN_MAIL_WAIT_SECONDS: {raw_wait!r}", file=sys.stderr)
        return 2
    if not math.isfinite(wait_seconds) or wait_seconds < 0:
        print(f"aerc-open-mail: AERC_OPEN_MAIL_WAIT_SECONDS must be a non-negative finite number: {raw_wait!r}", file=sys.stderr)
        return 2

    if email_id is None:
        status, detail = send_ipc(sock_path, [])
        if status == "error":
            print(f"aerc-open-mail: {detail}", file=sys.stderr)
            return 1
        if focus_aerc_window(niri_bin):
            return 0
        if status != "unreachable":
            print("aerc-open-mail: could not focus the running aerc window", file=sys.stderr)
            return 1
        try:
            launch_aerc(ghostty_bin, aerc_bin)
        except (OSError, RuntimeError) as exc:
            print(f"aerc-open-mail: {exc}", file=sys.stderr)
            return 1
        return 0

    if any("{{" in arg or arg.startswith("-") for arg in (args.account, args.folder)):
        print("aerc-open-mail: invalid account or folder", file=sys.stderr)
        return 2
    ipc_cmd = [":view-uid", "-a", args.account, "-f", args.folder, "--", email_id]
    launched = False
    deadline: float | None = None
    last_reason = "socket unavailable"

    while True:
        status, detail = send_ipc(sock_path, ipc_cmd)
        match status:
            case "ok":
                focus_aerc_window(niri_bin)
                return 0
            case "error":
                print(f"aerc-open-mail: {detail}", file=sys.stderr)
                return 1
            case "unreachable":
                if not launched:
                    try:
                        launch_aerc(ghostty_bin, aerc_bin)
                    except (OSError, RuntimeError) as exc:
                        print(f"aerc-open-mail: {exc}", file=sys.stderr)
                        return 1
                    launched = True
            case "not_ready":
                pass

        last_reason = detail or "socket unavailable"
        if deadline is None:
            deadline = time.monotonic() + max(0.0, wait_seconds)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(0.15, remaining))

    print(f"aerc-open-mail: timed out waiting for aerc IPC ({last_reason})", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
