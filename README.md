# Codex Shutdown Hook

Schedule a Windows shutdown when a task finishes in a local Codex conversation. The hook is opt-in for one turn at a time and runs independently of Codex skills.

## Install

Requires Windows, local Codex with hook support, and Python 3.11 or newer. Clone this repository or download [`shutdown_hook.py`](shutdown_hook.py). In PowerShell, run this from the directory containing the script:

```powershell
py -3 .\shutdown_hook.py install
```

The installer copies the script into `$CODEX_HOME\codex-shutdown-hook` and merges three entries into `$CODEX_HOME\hooks.json`. If `CODEX_HOME` is unset, it uses `%USERPROFILE%\.codex`. Run the same command from an updated copy to upgrade.

In the desktop app, open **Settings → Hooks**. In the CLI, use `/hooks`. Review and trust the three entries for this script, `UserPromptSubmit`, `Stop`, and `Interrupt`. Reopen Codex if the entries do not appear. If you already have a separate shutdown hook, disable it before enabling these entries. [Codex hooks and trust](https://learn.chatgpt.com/docs/hooks#review-and-trust-hooks)

## Use

Send this in a local Codex conversation to test the hook:

```text
CODEX_SHUTDOWN=PREVIEW
Tell me what 2 + 2 is.
```

Look for **Shutdown preview matched** in the hook output or in `codex-shutdown-hook\last-result.json` under your Codex home.

For a real shutdown, put `CODEX_SHUTDOWN=ON` on the first line and your task on the following lines. The hook binds the request to that conversation and turn. It acts when Codex reports success by putting the requested completion marker on the last line of its final reply. Ordinary turns receive no hook instructions. The preview and live modes both accept the Markdown line break used by the desktop composer.

Interrupting the armed turn clears the request. Once Windows accepts a shutdown, the timer is **120 seconds**. Use `shutdown.exe /a` during the countdown to cancel. Windows lets apps close normally, so unsaved work can block shutdown. [Windows shutdown and cancellation](https://learn.microsoft.com/windows-server/administration/windows-commands/shutdown)

## Uninstall

```powershell
py -3 .\shutdown_hook.py uninstall
```

This unregisters the three entries while retaining the installed script and local results. The local state stores the session and turn IDs, a completion marker while armed, and the latest result. The script sends no data over the network.
