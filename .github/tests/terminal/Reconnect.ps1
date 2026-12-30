param(
    [Parameter(Mandatory)][ValidateSet('check','loss')][string]$Action,
    [Parameter(Mandatory)][int]$Cycle
)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows job required' }
$record=[ordered]@{action=$Action;cycle=$Cycle;pid=$PID;runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()}
try {
    if ($Host.Name -ne 'Visual Studio Code Host') { throw 'wrong host' }
    if ($global:ProbeLocalSession.State -ne 'Opened') { throw 'child missing' }
    $record.child=$global:ProbeLocalSession.Runspace.InstanceId.ToString()
    $record.childPid=[int](Invoke-Command -Session $global:ProbeLocalSession -ScriptBlock { $PID } -ErrorAction Stop)
    # End only the disposable fixture's own current server. No listener discovery or process termination.
    $type=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
    $instance=[Reflection.BindingFlags]'Instance,NonPublic'
    $owner=$type.GetField('_sessionOwner',[Reflection.BindingFlags]'Static,NonPublic').GetValue($null)
    if (!$owner -or ![object]::ReferenceEquals($type.GetField('_editorRunspace',$instance).GetValue($owner),[Runspace]::DefaultRunspace)) { throw 'unexpected owner' }
    if (!$type.GetField('_sessionReady',$instance).GetValue($owner)) { throw 'unconfirmed session' }
    $record.open=@(Get-Runspace | Where-Object { $_.RunspaceStateInfo.State -eq 'Opened' }).Count
    $record.worker=$type.GetField('_runspace',$instance).GetValue($owner).InstanceId.ToString()
    if ($Action -eq 'loss') {
        $null=$type.GetMethod('StopSession',$instance).Invoke($owner,$null)
    }
    $record.success=$true
} catch {
    $record.success=$false
    $record.error=$_.FullyQualifiedErrorId
    $record.line=$_.InvocationInfo.ScriptLineNumber
}
$line=($record|ConvertTo-Json -Compress)+[Environment]::NewLine
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'ledger.jsonl'),$line)
