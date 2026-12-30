param([int]$Sequence, [ValidateSet('prepare','audit','stale')][string]$Action)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Disposable Windows jobs only' }
$r=[ordered]@{action=$Action;seq=$Sequence;pid=$PID;engine=$PSVersionTable.PSVersion.ToString();runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()}
try {
    if ($Host.Name -ne 'Visual Studio Code Host' -or $Action -eq 'stale') {throw 'Wrong destination'}
    $type=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
    $instance=[Reflection.BindingFlags]'Instance,NonPublic'
    $owner=$type.GetField('_sessionOwner',[Reflection.BindingFlags]'Static,NonPublic').GetValue($null)
    if (!$owner -or ![object]::ReferenceEquals($type.GetField('_editorRunspace',$instance).GetValue($owner),[Runspace]::DefaultRunspace)) {throw 'Unexpected owner'}
    if (!$type.GetField('_sessionReady',$instance).GetValue($owner)) {throw 'Not ready'}
    $r.worker=$type.GetField('_runspace',$instance).GetValue($owner).InstanceId.ToString()
    $name="Restoration-$Sequence"
    if ($Action -eq 'prepare') {
        $job=Start-ThreadJob -Name $name -ScriptBlock { $true }
        $null=$job|Wait-Job -Timeout 8
    } else {
        $jobs=@(Get-Job|Where-Object Name -ceq $name)
        if ($jobs.Count -ne 1) {throw 'Missing or duplicate job'}
        $job=$jobs[0]
    }
    $r.job=$job.Id
    $r.identity=$job.InstanceId.ToString()
    $r.complete=$job.State -eq 'Completed'
    $r.unread=$job.HasMoreData
    $r.count=$job.Output.Count
    $r.ok=$true
} catch {
    $r.ok=$false
    $r.line=$_.InvocationInfo.ScriptLineNumber
}
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'receipts.jsonl'),($r|ConvertTo-Json -Compress)+[Environment]::NewLine)
