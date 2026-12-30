param([ValidateSet('A','B')]$Side, [int]$Round, [ValidateSet('prepare','peek','audit','hold')]$Action)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Disposable Windows job required' }
$row=[ordered]@{side=$Side;round=$Round;action=$Action;pid=$PID;space=[Runspace]::DefaultRunspace.InstanceId.ToString();success=$false}
try {
    $type=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
    $flags=[Reflection.BindingFlags]'Instance,NonPublic'
    $owner=$type.GetField('_sessionOwner',[Reflection.BindingFlags]'Static,NonPublic').GetValue($null)
    if (!$owner -or ![object]::ReferenceEquals($type.GetField('_editorRunspace',$flags).GetValue($owner),[Runspace]::DefaultRunspace) -or !$type.GetField('_sessionReady',$flags).GetValue($owner)) { throw 'Readiness' }
    $row.worker=$type.GetField('_runspace',$flags).GetValue($owner).InstanceId.ToString()
    if ($Action -eq 'prepare') {
        $global:PptPairJob=Start-ThreadJob -Name "Fixture-$Side-$Round" -ScriptBlock { $true }
        $null=$global:PptPairJob|Wait-Job -Timeout 15
    }
    $job=$global:PptPairJob
    $row.job=$job.Id
    $row.pending=$job.HasMoreData
    $row.count=$job.Output.Count
    $row.success=($job.Name -eq "Fixture-$Side-$Round" -and $job.State -eq 'Completed')
} catch {
    $row.line=$_.InvocationInfo.ScriptLineNumber
}
[IO.File]::AppendAllText((Join-Path $PSScriptRoot "$Side-ledger.txt"),($row|ConvertTo-Json -Compress)+[Environment]::NewLine)
