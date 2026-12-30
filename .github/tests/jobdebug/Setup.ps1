$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Runner only'}
if ($Host.Name -ne 'Visual Studio Code Host' -or @(Get-Job).Count) {throw 'Expected a clean editor'}
$config = Get-Content "$PSScriptRoot/case.json" -Raw | ConvertFrom-Json
$sentinel = Start-ThreadJob -Name 'Untouched' -ScriptBlock {'sentinel output'}
$null = Wait-Job -Job $sentinel -Timeout 5
if ($sentinel.State -ne 'Completed' -or $sentinel.Output.Count -ne 1) {throw 'Sentinel'}
$target = Start-Job -Name 'Selected' -ArgumentList $PSScriptRoot -ScriptBlock {
    param($root)
    & (Join-Path $root 'Target.ps1')
}
$limit = [datetime]::UtcNow.AddSeconds(25)
while (![IO.File]::Exists("$PSScriptRoot/running")) {
    if ([datetime]::UtcNow -gt $limit -or $target.State -in 'Failed','Stopped','Completed') {throw 'Missing running job'}
    Start-Sleep -Milliseconds 70
}
if ($target.State -ne 'Running' -or $target.ChildJobs.Count -ne 1) {throw 'Unexpected job'}
# This flag is confined to this disposable runspace and its own local Start-Job.
# No remoting service, network settings or editor defaults are changed.
$editorDebugger = [Runspace]::DefaultRunspace.Debugger
$initialMode = $editorDebugger.DebugMode
if ($config.scenario -ne 'default') {
    $editorDebugger.SetDebugMode([System.Management.Automation.DebugModes]'LocalScript,RemoteScript')
}
$state = @{
    job=$target; sentinel=$sentinel; directory=$PSScriptRoot
    debugger=$editorDebugger; editorErrors=$global:Error
}
$observer = Start-ThreadJob -Name 'Observer' -ArgumentList $state -ScriptBlock {
    param($state)
    $ErrorActionPreference = 'Stop'
    $root = $state.directory
    $limit = [datetime]::UtcNow.AddSeconds(145)
    for ($i=0;$i -lt 15;$i++) {
        while (![IO.File]::Exists("$root/signal-$i")) {
            if ([datetime]::UtcNow -gt $limit -or [IO.File]::Exists("$root/done")) {return}
            Start-Sleep -Milliseconds 55
        }
        $result = [ordered]@{
            pid = $PID; id = $state.job.Id; instance = $state.job.InstanceId.ToString()
            state = $state.job.State.ToString(); child = $state.job.ChildJobs[0].State.ToString()
            debugMode = $state.debugger.DebugMode.ToString()
            wrongMode = @($state.editorErrors | Where-Object { $_.FullyQualifiedErrorId -eq 'DebugJobWrongDebugMode,Microsoft.PowerShell.Commands.DebugJobCommand' }).Count
            debugJobErrors = @($state.editorErrors | Where-Object { $_.FullyQualifiedErrorId -like '*,Microsoft.PowerShell.Commands.DebugJobCommand' } | ForEach-Object FullyQualifiedErrorId)
            unread = $state.job.HasMoreData; childCount = $state.job.ChildJobs[0].Output.Count
            childErrors = @($state.job.ChildJobs[0].Error | ForEach-Object FullyQualifiedErrorId)
            sentinel = ($state.sentinel.Output.Count -eq 1 -and $state.sentinel.HasMoreData -and $state.sentinel.State -eq 'Completed')
        }
        [IO.File]::WriteAllText("$root/sample-$i.tmp",($result | ConvertTo-Json -Compress))
        [IO.File]::Move("$root/sample-$i.tmp","$root/sample-$i.json")
    }
}
$identity = [ordered]@{
    pid=$PID; shell=$PSVersionTable.PSVersion.ToString(); runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()
    initialMode=$initialMode.ToString(); debugMode=$editorDebugger.DebugMode.ToString()
    jobType=$target.PSJobTypeName; id=$target.Id; instance=$target.InstanceId.ToString()
    childPid=[int][IO.File]::ReadAllText("$PSScriptRoot/running")
}
[IO.File]::WriteAllText("$PSScriptRoot/identity.tmp",($identity | ConvertTo-Json -Compress))
[IO.File]::Move("$PSScriptRoot/identity.tmp","$PSScriptRoot/identity.json")
if ($config.mode -eq 'native') {
    $limit = [datetime]::UtcNow.AddSeconds(35)
    while (![IO.File]::Exists("$PSScriptRoot/dispatch")) {
        if ([datetime]::UtcNow -gt $limit -or [IO.File]::Exists("$PSScriptRoot/done")) {return}
        Start-Sleep -Milliseconds 50
    }
    $job = Microsoft.PowerShell.Core\Get-Job -Id $target.Id -ErrorAction Stop
    if ($job.InstanceId -ne $target.InstanceId) {throw 'Replacement job'}
    $result = @{accepted=$false}
    try {
        [IO.File]::WriteAllText("$PSScriptRoot/entered",[string]$PID)
        Microsoft.PowerShell.Core\Debug-Job -Job $job -ErrorAction Stop | Out-Default
        $result.accepted = $true
    } catch {
        $result.reason = $_.FullyQualifiedErrorId
        $result.type = $_.Exception.GetType().Name
    }
    [IO.File]::WriteAllText("$PSScriptRoot/outcome.tmp",($result | ConvertTo-Json -Compress))
    [IO.File]::Move("$PSScriptRoot/outcome.tmp","$PSScriptRoot/outcome.json")
}
