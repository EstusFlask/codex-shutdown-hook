param(
    [ValidateSet('Install', 'Uninstall', 'Hook')]
    [string] $Action = 'Install',
    [string] $CodexHome = $env:CODEX_HOME
)

$ErrorActionPreference = 'Stop'
$script:HookEvents = @('UserPromptSubmit', 'Stop', 'Interrupt')
$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:DelaySeconds = 120

function Write-AtomicText($Path, $Text, [switch] $CreateOnly) {
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, $Text, $script:Utf8)
        try {
            [IO.File]::Move($temporary, $Path)
        } catch [IO.IOException] {
            if (![IO.File]::Exists($Path)) { throw }
            if (!$CreateOnly) {
                [IO.File]::Replace($temporary, $Path, [NullString]::Value)
            }
        }
    } finally {
        [IO.File]::Delete($temporary)
    }
}

function Quote-PowerShellLiteral([string] $Value) {
    return "'" + $Value.Replace("'", "''") + "'"
}

function Update-Registration($Root, $DataDirectory, [bool] $Install) {
    $configPath = [IO.Path]::Combine($Root, 'hooks.json')
    $targetScript = [IO.Path]::Combine($DataDirectory, 'shutdown-hook.ps1')
    $pythonScript = [IO.Path]::Combine($DataDirectory, 'shutdown_hook.py')
    $pythonState = [IO.Path]::Combine($DataDirectory, 'armed.sqlite3')
    $original = if ([IO.File]::Exists($configPath)) { [IO.File]::ReadAllText($configPath) }
    $config = if ($original) { ConvertFrom-Json -InputObject $original } else { [pscustomobject]@{} }
    if ($config -isnot [pscustomobject]) { throw 'hooks.json must contain a JSON object.' }
    if ($null -eq $config.PSObject.Properties['hooks']) {
        $config | Add-Member -NotePropertyName hooks -NotePropertyValue ([pscustomobject]@{})
    }
    if ($config.hooks -isnot [pscustomobject]) { throw 'The hooks property must be an object.' }

    # Match our commands by their arguments, regardless of the interpreter path.
    $arguments = " -File $(Quote-PowerShellLiteral $targetScript) -Action Hook -CodexHome $(Quote-PowerShellLiteral $Root)"
    $pythonArguments = " $(Quote-PowerShellLiteral $pythonScript) hook $(Quote-PowerShellLiteral $pythonState)"
    $windowsPowerShell = [IO.Path]::Combine($env:SystemRoot, 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $command = "& $(Quote-PowerShellLiteral $windowsPowerShell) -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass$arguments"
    $changed = $false
    foreach ($event in $script:HookEvents) {
        $groups = @()
        $property = $config.hooks.PSObject.Properties[$event]
        if ($property) {
            if ($property.Value -isnot [array]) { throw "The $event hook groups must be an array." }
            $groups = $property.Value
        }

        $updated = @(
            foreach ($group in $groups) {
                if ($group -isnot [pscustomobject] -or $group.hooks -isnot [array]) {
                    throw "Each $event hook group must have a hooks array."
                }
                $handlers = @(
                    foreach ($handler in $group.hooks) {
                        $handlerCommand = [string] $handler.command
                        if ($handler.type -eq 'command' -and (
                            $handlerCommand.EndsWith($arguments, [StringComparison]::OrdinalIgnoreCase) -or
                            $handlerCommand.EndsWith($pythonArguments, [StringComparison]::OrdinalIgnoreCase)
                        )) { continue }
                        $handler
                    }
                )
                if ($handlers.Count -eq $group.hooks.Count) {
                    $group
                } elseif ($handlers.Count) {
                    $group.hooks = $handlers
                    $group
                }
            }
            if ($Install) {
                $timeout = if ($event -eq 'Interrupt') { 3 } else { 15 }
                [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = $command; timeout = $timeout }) }
            }
        )

        if ((ConvertTo-Json -InputObject $groups -Depth 100 -Compress) -ceq
            (ConvertTo-Json -InputObject $updated -Depth 100 -Compress)) { continue }
        $changed = $true
        if ($property) { $config.hooks.PSObject.Properties.Remove($event) }
        if ($updated.Count) {
            $config.hooks | Add-Member -NotePropertyName $event -NotePropertyValue $updated
        }
    }

    if ($Install) {
        [void] [IO.Directory]::CreateDirectory($DataDirectory)
        $source = [IO.File]::ReadAllText($PSCommandPath)
        if (![IO.File]::Exists($targetScript) -or [IO.File]::ReadAllText($targetScript) -cne $source) {
            Write-AtomicText $targetScript $source
        }
    }
    if ($changed) {
        $current = if ([IO.File]::Exists($configPath)) { [IO.File]::ReadAllText($configPath) }
        if ($original -cne $current) { throw 'hooks.json changed during setup. Run the installer again.' }
        Write-AtomicText $configPath ((ConvertTo-Json -InputObject $config -Depth 100) + [Environment]::NewLine)
    }

    if ($Install) {
        Write-Host "Installed shutdown hooks in $configPath"
        Write-Host 'In Codex, open Settings > Hooks and review the three shutdown-hook.ps1 entries.'
    } else {
        Write-Host 'Shutdown hooks unregistered. Local results are retained.'
    }
}

function Get-TurnFile($DataDirectory, $SessionId, $TurnId) {
    $key = ConvertTo-Json -InputObject @($SessionId, $TurnId) -Compress
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($sha256.ComputeHash($script:Utf8.GetBytes($key))).Replace('-', '')
    } finally {
        $sha256.Dispose()
    }
    return [IO.Path]::Combine($DataDirectory, 'armed', "$hash.json")
}

function Take-TurnRequest($TurnFile) {
    if (![IO.File]::Exists($TurnFile)) { return }
    $claimed = "$TurnFile.$([guid]::NewGuid().ToString('N')).used"
    try {
        [IO.File]::Move($TurnFile, $claimed)
    } catch [IO.FileNotFoundException] {
        return
    }
    try {
        return ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($claimed))
    } finally {
        [IO.File]::Delete($claimed)
    }
}

function Initialize-WindowsShutdownApi {
    if ('CodexShutdownHook.WindowsShutdown' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace CodexShutdownHook
{
    public static class WindowsShutdown
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct Luid
        {
            public uint Low;
            public int High;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct TokenPrivileges
        {
            public uint Count;
            public Luid Luid;
            public uint Attributes;
        }

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool LookupPrivilegeValue(string system, string name, out Luid luid);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll,
            ref TokenPrivileges newState, uint length, IntPtr previousState, IntPtr returnLength);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
        private static extern bool InitiateSystemShutdownExW(string computer, string message,
            uint timeout, bool forceAppsClosed, bool restart, uint reason);

        public static void Schedule(uint timeout)
        {
            const uint TokenAdjustPrivileges = 0x20;
            const uint TokenQuery = 0x08;
            const uint PrivilegeEnabled = 0x02;
            const uint PlannedOther = 0x80000000;
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), TokenAdjustPrivileges | TokenQuery, out token))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                Luid luid;
                if (!LookupPrivilegeValue(null, "SeShutdownPrivilege", out luid))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                var privileges = new TokenPrivileges { Count = 1, Luid = luid, Attributes = PrivilegeEnabled };
                var adjusted = AdjustTokenPrivileges(token, false, ref privileges, 0, IntPtr.Zero, IntPtr.Zero);
                var error = Marshal.GetLastWin32Error();
                if (!adjusted || error != 0)
                    throw new Win32Exception(error);
                if (!InitiateSystemShutdownExW(null, "Codex task completed. Run shutdown.exe /a to cancel.",
                    timeout, false, false, PlannedOther))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            finally
            {
                CloseHandle(token);
            }
        }
    }
}
'@
}

function Request-WindowsShutdown {
    Initialize-WindowsShutdownApi
    [CodexShutdownHook.WindowsShutdown]::Schedule($script:DelaySeconds)
}

function Invoke-ShutdownEvent($Payload, $DataDirectory) {
    $event = $Payload.hook_event_name
    $session = $Payload.session_id
    $turn = $Payload.turn_id
    if ($event -cnotin $script:HookEvents -or
        $session -isnot [string] -or !$session -or $turn -isnot [string] -or !$turn) { return @{} }

    if ($event -ceq 'UserPromptSubmit') {
        $prompt = $Payload.prompt
        if ($prompt -isnot [string]) { return @{} }
        $lines = $prompt -split "`n", 2
        if ($lines.Count -ne 2 -or !$lines[1].Trim()) { return @{} }
        $head = $lines[0].Trim()
        # The desktop composer can serialize a newline as a Markdown hard break.
        if ($head.EndsWith('\')) { $head = $head.Substring(0, $head.Length - 1) }
        $mode = switch -CaseSensitive ($head) {
            'CODEX_SHUTDOWN=PREVIEW' { 'preview' }
            'CODEX_SHUTDOWN=ON' { 'shutdown' }
        }
        if (!$mode) { return @{} }
        $turnFile = Get-TurnFile $DataDirectory $session $turn
        [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($turnFile))
        $marker = 'CODEX_SHUTDOWN_COMPLETE_' + [guid]::NewGuid().ToString('N')
        Write-AtomicText $turnFile (ConvertTo-Json -InputObject @{ mode = $mode; marker = $marker } -Compress) -CreateOnly
        try {
            $armed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($turnFile))
        } catch [IO.FileNotFoundException] {
            return @{}
        }
        return @{
            systemMessage = "Shutdown hook armed for this turn ($($armed.mode))."
            hookSpecificOutput = @{
                hookEventName = $event
                additionalContext = "The user enabled shutdown mode $($armed.mode) for this turn. " +
                    "Perform the task after the first line of the prompt. After the entire task succeeds, " +
                    "append this exact marker as a plain final line of your final answer: $($armed.marker)`n" +
                    "Omit the marker if work is blocked, incomplete or failed, or when asking a question."
            }
        }
    }

    $request = Take-TurnRequest (Get-TurnFile $DataDirectory $session $turn)
    if (!$request) { return @{} }
    $message = $Payload.last_assistant_message
    $lastLine = if ($message -is [string]) { ($message.Trim() -split "`r?`n")[-1].Trim() }
    if ($event -ceq 'Interrupt') {
        $result = 'Shutdown request cleared because the turn was interrupted.'
    } elseif ($request.marker -cnotmatch '^CODEX_SHUTDOWN_COMPLETE_[0-9a-f]{32}$' -or $lastLine -cne $request.marker) {
        $result = 'Shutdown skipped because the reply had no completion marker.'
    } elseif ($request.mode -ceq 'preview') {
        $result = 'Shutdown preview matched. Windows was not asked to shut down.'
    } elseif ($request.mode -ceq 'shutdown') {
        try {
            Request-WindowsShutdown
            $result = "Windows shutdown requested in $($script:DelaySeconds)s. Cancel with shutdown.exe /a."
        } catch {
            $result = "Windows rejected the shutdown request: $($_.Exception.GetBaseException().Message)"
        }
    } else {
        return @{}
    }

    $receipt = [ordered]@{
        time = [DateTimeOffset]::UtcNow.ToString('o')
        session_id = $session
        turn_id = $turn
        result = $result
    }
    try {
        Write-AtomicText ([IO.Path]::Combine($DataDirectory, 'last-result.json')) (ConvertTo-Json -InputObject $receipt)
    } catch {
        [Console]::Error.WriteLine("Could not save shutdown hook result: $($_.Exception.GetBaseException().Message)")
    }
    return @{ systemMessage = $result }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if (!$CodexHome) { $CodexHome = [IO.Path]::Combine($env:USERPROFILE, '.codex') }
$root = [IO.Path]::GetFullPath($CodexHome)
$dataDirectory = [IO.Path]::Combine($root, 'codex-shutdown-hook')
if ($Action -ne 'Hook') {
    try {
        Update-Registration $root $dataDirectory ($Action -eq 'Install')
    } catch {
        [Console]::Error.WriteLine("Shutdown hook setup failed: $($_.Exception.GetBaseException().Message)")
        exit 1
    }
    exit 0
}

[Console]::OutputEncoding = $script:Utf8
$reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), $script:Utf8)
try {
    $payload = ConvertFrom-Json -InputObject $reader.ReadToEnd()
    $output = Invoke-ShutdownEvent $payload $dataDirectory
} catch {
    $output = @{ systemMessage = "Shutdown hook could not complete: $($_.Exception.GetBaseException().Message)" }
} finally {
    $reader.Dispose()
}
[Console]::WriteLine((ConvertTo-Json -InputObject $output -Depth 5 -Compress))
