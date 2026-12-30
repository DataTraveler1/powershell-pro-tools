param([int]$Cycle, [ValidateSet('stop','remove','receive')][string]$Kind, [int]$Seq,
      [ValidateSet('prepare','audit','native','finish')][string]$Action, [string]$Expected)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
if ($Host.Name -ne 'Visual Studio Code Host' -or $Cycle -notin 0,1) { throw 'Expected an isolated editor' }

$release = Join-Path $PSScriptRoot "release-$Cycle"
if ($Action -eq 'prepare') {
    if (@(Get-Job).Count) { throw 'Expected an empty console' }
    foreach ($role in 'selected','fresh','sentinel','native','direct') {
        $name = "Fixture-$Cycle-$role"
        $job = Start-ThreadJob -Name $name -ArgumentList $name,$Kind,$release -ScriptBlock {
            param($label,$kind,$release)
            "out-$label"
            if ($kind -eq 'stop') {
                $deadline = [datetime]::UtcNow.AddMinutes(4)
                while (!(Test-Path -LiteralPath $release)) {
                    if ([datetime]::UtcNow -gt $deadline) {throw 'Fixture timed out'}
                    Start-Sleep -Milliseconds 100
                }
            }
        }
        $limit = [datetime]::UtcNow.AddSeconds(9)
        $required = if ($Kind -eq 'stop') {'Running'} else {'Completed'}
        while (!$job.HasMoreData -or $job.Output.Count -ne 1 -or $job.State -ne $required) {
            if ([datetime]::UtcNow -gt $limit) { throw 'No fixture output' }
            Start-Sleep -Milliseconds 75
        }
    }
}
if ($Action -eq 'native') {
    # Independent shell control. Operate only on this generation's fourth synthetic job.
    $match = @(Get-Job | Where-Object { $_.Name -ceq "Fixture-$Cycle-native" -and $_.InstanceId.ToString() -ceq $Expected })
    if ($match.Count -ne 1 -or !$match[0].HasMoreData) { throw 'Native control identity changed' }
    if ($Kind -eq 'stop') { Stop-Job -Job $match[0] -ErrorAction Stop }
    elseif ($Kind -eq 'receive') {
        $output = @(Receive-Job -Job $match[0] -ErrorAction Stop)
        if ($output.Count -ne 1 -or $output[0] -cne "out-Fixture-$Cycle-native") { throw 'Native read failed' }
    }
    else { Remove-Job -Job $match[0] -ErrorAction Stop }
}
if ($Action -eq 'finish' -and $Kind -eq 'stop') {
    [IO.File]::WriteAllText($release,'done')
    $null = Get-Job | Wait-Job -Timeout 8
}
$rows = @(Get-Job | Sort-Object -Property Id | ForEach-Object {
    if ($_.Name -notmatch "^Fixture-$Cycle-(selected|fresh|sentinel|native|direct)$") { throw 'Unrecognized job' }
    if ($_.Output.Count -gt 1 -or ($_.Output.Count -eq 1 -and $_.Output[0] -cne "out-$($_.Name)")) { throw 'Unexpected output' }
    [ordered]@{
        instance = $_.InstanceId.ToString()
        count = $_.Output.Count
        row = [ordered]@{
            Id=$_.Id; Name=$_.Name; State=$_.JobStateInfo.State.ToString()
            Type=$_.PSJobTypeName; HasMoreData=$_.HasMoreData; Location=$_.Location
        }
    }
})
$result = [ordered]@{
    pid = $PID
    space = [Runspace]::DefaultRunspace.InstanceId.ToString()
    shell = $PSVersionTable.PSVersion.ToString()
    file = [IO.Path]::GetFileName($global:vscode.window.activeTextEditor.document.fileName)
    jobs = $rows
}
$file = Join-Path $PSScriptRoot "$Seq-state.json"
[IO.File]::WriteAllText("$file.tmp",($result | ConvertTo-Json -Depth 5 -Compress))
[IO.File]::Move("$file.tmp",$file)
