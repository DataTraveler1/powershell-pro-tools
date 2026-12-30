$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
if ($Host.Name -ne 'Visual Studio Code Host' -or @(Get-Job).Count) { throw 'Expected an empty editor session' }

$fixtures = @(foreach ($name in 'first','tested','sentinel') {
    $job = Start-ThreadJob -Name "Test-$name" -ScriptBlock { 'synthetic-output' }
    $null = Wait-Job -Job $job -Timeout 7
    if (!$job.HasMoreData -or $job.Output.Count -ne 1 -or $job.State -ne 'Completed') { throw 'Missing job data' }
    $job
})

# A thread in this disposable process can observe PSReadLine without sending
# another command to the terminal. Never record the line, history or transcript.
$state = @{directory=$PSScriptRoot; jobs=$fixtures; readline=[Microsoft.PowerShell.PSConsoleReadLine]}
$watcher = Start-ThreadJob -Name BufferObservation -ArgumentList $state -ScriptBlock {
    param($state)
    $ErrorActionPreference = 'Stop'
    $limit = [DateTime]::UtcNow.AddSeconds(205)
    $reader = $state.readline
    $root = $state.directory
    for ($seq=0; $seq -lt 40; $seq++) {
        while (!(Test-Path -LiteralPath "$root/signal-$seq")) {
            if ((Test-Path -LiteralPath "$root/done") -or [DateTime]::UtcNow -gt $limit) {return}
            Start-Sleep -Milliseconds 40
        }
        $target = "$root/sample-$seq.json"
        try {
            [string]$line = ''
            [int]$cursor = 0
            $reader::GetBufferState([ref]$line,[ref]$cursor)
            $result = [ordered]@{
                pid = $PID
                length = $line.Length
                cursor = $cursor
                counts = (@($state.jobs | ForEach-Object {$_.Output.Count}) -join '')
                unread = (@($state.jobs | ForEach-Object {[int]$_.HasMoreData}) -join '')
                draft = $line.Contains('#D08')
                generated = $line.Contains('#G08')
                legacy = $line.Contains('#L08')
                exact = $line -ceq '#D08#G08#L08'
                occurrences = [regex]::Matches($line,'#[DGL]08').Count
            }
        } catch {
            $result = @{failed=$_.Exception.GetType().Name}
        }
        [IO.File]::WriteAllText("$target.tmp",($result | ConvertTo-Json -Compress))
        [IO.File]::Move("$target.tmp",$target)
    }
}
$identity = @{
    pid = $PID
    runspace = [Runspace]::DefaultRunspace.InstanceId.ToString()
    shell = $PSVersionTable.PSVersion.ToString()
    readline = [Microsoft.PowerShell.PSConsoleReadLine].Assembly.GetName().Version.ToString()
    ids = @($fixtures.Id)
    instances = @($fixtures | ForEach-Object {$_.InstanceId.ToString()})
}
[IO.File]::WriteAllText("$PSScriptRoot/identity.json.tmp",($identity | ConvertTo-Json -Compress))
[IO.File]::Move("$PSScriptRoot/identity.json.tmp","$PSScriptRoot/identity.json")
