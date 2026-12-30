$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Fork Windows jobs only'}
$root=$env:RUNNER_TEMP
$enabled=[bool]::Parse($env:KEEP)
$profile="$root/relaunch"
$user="$profile/user"
$extensions="$profile/ext"
$probe="$extensions/fixture.ppt-probe-0.0.1"
$project="$profile/project"
$report="$root/reports/relaunch.jsonl"
$null=New-Item -ItemType Directory -Path "$user/User",$probe,"$project/.vscode"
$settings=@{
    'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
    'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
    'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
    'powershell.startAutomatically'=$true; 'powershell.integratedConsole.startInBackground'=$false
    'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
    'terminal.integrated.enablePersistentSessions'=$enabled
}
$settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
'{}' | Set-Content "$project/.vscode/settings.json"
'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"
$files="$user/User/settings.json","$project/.vscode/settings.json"
$hashes=(Get-FileHash -LiteralPath $files).Hash
Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
Copy-Item "$root/unpacked/extension" "$extensions/ironmansoftware.powershellprotools-2026.2.1" -Recurse
[IO.File]::WriteAllText("$probe/Control.cmd",'@echo fixture>>"%~dp0boot.txt"'+[Environment]::NewLine)
Copy-Item "$PSScriptRoot/probe.js","$PSScriptRoot/Cycle.ps1" $probe
@{
    name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
    engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
} | ConvertTo-Json | Set-Content "$probe/package.json"
$options=@('--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
    '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions")
$clock=[Diagnostics.Stopwatch]::StartNew()
$gaps=0,5,15,1800,120
$lines=0
function Write-Event([string]$Type,[hashtable]$Data) {
    $Data.event=$Type
    $Data.phase=$launch
    $Data.totalMs=$clock.ElapsedMilliseconds
    $Data | ConvertTo-Json -Depth 5 -Compress | Add-Content -LiteralPath $report
}
foreach($launch in 1..5){
    $gap=$gaps[$launch-1]
    if($gap) {
        Write-Event offline @{minimumSeconds=$gap; priorExit=$closed}
        Write-Host "Waiting $gap seconds after verified shutdown"
    }
    if ($gap) { Start-Sleep -Seconds $gap; while(($clock.ElapsedMilliseconds-$closed) -lt $gap*1000){Start-Sleep -Milliseconds 50} }
    @{report=$report; enabled=$enabled; version=$env:PSEXT; launch=$launch; project=$project} |
        ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments=$options
    if($launch -eq 1){ $arguments+=@('--new-window',$project) }
    $elapsed=if($launch -eq 1){0}else{$clock.ElapsedMilliseconds-$closed}
    if($elapsed -lt $gap*1000){throw 'Short downtime'}
    Write-Event starting @{folderArgument=($project -in $arguments);downtimeMs=$elapsed}
    $editor=Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline=[datetime]::UtcNow.AddSeconds(210)
    $children=@();$additional=@()
    while(!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $items=@(Get-Content -LiteralPath $report)
        foreach($line in $items|Select-Object -Skip $lines) {
            Write-Host $line
            if($line -like '*"event":"classify"*'){
                $request=$line|ConvertFrom-Json
                $identify=@{controls=@();other=@()}
                foreach($n in $request.ids){
                    $native=Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$n)"
                    if(!$native){throw 'Terminal process no longer present'}
                    $kind=switch($native.Name){
                        'cmd.exe' {'cmd'}
                        'pwsh.exe' {'pwsh'}
                        'powershell.exe' {'powershell'}
                        default {'other'}
                    }
                    if($kind -eq 'cmd' -and $native.CommandLine -like '*Control.cmd*'){
                        $identify.controls+=$n
                    } else {
                        $identify.other+=$kind
                        $additional+=Get-Process -Id $n
                        $null=$additional[-1].Handle
                    }
                }
                $response="$probe/class-$launch.json"
                [IO.File]::WriteAllText("$response.tmp",($identify|ConvertTo-Json -Compress))
                [IO.File]::Move("$response.tmp",$response)
            }

            if($line -like '*"event":"identity"*'){
                $record=$line|ConvertFrom-Json
                $children=@(Get-Process -Id $record.pid,$record.ordinaryPid,$record.extensionPid)
                foreach($process in $children){$null=$process.Handle}
                if($children.Count -ne 3 -or ($children|Where-Object Id -eq $record.ordinaryPid).ProcessName -ne 'cmd' -or
                   ($children|Where-Object Id -eq $record.pid).ProcessName -ne 'pwsh'){throw 'Incorrect terminal process'}
                [IO.File]::WriteAllText("$probe/identified-$launch","ok")
            }
        }
        $lines=$items.Count
    }
    if(!$editor.HasExited){$editor.Kill($true);throw 'Disposable editor timeout'}
    $closed=$clock.ElapsedMilliseconds
    $checks=@(foreach($i in 0,1){
        [ordered]@{scope=@('user','workspace')[$i];identical=($hashes[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash)}
    })
    $checks|ConvertTo-Json -Compress|Set-Content "$root/reports/relaunch-settings.json"
    $events=@(Get-Content -LiteralPath $report|ForEach-Object {$_|ConvertFrom-Json}|Where-Object phase -eq $launch)
    if('failure' -in $events.event){throw "Phase $launch probe failure"}
    if($children.Count -ne 3 -or @($events|Where-Object event -eq done).Count -ne 1){ throw 'Missing confirmation' }
    $deadline=[datetime]::UtcNow.AddSeconds(25)
    while(@(($children+$additional)|Where-Object {!$_.HasExited}).Count -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 250}
    $gone=@($children|Where-Object HasExited).Count
    $otherExited=@($additional|Where-Object HasExited).Count
    $pipe="PPTPipeCode$($record.pid)"
    $closedPipe=!([IO.Directory]::GetFiles('\\.\pipe\')|Where-Object { [IO.Path]::GetFileName($_) -ceq $pipe })
    Write-Event shutdown @{mainPid=$editor.Id;exitCode=$editor.ExitCode;exited=$gone;pipeClosed=$closedPipe;
        waitMs=($clock.ElapsedMilliseconds-$closed);settings=$checks;other=$additional.Count;otherExited=$otherExited}
    if($editor.ExitCode -ne 0 -or $gone -ne 3 -or $otherExited -ne $additional.Count -or !$closedPipe -or ($checks|Where-Object {!$_.identical})){throw 'Shutdown audit'}
}
if($clock.ElapsedMilliseconds -lt 1940000){throw 'Short run'}
Write-Event complete @{launches=5;relaunches=4;verified=$true}
Get-Content -LiteralPath $report | Select-Object -Last 2
