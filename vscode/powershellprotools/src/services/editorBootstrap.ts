import { execFile } from 'child_process';
import { PowerShellSession } from './powerShellSession';

// The Microsoft extension does not expose an evaluation API. Open a temporary
// local PowerShell SDK runspace in the identified process. Never send input
// to its terminal, including when this channel is unavailable.
const bootstrap = String.raw`
$ErrorActionPreference = 'Stop'
$request = ConvertFrom-Json $env:PPT_BOOTSTRAP
$target = [Diagnostics.Process]::GetProcessById([int]$request.pid)
$client = [Diagnostics.Process]::GetCurrentProcess()
if ($target.StartTime -gt $client.StartTime -or $target.MainModule.FileName -ne $client.MainModule.FileName) {
    throw 'PowerShell process changed before startup.'
}
$owner = if ($env:OS -eq 'Windows_NT') { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
$connection = [System.Management.Automation.Runspaces.NamedPipeConnectionInfo]::new([int]$request.pid)
$connection.OpenTimeout = 5000
$worker = [runspacefactory]::CreateRunspace($connection)
$ps = [powershell]::Create()
try {
    $worker.Open()
    $ps.Runspace = $worker
    $start = {
        param($expected, $started, $owner, $manifest, $name)
        $ErrorActionPreference = 'Stop'
        if ($PID -ne $expected -or [Diagnostics.Process]::GetCurrentProcess().StartTime.ToFileTimeUtc() -ne $started) {
            throw 'PowerShell session changed.'
        }
        if ($owner -and [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne $owner) {
            throw 'PowerShell session owner changed.'
        }
        $editors = @(Get-Runspace | Where-Object {
            -not $_.RunspaceIsRemote -and $_.RunspaceStateInfo.State -eq 'Opened' -and
            $_.GetType().GetProperty('Host', [Reflection.BindingFlags]'Instance, NonPublic').GetValue($_).Name -eq 'Visual Studio Code Host'
        })
        if ($editors.Count -ne 1) { throw 'Expected one Visual Studio Code host.' }
        Import-Module -Name ([System.Management.Automation.WildcardPattern]::Escape($manifest)) -ErrorAction Stop
        [PowerShellProTools.Common.StartPoshToolsServerCommand]::StartEditorSession($name, $editors[0])
        $PID
    }
    $null = $ps.AddScript($start.ToString()).AddArgument($request.pid).AddArgument($target.StartTime.ToFileTimeUtc())
    $null = $ps.AddArgument($owner).AddArgument($request.manifest).AddArgument($request.name)
    $result = $ps.Invoke()
    if ($ps.Streams.Error.Count) { throw $ps.Streams.Error[0] }
    if ($result.Count -ne 1 -or $result[0] -ne $request.pid) { throw 'Unexpected bootstrap response.' }
} finally {
    $ps.Dispose()
    $worker.Dispose()
}
`;

export function startEditorServer(session: PowerShellSession, manifest: string, name: string): Promise<void> {
    return new Promise((resolve, reject) => {
        const env = { ...process.env, PPT_BOOTSTRAP: JSON.stringify({ pid: session.pid, manifest, name }) };
        execFile(session.exePath, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', bootstrap],
            { env, windowsHide: true, timeout: 15000 }, (error, _, stderr) => {
                if (error) reject(new Error('Could not start the local editor server. ' + stderr));
                else resolve();
            });
    });
}
