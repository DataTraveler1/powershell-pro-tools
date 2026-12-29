param([int]$Index)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString() }
try {
    # -UseWindowsPowerShell only creates a local Windows PowerShell child. No network endpoint.
    $global:ProbeLocalSession = New-PSSession -UseWindowsPowerShell
    $p = $global:ProbeLocalSession
    $p.Name = @('unused','Moon','River','Sand')[$Index]
    $result.name = $p.Name
    $result.options = @(Microsoft.PowerShell.Core\Get-PSSession | ForEach-Object { $_.Id })
    $result.initialState = [string]$p.State
    $result.sessionId = $p.Id
    $result.sessionRunspace = $p.Runspace.InstanceId.ToString()
    $result.childPid = Invoke-Command -Session $p -ScriptBlock { $PID }
    $result.serverRunspace = [string](Invoke-Command -Session $p -ScriptBlock { [Runspace]::DefaultRunspace.InstanceId.ToString() })
    $result.childEdition = Invoke-Command -Session $p -ScriptBlock { $PSVersionTable.PSEdition }
} catch {
    $result.errorId = $_.FullyQualifiedErrorId
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot "session$Index.json"),($result | ConvertTo-Json -Compress))
