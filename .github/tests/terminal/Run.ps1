$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) {throw 'Fork Windows jobs only'}
$root=$env:RUNNER_TEMP
$enabled=[bool]::Parse($env:KEEP)
function Invoke-CrashTrial([bool]$packaged,[bool]$warm){
$variant=if($packaged){'package'}else{'microsoft'}
$age=if($warm){'warm'}else{'cold'}
$name="$variant-$age"
$profile="$root/$name"
$user="$profile/user"
$extensions="$profile/ext"
$probe="$extensions/fixture.ppt-probe-0.0.1"
$project="$profile/project"
$report="$root/reports/$name.jsonl"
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
'function Get-ActiveMarker {}' | Set-Content "$project/active.ps1"
$files="$user/User/settings.json","$project/.vscode/settings.json"
$hashes=(Get-FileHash -LiteralPath $files).Hash
Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
if($packaged){Copy-Item "$root/unpacked/extension" "$extensions/ironmansoftware.powershellprotools-2026.2.1" -Recurse}
[IO.File]::WriteAllText("$probe/Control.cmd",'@echo fixture>>"%~dp0boot.txt"'+[Environment]::NewLine)
Copy-Item "$PSScriptRoot/probe.js","$PSScriptRoot/Cycle.ps1" $probe
@{
    name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
    engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
} | ConvertTo-Json | Set-Content "$probe/package.json"
$options=@('--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
    '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions")
$clock=[Diagnostics.Stopwatch]::StartNew()
$at=if($warm){2}else{1}
$manual=$false
$restored=$false
$lines=0
function Write-Event([string]$Type,[hashtable]$Data) {
    $Data.event=$Type
    $Data.phase=$launch
    $Data.totalMs=$clock.ElapsedMilliseconds
    $Data | ConvertTo-Json -Depth 5 -Compress | Add-Content -LiteralPath $report
}
function Confirm-Fixture($Editor,[string]$ProfilePath) {
    $self=[IO.Path]::GetFullPath("$root/editor/Code.exe")
    $userPath=[IO.Path]::GetFullPath($ProfilePath)
    $inside=[IO.Path]::GetFullPath($root).TrimEnd('\')+'\'
    if($Editor.HasExited -or $Editor.Path -ine $self -or !$self.StartsWith($inside) -or !$userPath.StartsWith($inside)){throw 'Invalid runner process'}
    $owner=Get-CimInstance Win32_Process -Filter "ProcessId=$($Editor.Id)"
    $line=$owner.CommandLine.Replace('/','\')
    if($owner.ParentProcessId -ne $PID -or $owner.ExecutablePath -ine $self -or
       !$line.Contains("--user-data-dir=$userPath") -or !$line.Contains('--extensions-dir='+[IO.Path]::GetFullPath($extensions))){throw 'Unverified fixture root'}
}
function Stop-CrashFixture($Editor, $Managed, $Armed) {
    Confirm-Fixture $Editor $user
    if(!$crash -or $Armed.phase -ne $launch -or !$Armed.blocked -or $Armed.pid -ne $record.pid -or
       $Armed.ordinaryPid -ne $record.ordinaryPid -or $Armed.extensionPid -ne $record.extensionPid -or
       ($packaged -and $Armed.outcome -ne 'pending')){throw 'Incorrect active fixture'}
    # Only the dedicated editor tree may be terminated. Retain OS handles through exit.
    $nodes=@(Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId)
    $tree=@($Editor.Id)
    do {
        $new=@($nodes|Where-Object {$_.ParentProcessId -in $tree -and $_.ProcessId -notin $tree}|ForEach-Object ProcessId)
        $tree+=$new
    } while($new.Count)
    if($PID -in $tree -or @($Managed|Where-Object {$_.HasExited -or $_.Id -notin $tree}).Count){throw 'Unverified process ancestry'}
    $observed=@(Get-Process -Id $tree -ErrorAction SilentlyContinue)
    foreach($entry in $observed){$null=$entry.Handle}
    if($observed.Count -ne $tree.Count -or $Editor.HasExited -or (Test-Path -LiteralPath "$probe/$launch-answered.json")){throw 'Fixture changed before termination'}
    $span=[Diagnostics.Stopwatch]::StartNew()
    $Editor.Kill($true)
    if(!$Editor.WaitForExit(15000)){throw 'Crash did not retire the editor'}
    $closedAt=$clock.ElapsedMilliseconds
    while(@($observed|Where-Object {!$_.HasExited}).Count -and $span.ElapsedMilliseconds -lt 15000){Start-Sleep -Milliseconds 100}
    $retired=@($observed|Where-Object HasExited).Count
    Write-Event crash @{root=$Editor.Id;verified=$true;count=$tree.Count;retired=$retired;managed=$Managed.Count;
        ms=$span.ElapsedMilliseconds;closedAt=$closedAt;nonzero=($Editor.ExitCode -ne 0);answered=(Test-Path -LiteralPath "$probe/$launch-answered.json")}
    if($retired -ne $tree.Count -or $Editor.ExitCode -eq 0 -or (Test-Path -LiteralPath "$probe/$launch-answered.json")){throw 'Crash audit failed'}
}
foreach($launch in 1..($at+2)){
    $crash=$launch -eq $at
    $after=$launch -gt $at
    $folder=$launch -eq 1 -or $manual
    $gap=if($launch -eq 1){0}elseif($after -and !$manual){180}else{5}
    if ($gap) { Start-Sleep -Seconds $gap; while(($clock.ElapsedMilliseconds-$closed) -lt $gap*1000){Start-Sleep -Milliseconds 50} }
    @{report=$report; enabled=$enabled; version=$env:PSEXT; launch=$launch; project=$project
        packaged=$packaged; warm=$warm; name=$name; crash=$crash; after=$after; folder=$folder} |
        ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments=$options
    if($folder){ $arguments+=@('--new-window',$project) }
    $elapsed=if($launch -eq 1){0}else{$clock.ElapsedMilliseconds-$closed}
    if($elapsed -lt $gap*1000){throw 'Short downtime'}
    Write-Event starting @{folderArgument=($project -in $arguments);downtimeMs=$elapsed;name=$name;crash=$crash;fallback=$manual}
    $editor=Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline=[datetime]::UtcNow.AddSeconds(365)
    $null=$editor.Handle
    $children=@();$additional=@();$record=$null;$emptyHost=$null
    while(!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $items=@(Get-Content -LiteralPath $report)
        foreach($line in $items|Select-Object -Skip $lines) {
            Write-Host $line
            if($line -like '*"event":"launch"*'){
                $launchRecord=$line|ConvertFrom-Json
                if(!$launchRecord.workspace){
                    $emptyHost=Get-Process -Id $launchRecord.extensionPid
                    $null=$emptyHost.Handle
                }
            }
            if($line -like '*"event":"armed"*'){
                $active=$line|ConvertFrom-Json
                Stop-CrashFixture $editor ($children+$additional) $active
            }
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
    if(!$editor.HasExited){Confirm-Fixture $editor $user; $editor.Kill($true);throw 'Disposable editor timeout'}
    $closed=$clock.ElapsedMilliseconds
    $checks=@(foreach($i in 0,1){
        [ordered]@{scope=@('user','workspace')[$i];identical=($hashes[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash)}
    })
    $checks|ConvertTo-Json -Compress|Set-Content "$root/reports/$name-settings.json"
    $events=@(Get-Content -LiteralPath $report|ForEach-Object {$_|ConvertFrom-Json}|Where-Object phase -eq $launch)
    if('failure' -in $events.event){throw "Phase $launch probe failure"}
    if('unrestored' -in $events.event){
        if(!$after -or $manual -or $editor.ExitCode -ne 0 -or ($checks|Where-Object {!$_.identical})){throw 'No-folder startup failure'}
        if(!$emptyHost -or !$emptyHost.WaitForExit(15000)){throw 'Empty window process retained'}
        Write-Event fallback @{settings=$checks;noFolder=$true;nextExplicit=$true;emptyHostGone=$true}
        $manual=$true
        continue
    }
    if($children.Count -ne 3 -or @($events|Where-Object event -eq result).Count -ne 1 -or
       ($crash -and ('crash' -notin $events.event -or 'done' -in $events.event)) -or
       (!$crash -and 'done' -notin $events.event)){ throw 'Missing confirmation' }
    $deadline=[datetime]::UtcNow.AddSeconds(25)
    while(@(($children+$additional)|Where-Object {!$_.HasExited}).Count -and [datetime]::UtcNow -lt $deadline){Start-Sleep -Milliseconds 250}
    $gone=@($children|Where-Object HasExited).Count
    $otherExited=@($additional|Where-Object HasExited).Count
    $pipe="PPTPipeCode$($record.pid)"
    $probeCount=0
    $drain=[Diagnostics.Stopwatch]::StartNew()
    do {
        if($probeCount){ Start-Sleep -Milliseconds 50 }
        $closedPipe=!([IO.Directory]::GetFiles('\\.\pipe\')|Where-Object { [IO.Path]::GetFileName($_) -ceq $pipe })
        if(!$probeCount){ $immediate=$closedPipe;$firstMs=$clock.ElapsedMilliseconds-$closed }
        $probeCount++
    } while(!$closedPipe -and $drain.ElapsedMilliseconds -lt 10000)
    Write-Event shutdown @{crashed=$crash;mainPid=$editor.Id;exitCode=$editor.ExitCode;exited=$gone;pipeClosed=$closedPipe;
        firstMs=$firstMs;immediate=$immediate;drainMs=$drain.ElapsedMilliseconds;probes=$probeCount;
        waitMs=($clock.ElapsedMilliseconds-$closed);settings=$checks;other=$additional.Count;otherExited=$otherExited}
    if(($editor.ExitCode -ne 0) -ne $crash -or $gone -ne 3 -or $otherExited -ne $additional.Count -or !$closedPipe -or ($checks|Where-Object {!$_.identical})){Get-Content $report -Tail 2;throw 'Shutdown audit'}
    if($after){ $restored=$true;break }
}
if(!$restored){throw 'No post-crash recovery'}
Write-Event complete @{packaged=$packaged;warm=$warm;fallback=$manual;noFolderRestored=(!$manual);verified=$true}
Get-Content -LiteralPath $report | Select-Object -Last 2
}
$problems=@()
foreach($warm in $false,$true){
    foreach($packaged in $false,$true){
        try{ Invoke-CrashTrial $packaged $warm }
        catch{
            $problems+="warm=$warm packaged=$packaged $($_.Exception.Message)"
            Write-Warning $problems[-1]
        }
    }
}
if($problems.Count){ throw ($problems -join ', ') }
