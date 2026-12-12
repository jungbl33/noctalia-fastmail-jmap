#!/usr/bin/env python3
"""Behavioral contract tests for aerc-open-mail."""

from __future__ import annotations

import contextlib
import json
import os
import pathlib
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
from collections.abc import Iterator

BIN_PATH = sys.argv[1]
RUNTIME_SHELL = sys.argv[2]


def run_cmd(args: list[str], env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [BIN_PATH, *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )


def write_stub(path: pathlib.Path, body: str) -> pathlib.Path:
    path.write_text(f"#!{RUNTIME_SHELL}\n{body}\n", encoding="utf-8")
    path.chmod(0o755)
    return path


@contextlib.contextmanager
def mock_ipc(
    sock_path: pathlib.Path,
    replies: list[object],
    *,
    ping_reply: object = None,
) -> Iterator[list[object]]:
    requests: list[object] = []
    stop_event = threading.Event()
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(sock_path))
    srv.listen(8)
    srv.settimeout(0.05)
    reply_idx = 0
    ping_resp: object = {"error": ""} if ping_reply is None else ping_reply
    thread_errors: list[BaseException] = []

    def loop() -> None:
        nonlocal reply_idx
        try:
            while not stop_event.is_set():
                try:
                    conn, _ = srv.accept()
                except TimeoutError:
                    continue
                except OSError:
                    break
                with conn:
                    conn.settimeout(2.0)
                    with conn.makefile("r", encoding="utf-8") as reader:
                        raw = reader.readline()
                    if not raw:
                        continue
                    req = json.loads(raw)
                    requests.append(req.get("arguments"))
                    if req.get("arguments") == []:
                        resp = ping_resp
                    elif reply_idx < len(replies):
                        resp = replies[reply_idx]
                        reply_idx += 1
                    else:
                        resp = {"error": ""}
                    if isinstance(resp, bytes):
                        conn.sendall(resp)
                    elif resp is not None:
                        conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except BaseException as exc:
            thread_errors.append(exc)

    thread = threading.Thread(target=loop, daemon=True)
    thread.start()
    try:
        yield requests
    finally:
        stop_event.set()
        srv.close()
        thread.join(timeout=2)
        if thread_errors:
            raise AssertionError(f"mock_ipc server thread failed: {thread_errors[0]!r}") from thread_errors[0]


def test_live_socket(root: pathlib.Path) -> None:
    """Live socket sends :view-uid and focuses the existing Niri window without launching Ghostty."""
    live_dir = root / "live"
    live_dir.mkdir()
    niri_log = live_dir / "niri.log"
    ghostty_log = live_dir / "ghostty.log"
    write_stub(
        live_dir / "niri",
        'if [ "$1" = "msg" ] && [ "$2" = "--json" ] && [ "$3" = "windows" ]; then\n'
        '  printf \'[{"id": 42, "app_id": "com.jungbl33.aerc", "title": "aerc"}]\\n\'\n'
        '  exit 0\n'
        'fi\n'
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(niri_log))}\n'
        'exit 0',
    )
    ghostty_stub = write_stub(
        live_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(ghostty_log))}\nexit 0',
    )

    with mock_ipc(live_dir / "aerc.sock", [{"error": ""}]) as reqs:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(live_dir),
            PATH=str(live_dir),
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_stub),
            AERC_OPEN_MAIL_AERC="/bin/sh",
        )
        res = run_cmd(["M123"], env)
        assert res.returncode == 0, res.stderr
        assert reqs == [[":view-uid", "-a", "Fastmail", "-f", "Inbox", "--", "M123"]], reqs
        assert not ghostty_log.exists(), "should not launch ghostty when socket is live"
        assert "action focus-window --id 42" in niri_log.read_text(encoding="utf-8")

        for email_id in ("-p", "__inbox__", "A" * 255):
            result = run_cmd(["--", email_id], env)
            assert result.returncode == 0, result.stderr
            assert reqs[-1][-2:] == ["--", email_id], reqs

        # Focusing without an email_id pings the live instance without calling :view-uid.
        res_ping = run_cmd([], env)
        assert res_ping.returncode == 0, res_ping.stderr
        assert reqs[-1] == [], reqs


def test_cold_start(root: pathlib.Path) -> None:
    """Cold start launches Ghostty with custom class and retries until message store is ready."""
    cold_dir = root / "cold"
    cold_dir.mkdir()
    sock = cold_dir / "aerc.sock"
    cold_ghostty_log = cold_dir / "ghostty.log"
    ghostty_cold = write_stub(
        cold_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(cold_ghostty_log))}\nexit 0',
    )

    cancel_delay = threading.Event()
    server_done = threading.Event()
    recorded: list[list[object]] = []

    def delayed_server() -> None:
        if cancel_delay.wait(0.2):
            return
        with mock_ipc(sock, [{"error": "message store not ready"}, {"error": ""}]) as reqs:
            recorded.append(reqs)
            server_done.wait(timeout=5.0)

    starter = threading.Thread(target=delayed_server, daemon=True)
    starter.start()
    try:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(cold_dir),
            PATH="",
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_cold),
            AERC_OPEN_MAIL_AERC="/bin/sh",
            AERC_OPEN_MAIL_WAIT_SECONDS="3.0",
        )
        res = run_cmd(["M456"], env)
        assert res.returncode == 0, res.stderr
    finally:
        cancel_delay.set()
        server_done.set()
        starter.join(timeout=2)

    assert recorded and len(recorded[0]) == 2, f"expected 2 attempts (not ready + ok), got {recorded}"
    assert recorded[0][0] == [":view-uid", "-a", "Fastmail", "-f", "Inbox", "--", "M456"]
    g_args = cold_ghostty_log.read_text(encoding="utf-8")
    assert "--class=com.jungbl33.aerc" in g_args, g_args
    assert "--gtk-single-instance=false" in g_args, g_args
    assert "--title=aerc" in g_args, g_args


def test_empty_ipc_reply(root: pathlib.Path) -> None:
    """Empty IPC reply fails as a protocol error without spawning a duplicate Ghostty/aerc."""
    eof_dir = root / "eof"
    eof_dir.mkdir()
    eof_ghostty_log = eof_dir / "ghostty.log"
    ghostty_eof = write_stub(
        eof_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(eof_ghostty_log))}\nexit 0',
    )

    with mock_ipc(eof_dir / "aerc.sock", [None]) as reqs:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(eof_dir),
            PATH="",
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_eof),
            AERC_OPEN_MAIL_AERC="/bin/sh",
            AERC_OPEN_MAIL_WAIT_SECONDS="2.0",
        )
        res = run_cmd(["M789"], env)
        assert res.returncode == 1, res.returncode
        assert "empty IPC response" in res.stderr, res.stderr
        assert len(reqs) == 1, reqs
        assert not eof_ghostty_log.exists(), "empty IPC reply must not launch a duplicate aerc"


def test_non_dict_ipc_reply(root: pathlib.Path) -> None:
    """Non-object JSON IPC reply returns a clean protocol error rather than raising AttributeError."""
    bad_dir = root / "non-dict"
    bad_dir.mkdir()
    ghostty_log = bad_dir / "ghostty.log"
    ghostty_stub = write_stub(
        bad_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(ghostty_log))}\nexit 0',
    )

    with mock_ipc(bad_dir / "aerc.sock", [["unexpected-list"]]) as reqs:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(bad_dir),
            PATH="",
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_stub),
            AERC_OPEN_MAIL_AERC="/bin/sh",
        )
        res = run_cmd(["M900"], env)
        assert res.returncode == 1, res.returncode
        assert "unexpected IPC JSON response type: list" in res.stderr, res.stderr
        assert len(reqs) == 1, reqs
        assert not ghostty_log.exists(), "non-dict IPC reply must not launch a duplicate aerc"


def test_no_email_id_ipc_error(root: pathlib.Path) -> None:
    """No-email_id ping reports IPC errors with exit 1 when Niri did not focus an existing window."""
    err_dir = root / "ping-err"
    err_dir.mkdir()
    ghostty_log = err_dir / "ghostty.log"
    ghostty_stub = write_stub(
        err_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(ghostty_log))}\nexit 0',
    )

    with mock_ipc(err_dir / "aerc.sock", [], ping_reply={"error": "broken ipc"}) as reqs:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(err_dir),
            PATH="",
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_stub),
            AERC_OPEN_MAIL_AERC="/bin/sh",
        )
        res = run_cmd([], env)
        assert res.returncode == 1, res.returncode
        assert "broken ipc" in res.stderr, res.stderr
        assert reqs == [[]], reqs
        assert not ghostty_log.exists(), "IPC error must not launch a duplicate aerc"


def test_post_connect_ipc_io_error(root: pathlib.Path) -> None:
    """Post-connect I/O or decode failure returns exit 1 without spawning a duplicate Ghostty/aerc."""
    io_dir = root / "io-err"
    io_dir.mkdir()
    ghostty_log = io_dir / "ghostty.log"
    ghostty_stub = write_stub(
        io_dir / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(ghostty_log))}\nexit 0',
    )

    with mock_ipc(io_dir / "aerc.sock", [b"\xff\xfe\n"]) as reqs:
        env = dict(
            os.environ,
            XDG_RUNTIME_DIR=str(io_dir),
            PATH="",
            AERC_OPEN_MAIL_GHOSTTY=str(ghostty_stub),
            AERC_OPEN_MAIL_AERC="/bin/sh",
            AERC_OPEN_MAIL_WAIT_SECONDS="1.0",
        )
        res = run_cmd(["M950"], env)
        assert res.returncode == 1, res.returncode
        assert "IPC read/write error" in res.stderr, res.stderr
        assert len(reqs) == 1, reqs
        assert not ghostty_log.exists(), "post-connect I/O error must not launch a duplicate aerc"


def test_ipc_failures_do_not_launch(root: pathlib.Path) -> None:
    runtime = root / "unusable"
    runtime.mkdir()
    # Keep the stub and its log accessible even when the socket directory is inaccessible.
    ghostty_log = root / "ghostty.log"
    ghostty_stub = write_stub(
        root / "ghostty",
        f'printf \'%s\\n\' "$*" >> {shlex.quote(str(ghostty_log))}\nexit 0',
    )
    env = dict(
        os.environ,
        XDG_RUNTIME_DIR=str(runtime),
        PATH="",
        AERC_OPEN_MAIL_GHOSTTY=str(ghostty_stub),
        AERC_OPEN_MAIL_AERC=RUNTIME_SHELL,
        AERC_OPEN_MAIL_WAIT_SECONDS="0",
    )
    with mock_ipc(runtime / "aerc.sock", [{}, {"error": None}, {"error": False}]) as reqs:
        for _ in range(3):
            res = run_cmd(["M1"], env)
            assert res.returncode == 1 and "IPC error field type" in res.stderr, res
        res = run_cmd([], env)
        assert res.returncode == 1 and "could not focus" in res.stderr, res
        assert len(reqs) == 4, reqs
    assert not ghostty_log.exists(), "malformed IPC replies or failed focus must not launch Ghostty"
    if os.geteuid() != 0:
        runtime.chmod(0o600)
        try:
            res = run_cmd(["M2"], env)
            assert res.returncode == 1 and "IPC connection error" in res.stderr, res
            assert "Permission denied" in res.stderr, res
        finally:
            runtime.chmod(0o700)
        assert not ghostty_log.exists(), "IPC permission errors must not launch Ghostty"


def test_arg_and_env_validation(root: pathlib.Path) -> None:
    """Validation rejects invalid JMAP IDs, template expressions, bogus flags, and invalid wait seconds with exit 2."""
    val_dir = root / "validation"
    val_dir.mkdir()
    env = dict(
        os.environ,
        XDG_RUNTIME_DIR=str(val_dir),
        PATH="",
        AERC_OPEN_MAIL_GHOSTTY="/bin/false",
        AERC_OPEN_MAIL_AERC="/bin/false",
    )
    for bad_id in ("", "bad id", "x\n", "a.b", "한", "{{.Account}}", "M" * 256):
        result = run_cmd(["--", bad_id], env)
        assert result.returncode == 2 and "invalid email ID" in result.stderr, result
    for option in ("--folder", "--account"):
        assert run_cmd([option, "{{.Account}}", "M1"], env).returncode == 2
    res_bad_flag = run_cmd(["--bogus-flag"], env)
    assert res_bad_flag.returncode == 2, res_bad_flag.returncode
    for bad_wait in ("not-a-number", "-1", "nan", "inf"):
        res_bad_wait = run_cmd(["M1"], dict(env, AERC_OPEN_MAIL_WAIT_SECONDS=bad_wait))
        assert res_bad_wait.returncode == 2, (bad_wait, res_bad_wait.returncode)


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        test_live_socket(root)
        test_cold_start(root)
        test_empty_ipc_reply(root)
        test_non_dict_ipc_reply(root)
        test_no_email_id_ipc_error(root)
        test_post_connect_ipc_io_error(root)
        test_ipc_failures_do_not_launch(root)
        test_arg_and_env_validation(root)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
