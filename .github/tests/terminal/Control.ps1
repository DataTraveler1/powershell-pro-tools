# This ordinary terminal keeps all identity and sequence state in memory.
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Disposable Windows jobs only' }
$token=[guid]::NewGuid().ToString()
$counter=0
while ($true) {
    $line=[Console]::ReadLine()
    if ($null -eq $line) {break}
    $counter++
    $valid=$line -cmatch '^ping-([0-9]+)$'
    $record=[ordered]@{pid=$PID;session=$token;valid=$valid;counter=$counter;seq=if($valid){[int]$Matches[1]}else{-1}}
    [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'ordinary.jsonl'),($record|ConvertTo-Json -Compress)+[Environment]::NewLine)
}
