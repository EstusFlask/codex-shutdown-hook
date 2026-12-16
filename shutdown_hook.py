"""Install and handle one-shot Windows shutdown hooks for local Codex."""

import argparse
from contextlib import closing
import ctypes
from ctypes import wintypes
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import tempfile


DATA_DIRECTORY = "codex-shutdown-hook"
EVENTS = ("UserPromptSubmit", "Stop", "Interrupt")
MODES = {"CODEX_SHUTDOWN=PREVIEW": "preview", "CODEX_SHUTDOWN=ON": "shutdown"}
DELAY_SECONDS = 120


class Luid(ctypes.Structure):
    _fields_ = [("low", wintypes.DWORD), ("high", wintypes.LONG)]


class TokenPrivileges(ctypes.Structure):
    _fields_ = [
        ("count", wintypes.DWORD),
        ("luid", Luid),
        ("attributes", wintypes.DWORD),
    ]


def schedule_shutdown():
    security = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    security.OpenProcessToken.argtypes = [
        wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)
    ]
    security.LookupPrivilegeValueW.argtypes = [
        wintypes.LPCWSTR, wintypes.LPCWSTR, ctypes.POINTER(Luid)
    ]
    security.AdjustTokenPrivileges.argtypes = [
        wintypes.HANDLE, wintypes.BOOL, ctypes.POINTER(TokenPrivileges),
        wintypes.DWORD, ctypes.c_void_p, ctypes.c_void_p
    ]
    security.InitiateSystemShutdownExW.argtypes = [
        wintypes.LPWSTR, wintypes.LPWSTR, wintypes.DWORD,
        wintypes.BOOL, wintypes.BOOL, wintypes.DWORD
    ]

    token = wintypes.HANDLE()
    token_adjust_privileges = 0x20
    token_query = 0x08
    if not security.OpenProcessToken(
        kernel.GetCurrentProcess(), token_adjust_privileges | token_query, ctypes.byref(token)
    ):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        privilege = Luid()
        if not security.LookupPrivilegeValueW(None, "SeShutdownPrivilege", ctypes.byref(privilege)):
            raise ctypes.WinError(ctypes.get_last_error())
        se_privilege_enabled = 0x02
        privileges = TokenPrivileges(1, privilege, se_privilege_enabled)
        ctypes.set_last_error(0)
        adjusted = security.AdjustTokenPrivileges(
            token, False, ctypes.byref(privileges), 0, None, None
        )
        adjustment_error = ctypes.get_last_error()
        if not adjusted or adjustment_error:
            raise ctypes.WinError(adjustment_error)
        reason_planned_other = 0x80000000
        scheduled = security.InitiateSystemShutdownExW(
            None, "Codex task completed. Run shutdown.exe /a to cancel.",
            DELAY_SECONDS, False, False, reason_planned_other
        )
        if not scheduled:
            raise ctypes.WinError(ctypes.get_last_error())
    finally:
        kernel.CloseHandle(token)


def handle_event(payload, state_path, request_shutdown):
    event = payload.get("hook_event_name")
    session = payload.get("session_id")
    turn = payload.get("turn_id")
    if event not in EVENTS or not all(isinstance(value, str) and value for value in (session, turn)):
        return {}

    if event == "UserPromptSubmit":
        prompt = payload.get("prompt")
        if not isinstance(prompt, str):
            return {}
        first_line, _, task = prompt.partition("\n")
        # The desktop composer can serialize a newline as a Markdown hard break.
        mode = MODES.get(first_line.strip().removesuffix("\\"))
        if not mode or not task.strip():
            return {}
        state_path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(state_path)) as db, db:
            db.execute(
                """CREATE TABLE IF NOT EXISTS armed (
                       session TEXT, turn TEXT, mode TEXT, marker TEXT,
                       PRIMARY KEY (session, turn)
                   )"""
            )
            marker = "CODEX_SHUTDOWN_COMPLETE_" + secrets.token_hex(16)
            db.execute("INSERT OR IGNORE INTO armed VALUES (?, ?, ?, ?)", (session, turn, mode, marker))
            mode, marker = db.execute(
                "SELECT mode, marker FROM armed WHERE session = ? AND turn = ?", (session, turn)
            ).fetchone()
        return {
            "systemMessage": f"Shutdown hook armed for this turn ({mode}).",
            "hookSpecificOutput": {
                "hookEventName": event,
                "additionalContext": (
                    f"The user enabled Codex shutdown mode {mode} for this turn. "
                    "Perform the task after the first line of the prompt. "
                    "After the entire task succeeds, append this exact marker as a plain, "
                    f"standalone final line of your final answer: {marker}\n"
                    "Omit the marker for blocked, incomplete, or failed work and when asking a question. "
                    "The local Stop hook handles the action."
                ),
            },
        }

    if not state_path.is_file():
        return {}
    with closing(sqlite3.connect(state_path)) as db, db:
        armed = db.execute(
            "DELETE FROM armed WHERE session = ? AND turn = ? RETURNING mode, marker",
            (session, turn),
        ).fetchone()
    if armed is None:
        return {}

    mode, marker = armed
    message = payload.get("last_assistant_message")
    lines = message.strip().splitlines() if isinstance(message, str) else []
    if event == "Interrupt":
        result = "Shutdown request cleared because the turn was interrupted."
    elif not lines or lines[-1].strip() != marker:
        result = "Shutdown skipped because the reply had no completion marker."
    elif mode == "preview":
        result = "Shutdown preview matched. Windows was not asked to shut down."
    elif mode == "shutdown":
        try:
            request_shutdown()
            result = f"Windows shutdown requested in {DELAY_SECONDS}s. Cancel with shutdown.exe /a."
        except OSError as error:
            result = f"Windows rejected the shutdown request: {error}"
    else:
        return {}

    receipt = {
        "time": datetime.now(timezone.utc).isoformat(),
        "session_id": session,
        "turn_id": turn,
        "result": result,
    }
    try:
        write_atomic(state_path.with_name("last-result.json"), json.dumps(receipt, indent=2).encode("utf-8"))
    except OSError as error:
        print(f"Could not save shutdown hook result: {error}", file=sys.stderr)
    return {"systemMessage": result}


def write_atomic(path, contents):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temporary:
        pending = Path(temporary.name)
        temporary.write(contents)
    try:
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)


def config_bytes(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return b""


def powershell_literal(value):
    return "'" + str(value).replace("'", "''") + "'"


def update_installation(codex_home, install):
    data_dir = codex_home / DATA_DIRECTORY
    installed_script = data_dir / "shutdown_hook.py"
    state_path = data_dir / "armed.sqlite3"
    config_path = codex_home / "hooks.json"
    original = config_bytes(config_path)
    config = json.loads(original.decode("utf-8-sig")) if original else {}
    events = config.setdefault("hooks", {})

    # Match the stable script and state paths even after a Python upgrade.
    arguments = f" {powershell_literal(installed_script)} hook {powershell_literal(state_path)}"
    command = f"& {powershell_literal(sys.executable)}{arguments}"
    changed = False
    for event in EVENTS:
        groups = events.get(event, [])
        updated_groups = []
        for group in groups:
            handlers = [
                handler for handler in group["hooks"]
                if not (
                    handler.get("type") == "command"
                    and handler.get("command", "").endswith(arguments)
                )
            ]
            if handlers == group["hooks"]:
                updated_groups.append(group)
            elif handlers:
                updated_groups.append({**group, "hooks": handlers})
        if install:
            handler = {"type": "command", "command": command, "timeout": 2 if event == "Interrupt" else 10}
            updated_groups.append({"hooks": [handler]})
        if updated_groups != groups:
            changed = True
            if updated_groups:
                events[event] = updated_groups
            else:
                events.pop(event, None)

    if install:
        script_contents = Path(__file__).read_bytes()
        data_dir.mkdir(parents=True, exist_ok=True)
        if config_bytes(installed_script) != script_contents:
            write_atomic(installed_script, script_contents)
    if changed:
        if config_bytes(config_path) != original:
            raise ValueError(f"{config_path} changed during setup. Run the command again.")
        write_atomic(config_path, (json.dumps(config, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))

    if install:
        print(f"Hooks: {config_path}\nReview the three shutdown_hook.py definitions in Codex before use.")
    else:
        print(f"Shutdown hooks unregistered. Local files and results are kept in {data_dir}.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    codex_home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    for action in ("install", "uninstall"):
        setup = commands.add_parser(action, help=f"{action} the shutdown hooks")
        setup.add_argument("--codex-home", type=Path, default=codex_home)
    hook = commands.add_parser("hook")
    hook.add_argument("state_path", type=Path)
    args = parser.parse_args()
    if sys.platform != "win32":
        parser.error("Windows is required")
    if sqlite3.sqlite_version_info < (3, 35):
        parser.error("SQLite 3.35 or newer is required. Use Python 3.11 or newer.")

    if args.action in ("install", "uninstall"):
        try:
            update_installation(args.codex_home.resolve(), install=args.action == "install")
        except (OSError, TypeError, ValueError, KeyError, AttributeError) as error:
            parser.exit(1, f"Hook setup failed: {error}\n")
        return

    try:
        payload = json.load(sys.stdin.buffer)
        result = handle_event(payload, args.state_path, schedule_shutdown) if isinstance(payload, dict) else {}
    except (OSError, ValueError, sqlite3.Error) as error:
        result = {"systemMessage": f"Shutdown hook could not complete: {error}"}
    print(json.dumps(result))


if __name__ == "__main__":
    main()
