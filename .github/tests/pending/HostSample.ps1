param([ValidateSet('prepare','audit','block','guard','peek')][string]$Action,[int]$Phase,[switch]$Candidate)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Fork Windows jobs only'}
$record=[ordered]@{action=$Action;phase=$Phase;pid=$PID;runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()}
function Write-Receipt {
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'ledger.jsonl'),($record|ConvertTo-Json -Compress)+[Environment]::NewLine)
}
try {
    if ($Host.Name -ne 'Visual Studio Code Host') {throw 'wrong host'}
    if ($Candidate) {
        $type=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
        $instance=[Reflection.BindingFlags]'Instance,NonPublic'
        $owner=$type.GetField('_sessionOwner',[Reflection.BindingFlags]'Static,NonPublic').GetValue($null)
        if (!$owner -or ![object]::ReferenceEquals($type.GetField('_editorRunspace',$instance).GetValue($owner),[Runspace]::DefaultRunspace)) {throw 'unexpected owner'}
        if (!$type.GetField('_sessionReady',$instance).GetValue($owner)) {throw 'unconfirmed session'}
        $record.worker=$type.GetField('_runspace',$instance).GetValue($owner).InstanceId.ToString()
    }
    $record.created=[Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks.ToString()
    if ($Action -eq 'block') {
        $record.success=$true
        Write-Receipt
        $finish=@{pid=$PID;phase=$Phase;at=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()}
        try {
            $reply=Read-Host 'Disposable probe waiting'
            $finish.nonempty=![string]::IsNullOrEmpty($reply)
        } catch { $finish.error=$true }
        $finish.at=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'read-end.json'),($finish|ConvertTo-Json -Compress))
        return
    }
    if($Action -eq 'guard'){
        $job=Start-ThreadJob -Name "Guard-$Phase" -ScriptBlock { 'guard' }
        $null=$job|Wait-Job -Timeout 8
    } elseif($Action -eq 'peek'){
        $job=Get-Job -Name "Guard-$Phase"
    } elseif($Action -eq 'prepare'){
        $job=Start-ThreadJob -Name "Fixture-$Phase" -ScriptBlock { $true }
        $null=$job|Wait-Job -Timeout 8
    } else {
        $job=Get-Job -Name "Fixture-$Phase"
    }
    $record.job=$job.Id
    $record.instance=$job.InstanceId.ToString()
    $record.hasData=$job.HasMoreData
    $record.count=$job.Output.Count
    $record.complete=($job.State -eq 'Completed')
    $record.success=$true
} catch {
    $record.success=$false
    $record.line=$_.InvocationInfo.ScriptLineNumber
}
Write-Receipt
