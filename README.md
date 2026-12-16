# Codex Shutdown Hook

Schedule a Windows shutdown when a task finishes in a local Codex conversation. The hook is opt-in for one turn at a time and runs independently of Codex skills.

## Install on Windows

1. Download the [ZIP](https://github.com/EstusFlask/codex-shutdown-hook/archive/refs/heads/main.zip) and extract it, or clone the repository.
2. Double-click [`install.bat`](install.bat) in the extracted folder. It uses the Windows PowerShell that ships with Windows. No Python or separate PowerShell installation is required.
3. In the Codex desktop app, open **Settings → Hooks**. Review and trust the three entries for `shutdown-hook.ps1`: `UserPromptSubmit`, `Stop`, and `Interrupt`. Reopen Codex if the entries do not appear. CLI users can review them with `/hooks`. [Codex hooks and trust](https://learn.chatgpt.com/docs/hooks#review-and-trust-hooks)

The installer copies the script into `%CODEX_HOME%\codex-shutdown-hook` and merges its entries into `%CODEX_HOME%\hooks.json`. If `CODEX_HOME` is unset, it uses `%USERPROFILE%\.codex`. Double-click the installer from a newer copy to upgrade. It replaces this repository's previous Python registrations. If you configured a separate shutdown hook, disable it before enabling these entries.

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

```cmd
install.bat uninstall
```

This unregisters the three entries while retaining the installed script and local results. The latest result stores the session and turn IDs. Each request keeps a completion marker until the turn stops or is interrupted. The script sends no data over the network.
