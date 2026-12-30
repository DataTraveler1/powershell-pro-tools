param([int]$Cycle,[string]$Action,[int]$ItemId)
$ErrorActionPreference='Stop'
function Write-FixtureEvent([string]$Tag, [hashtable]$Data) {
    $Data.pid=$PID
    $Data.id=[Runspace]::DefaultRunspace.InstanceId.ToString()
    $path=Join-Path $PSScriptRoot "$Cycle-$Tag.json"
    [IO.File]::WriteAllText("$path.tmp",($Data|ConvertTo-Json -Depth 4 -Compress))
    [IO.File]::Move("$path.tmp",$path)
}
if($Action -eq 'wait'){
    Write-FixtureEvent wait @{ready=$true}
    $null=Read-Host 'Fixture'
    Write-FixtureEvent answered @{answered=$true}
} elseif($Action -eq 'take'){
    Receive-Job -Id $ItemId | Out-Null
    Write-FixtureEvent take @{taken=$true}
} elseif($Action -eq 'prepare') {
    $before=@(Get-Job).Count
    $ids=@(foreach($mode in 1..2){
        $job=Start-ThreadJob -Name "Fixture-$Cycle-$mode" -ScriptBlock { $true }
        $null=$job|Wait-Job -Timeout 6
        if (!$job.HasMoreData -or $job.State -ne 'Completed') { throw 'No job output' }
        $job.Id
    })
    Write-FixtureEvent prepare @{ids=$ids;before=$before}
} elseif($Action -in 'audit','final') {

    $jobs=@(Get-Job|ForEach-Object {
        @{num=$_.Id;name=$_.Name;data=$_.HasMoreData;out=$_.Output.Count;complete=($_.State -eq 'Completed')}
    })
    Write-FixtureEvent $Action @{jobs=$jobs}
}
