param([Parameter(Mandatory)][ValidatePattern('^[a-z]{12}$')][string]$PipeName)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class ProbeIdentity {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
}
'@
$stream = [IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [IO.Pipes.PipeDirection]::InOut)
try {
    $stream.Connect(3000)
    [uint32]$serverPid = 0
    if (![ProbeIdentity]::GetNamedPipeServerProcessId($stream.SafePipeHandle, [ref]$serverPid)) { throw 'Cannot identify pipe server' }
    $request = [Text.Encoding]::UTF8.GetBytes('{"method":"GetPowerShellProcessPath","args":[]}')
    $encoded = [Convert]::ToBase64String($request) + [Environment]::NewLine
    $bytes = [Text.Encoding]::UTF8.GetBytes($encoded)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    $read = [IO.StreamReader]::new($stream).ReadToEndAsync()
    $result = $read.WaitAsync([TimeSpan]::FromSeconds(8)).GetAwaiter().GetResult()
    $response = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($result)) | ConvertFrom-Json
    if ($response.Error -or !$response.Data) { throw 'Server probe failed' }
    $serverPid
} finally { $stream.Dispose() }
