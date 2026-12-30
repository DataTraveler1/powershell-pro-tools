param([ValidateSet('prepare','audit')][string]$Action,[int]$Phase)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Fork Windows jobs only'}
$busy=($Phase -in 2,6)
$record=[ordered]@{action=$Action;phase=$Phase;pid=$PID;runspace=[Runspace]::DefaultRunspace.InstanceId.ToString();busy=$busy}
try {
    if ($Host.Name -ne 'Visual Studio Code Host') {throw 'wrong host'}
    $type=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
    $instance=[Reflection.BindingFlags]'Instance,NonPublic'
    $owner=$type.GetField('_sessionOwner',[Reflection.BindingFlags]'Static,NonPublic').GetValue($null)
    if (!$owner -or ![object]::ReferenceEquals($type.GetField('_editorRunspace',$instance).GetValue($owner),[Runspace]::DefaultRunspace)) {throw 'unexpected owner'}
    if (!$type.GetField('_sessionReady',$instance).GetValue($owner)) {throw 'unconfirmed session'}
    $record.worker=$type.GetField('_runspace',$instance).GetValue($owner).InstanceId.ToString()
    $record.created=[Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks.ToString()
    if($Action -eq 'prepare'){
        $job=Start-ThreadJob -Name "Fixture-$Phase" -ScriptBlock { $true }
        $null=$job|Wait-Job -Timeout 8
    } else {
        $job=Get-Job -Name "Fixture-$Phase"
    }
    $record.job=$job.Id
    $record.hasData=$job.HasMoreData
    $record.count=$job.Output.Count
    $record.complete=($job.State -eq 'Completed')
    $record.success=$true
} catch {
    $record.success=$false
    $record.line=$_.InvocationInfo.ScriptLineNumber
}
$line=($record|ConvertTo-Json -Compress)+[Environment]::NewLine
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'ledger.jsonl'),$line)
if ($Action -eq 'prepare' -and $busy) {Start-Sleep -Milliseconds 3200}
