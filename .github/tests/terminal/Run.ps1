$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Disposable Windows job required' }
$root=$env:RUNNER_TEMP
$profileRoot="$root/pair"
$user="$profileRoot/user"
$extensions="$profileRoot/ext"
$probe="$extensions/fixture.ppt-probe-0.0.1"
$reports="$root/reports"
$globalKeep=[bool]::Parse($env:KEEP)
$null=New-Item -ItemType Directory -Path "$user/User",$probe,"$profileRoot/A/.vscode","$profileRoot/B/.vscode"
$settings=@{
    'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
    'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
    'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
    'powershell.startAutomatically'=$true; 'powershell.integratedConsole.startInBackground'=$false
    'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
    'terminal.integrated.enablePersistentSessions'=$globalKeep
    'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
}
$settings|ConvertTo-Json|Set-Content "$user/User/settings.json"
'{}'|Set-Content "$profileRoot/A/.vscode/settings.json"
@{'terminal.integrated.enablePersistentSessions'=(!$globalKeep)}|ConvertTo-Json|Set-Content "$profileRoot/B/.vscode/settings.json"
$files="$user/User/settings.json","$profileRoot/A/.vscode/settings.json","$profileRoot/B/.vscode/settings.json"
$before=(Get-FileHash -LiteralPath $files).Hash
foreach($side in 'A','B'){"# Workspace $side"|Set-Content "$profileRoot/$side/$side.ps1"}
Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
Copy-Item "$root/unpacked/extension" "$extensions/ironmansoftware.powershellprotools-2026.2.1" -Recurse
Copy-Item "$PSScriptRoot/Pair.ps1","$PSScriptRoot/probe.js" $probe
@{
    name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
    engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
}|ConvertTo-Json|Set-Content "$probe/package.json"
@{version=$env:PSEXT;reports=$reports;global=$globalKeep}|ConvertTo-Json|Set-Content "$probe/case.json"
$arguments=@('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
               '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions","$profileRoot/A")
$editor=Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
$deadline=[DateTime]::UtcNow.AddMinutes(23)
$seen=@{A=0;B=0;unknown=0}
while(!$editor.HasExited -and [DateTime]::UtcNow -lt $deadline){
    Start-Sleep -Seconds 2
    foreach($side in 'A','B','unknown'){
        if(Test-Path "$reports/$side.jsonl"){
            $items=@(Get-Content "$reports/$side.jsonl")
            $items|Select-Object -Skip $seen[$side]|ForEach-Object {Write-Host $_}
            $seen[$side]=$items.Count
        }
    }
}
if(!$editor.HasExited){$editor.Kill($true);throw 'Disposable editor timeout'}
$checks=@(foreach($i in 0..2){
    [ordered]@{scope=@('user','A','B')[$i];identical=($before[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash)}
})
$checks|ConvertTo-Json|Set-Content "$reports/settings.json"
if($checks|Where-Object {!$_.identical}){throw 'Unexpected settings mutation'}
if((Test-Path "$probe/leak.txt") -or (Test-Path "$reports/unknown.jsonl")){throw 'Unexpected input or extra window'}
foreach($side in 'A','B'){
    $events=@(Get-Content "$reports/$side.jsonl"|ForEach-Object {$_|ConvertFrom-Json})
    if('failure' -in $events.event){throw "Failure in window $side"}
    $expected=if($side -eq 'A'){5}else{1}
    if(@($events|Where-Object event -eq start).Count -ne $expected -or
        @($events|Where-Object event -eq complete).Count -ne 5 -or
        @($events|Where-Object event -eq marker).Count -ne 15 -or
        @($events|Where-Object event -eq sentinel).Count -ne 5 -or
        @($events|Where-Object event -eq isolation).Count -ne 5 -or
        @($events|Where-Object event -eq done).Count -ne 1){throw 'Incomplete observations'}
    $ledger=@(Get-Content "$probe/$side-ledger.txt"|ForEach-Object {$_|ConvertFrom-Json})
    if($ledger.Count -ne 15 -or @($ledger|Where-Object {!$_.success -or $_.side -ne $side}).Count -or
        @($ledger.space|Sort-Object -Unique).Count -ne $expected -or @($ledger.worker|Sort-Object -Unique).Count -ne $expected){throw 'Incorrect or replayed entries'}
    if($side -eq 'A' -and @($events|Where-Object event -eq restored).Count -ne 4){throw 'Missing restoration'}
    if($side -eq 'B' -and ($events[-1].at - $events[0].at) -lt 620000){throw 'Dwell not reached'}
}
