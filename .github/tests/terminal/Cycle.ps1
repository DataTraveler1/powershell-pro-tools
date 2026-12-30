param([int]$Cycle, [ValidateSet('prepare','audit')][string]$Action)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
if ($Host.Name -ne 'Visual Studio Code Host') { throw 'Expected editor runspace' }

if ($Action -eq 'prepare') {
    if (@(Get-Job).Count) { throw 'Expected a new editor with no jobs' }
    foreach ($role in 'selected','fresh','sentinel') {
        $name = "Fixture-$Cycle-$role"
        $task = Start-ThreadJob -Name $name -ArgumentList $name -ScriptBlock { param($marker) "out-$marker" }
        $null = Wait-Job -Job $task -Timeout 8
        if (!$task.HasMoreData -or $task.State -ne 'Completed') { throw 'Missing fixture output' }
    }
}

# Observe the job without calling Receive-Job, including when output is absent.
$jobs = @(Get-Job | Sort-Object -Property Id | ForEach-Object {
    if ($_.Name -notmatch '^Fixture-(0|10)-(selected|fresh|sentinel)$' -or $_.State -ne 'Completed') {
        throw 'Unknown job or state'
    }
    $count = $_.Output.Count
    if ($count -gt 1 -or ($count -eq 1 -and $_.Output[0] -cne "out-$($_.Name)")) { throw 'Unexpected fixture output' }
    [ordered]@{
        instance = $_.InstanceId.ToString()
        count = $count
        row = [ordered]@{
            Id = $_.Id
            Name = $_.Name
            Type = $_.PSJobTypeName
            State = $_.JobStateInfo.State.ToString()
            HasMoreData = $_.HasMoreData
            Location = $_.Location
        }
    }
})
$result = [ordered]@{
    pid = $PID
    space = [Runspace]::DefaultRunspace.InstanceId.ToString()
    shell = $PSVersionTable.PSVersion.ToString()
    file = [IO.Path]::GetFileName($global:vscode.window.activeTextEditor.document.fileName)
    jobs = $jobs
}
$path = Join-Path $PSScriptRoot "$Cycle-$Action.json"
[IO.File]::WriteAllText("$path.tmp", ($result | ConvertTo-Json -Depth 5 -Compress))
[IO.File]::Move("$path.tmp", $path)
