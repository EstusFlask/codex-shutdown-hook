@echo off
setlocal
set "shutdown_hook_action=Install"
if /i "%~1"=="uninstall" set "shutdown_hook_action=Uninstall"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0shutdown-hook.ps1" -Action %shutdown_hook_action%
set "shutdown_hook_exit=%ERRORLEVEL%"
echo(
pause
exit /b %shutdown_hook_exit%
