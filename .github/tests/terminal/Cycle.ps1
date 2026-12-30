param([int]$Cycle,[string]$Action)
$ErrorActionPreference='Stop'
function Write-FixtureEvent([string]$Tag, [hashtable]$Data) {
    $Data.pid=$PID
    $Data.id=[Runspace]::DefaultRunspace.InstanceId.ToString()
    $path=Join-Path $PSScriptRoot "$Cycle-$Tag.json"
    [IO.File]::WriteAllText("$path.tmp",($Data|ConvertTo-Json -Depth 4 -Compress))
    [IO.File]::Move("$path.tmp",$path)
}
if($Action -eq 'prepare') {
    $ids=@(foreach($mode in 'prompt','expired','busy'){
        $job=Start-ThreadJob -Name "Fixture-$Cycle-$mode" -ScriptBlock { $true }
        $null=$job|Wait-Job -Timeout 6
        if (!$job.HasMoreData -or $job.State -ne 'Completed') { throw 'No job output' }
        $job.Id
    })
    Write-FixtureEvent prepare @{ids=$ids}
} elseif($Action -eq 'audit') {
    $jobs=@(Get-Job -Name 'Fixture-*'|ForEach-Object {
        @{num=$_.Id;data=$_.HasMoreData;complete=($_.State -eq 'Completed')}
    })
    Write-FixtureEvent audit @{jobs=$jobs}
} else {
    Write-FixtureEvent "$Action-start" @{}
    if($Action -eq 'busy') {
        Start-Sleep -Milliseconds (4400+($Cycle%4)*900)
        $deliberate=$true
    } else {
        $answer=Read-Host 'Runner input'
        $deliberate=($answer -ceq "[void]$Cycle")
    }
    Write-FixtureEvent "$Action-finish" @{deliberate=$deliberate}
}
