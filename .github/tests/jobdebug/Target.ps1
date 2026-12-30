$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Runner only'}
[IO.File]::WriteAllText("$PSScriptRoot/running",[string]$PID)
$limit = [datetime]::UtcNow.AddSeconds(65)
while (![IO.File]::Exists("$PSScriptRoot/proceed")) {
    if ([datetime]::UtcNow -gt $limit -or [IO.File]::Exists("$PSScriptRoot/done")) {return}
    Start-Sleep -Milliseconds 75
}
[IO.File]::WriteAllText("$PSScriptRoot/reached",[string]$PID)
if ([IO.File]::Exists("$PSScriptRoot/with-stop")) { Wait-Debugger }
[IO.File]::WriteAllText("$PSScriptRoot/resumed",[string]$PID)
'disposable job output'
