param([switch]$Duplicate)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$result=[ordered]@{ pid=$PID; runspace=[Runspace]::DefaultRunspace.InstanceId.ToString(); children=@() }
try {
    # These child processes do not use a network remoting endpoint.
    foreach ($label in 'First','Second') {
        $p=New-PSSession -UseWindowsPowerShell
        $p.Name=if($Duplicate){'Same'}else{$label}
        $child=Invoke-Command -Session $p -ScriptBlock { $PID }
        $result.children += [ordered]@{
            name=$p.Name; sessionId=$p.Id; sessionRunspace=$p.Runspace.InstanceId.ToString()
            state=[string]$p.State; computer=[string]$child.PSComputerName; childRunspace=$child.RunspaceId.ToString()
            serverRunspace=[string](Invoke-Command -Session $p -ScriptBlock { [Runspace]::DefaultRunspace.InstanceId.ToString() })
            childPid=[int]::Parse([string]$child); edition=[string](Invoke-Command -Session $p -ScriptBlock { $PSVersionTable.PSEdition })
        }
    }
} catch { $result.errorId=$_.FullyQualifiedErrorId }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'session.json'),($result | ConvertTo-Json -Depth 6 -Compress))
