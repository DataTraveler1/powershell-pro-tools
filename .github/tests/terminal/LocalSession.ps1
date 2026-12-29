param([ValidateSet('Original','Replacement')] [string]$Label)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    # -UseWindowsPowerShell only creates a local Windows PowerShell child. No network endpoint.
    $global:ProbeLocalSession = New-PSSession -UseWindowsPowerShell
    $p = $global:ProbeLocalSession
    $result.initialState = [string]$p.State
    try { $p.Name=$Label } catch { $result.renameError=$_.FullyQualifiedErrorId }
    $result.name = $p.Name
    $result.sessionId = $p.Id
    $result.sessionRunspace = $p.Runspace.InstanceId.ToString()
    $result.childPid = Invoke-Command -Session $p -ScriptBlock { $PID }
    $result.childEdition = Invoke-Command -Session $p -ScriptBlock { $PSVersionTable.PSEdition }
} catch {
    $result.errorId = $_.FullyQualifiedErrorId
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "$Label.json"),($result | ConvertTo-Json -Compress))
