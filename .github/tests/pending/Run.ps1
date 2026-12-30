$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP

function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [string]$Scenario='') {
    $name = "$Mode-$Enabled$Scenario"
    $profile = "$root/$name"
    $user = "$profile/user"
    $extensions = "$profile/ext"
    $probe = "$extensions/fixture.ppt-probe-0.0.1"
    $project = "$profile/project"
    $report = "$root/reports/$name.jsonl"
    Write-Host "Testing $name on VS Code $env:EDITOR, Microsoft PowerShell $env:PSEXT"
    $null = New-Item -Type Directory -Path "$user/User",$probe,"$project/.vscode"
    $settings = @{
        'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
        'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
        'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
        'powershell.startAutomatically'=$true
        'powershell.integratedConsole.startInBackground'=$false
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$Enabled
        'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
    }
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    'class Fixture {}' | Set-Content "$project/seed.cs"
    'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"

    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse

    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    if ($Scenario -eq 'candidate') { Copy-Item "$root/unpacked/extension" $target -Recurse }
    Copy-Item "$PSScriptRoot/HostSample.ps1","$PSScriptRoot/Control.ps1" $probe
    Copy-Item "$PSScriptRoot/probe.js" $probe

    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario;pwsh=(Get-Command pwsh.exe -CommandType Application|Select-Object -First 1).Source
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddMinutes(15)
    $last = [datetime]::UtcNow
    $hosts=@()
    $consoles=@()
    $ordinary=$null
    $kills=0
    $controller="$root/reports/$name-controller.jsonl"
    $codePath=(Get-Item -LiteralPath "$root/editor/Code.exe").FullName
    $crashTimes=@()
    $observations=@{}
    function Write-ControllerEvent([string]$Kind,[hashtable]$Data) {
        $Data.event=$Kind
        $Data.at=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $Data | ConvertTo-Json -Depth 6 -Compress | Tee-Object -FilePath $controller -Append
    }
    function Write-Lifecycle([string]$Moment) {
        $rows=@(for ($j=0;$j -lt $consoles.Count;$j++) {
            [ordered]@{phase=$j;pid=$consoles[$j].Id;alive=!$consoles[$j].HasExited;
                extension=$hosts[$j].Id;hostAlive=!$hosts[$j].HasExited}
        })
        Write-ControllerEvent lifecycle @{moment=$Moment;rows=$rows;ordinaryAlive=($ordinary -and !$ordinary.HasExited);mainAlive=!$editor.HasExited}
    }
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline -and ([datetime]::UtcNow-$last).TotalSeconds -lt 200) {
        Start-Sleep -Milliseconds 350
        if (!(Test-Path $report)) {continue}
        $items=@(Get-Content -LiteralPath $report)
        if ($items.Count -gt $lines) {$last=[datetime]::UtcNow}
        foreach ($line in $items|Select-Object -Skip $lines) {
            Write-Host $line
            $item=$line|ConvertFrom-Json
            $phase=[int]$item.phase
            if($item.event -eq 'identity'){
                if($phase -ne $hosts.Count -or $phase -ne $kills -or $phase -gt 2 -or $item.window -ne $editor.Id -or
                    $item.parent -ne $editor.Id -or $item.extension -eq $editor.Id){throw 'Process identity mismatch'}
                $child=Get-Process -Id $item.extension
                $console=Get-Process -Id $item.pid
                if(!$ordinary){$ordinary=Get-Process -Id $item.ordinary}
                foreach ($process in $child,$ordinary,$console){$null=$process.Handle}
                $identity=Get-CimInstance Win32_Process -Filter "ProcessId=$([int]$item.extension)"
                if($editor.HasExited -or $editor.Path -ne $codePath -or $child.Path -ne $codePath -or
                   $child.StartTime -lt $editor.StartTime -or $child.HasExited -or
                   $identity.ParentProcessId -ne $editor.Id -or $identity.ExecutablePath -ne $codePath -or
                   $identity.CommandLine -notlike '*--type=utility*' -or
                   $ordinary.ProcessName -ne 'pwsh' -or $console.ProcessName -ne 'pwsh' -or
                   $ordinary.Id -ne $item.ordinary -or $ordinary.Id -eq $console.Id -or
                   $ordinary.HasExited -or $console.HasExited){throw 'Unexpected fixture process'}
                $hosts+=$child
                $consoles+=$console
                Write-Lifecycle 'identified'
                if($phase -gt 0){
                    if(!$consoles[$phase-1].WaitForExit(15000)){throw 'Old console still receiving input'}
                    Write-ControllerEvent retiredBeforeTests @{phase=$phase;pid=$consoles[$phase-1].Id;
                        elapsed=[int](([datetime]::UtcNow-$crashTimes[$phase-1]).TotalMilliseconds)}
                }
                [IO.File]::WriteAllText("$probe/verified-$phase",'ok')
            }
            if($item.event -eq 'request'){
                if($phase -ne $kills -or $kills -ge 2 -or $hosts.Count -ne $kills+1 -or
                   $item.extension -ne $hosts[$phase].Id -or $item.window -ne $editor.Id -or
                   $item.pid -ne $consoles[$phase].Id -or $item.ordinary -ne $ordinary.Id -or
                   $editor.HasExited -or $hosts[$phase].HasExited -or $ordinary.HasExited -or
                   $consoles[$phase].HasExited -or $item.blocked -ne ($phase -eq 1) -or
                   (Test-Path -LiteralPath "$probe/read-end.json")){throw 'Invalid crash request'}
                # Kill only the retained process handle of this disposable extension host. No tree termination.
                if($item.commandPending -ne ($phase -eq 1 -and $Scenario -eq 'candidate') -or
                   (Test-Path -LiteralPath "$probe/settled.json")){throw 'Missing or prematurely settled pending command'}
                $heldMs=if($phase -eq 1){[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()-$item.beganRequest}
                if($phase -eq 1 -and ($heldMs -lt 1000 -or !$item.job -or !$item.instance)){throw 'Short or missing pending request'}
                if(Test-Path -LiteralPath "$probe/read-end.json"){throw 'Prompt ended before termination'}
                $crashTimes+=[datetime]::UtcNow
                $hosts[$phase].Kill()
                if(!$hosts[$phase].WaitForExit(5000) -or $hosts[$phase].ExitCode -eq 0 -or $editor.HasExited){throw 'Host did not crash in isolation'}
                $kills++
                $settled=Test-Path -LiteralPath "$probe/settled.json"
                Write-ControllerEvent crash @{phase=$phase;id=$hosts[$phase].Id;main=$editor.Id;code=$hosts[$phase].ExitCode;
                    pending=$item.commandPending;job=$item.job;instance=$item.instance;elapsed=$heldMs;settled=$settled;
                    blocked=$item.blocked;mainAlive=!$editor.HasExited;ordinaryAlive=!$ordinary.HasExited}
                if($settled){throw 'Settlement recorded during termination'}
            }
            if($item.event -in 'ready','result','failure'){Write-Lifecycle $item.event}
        }
        $lines=$items.Count
        for($idx=0;$idx -lt $kills;$idx++){
            $elapsed=([datetime]::UtcNow-$crashTimes[$idx]).TotalMilliseconds
            foreach($threshold in 0,1000,5000,15000,30000,90000){
                $key="$idx-$threshold"
                if($elapsed -ge $threshold -and !$observations.ContainsKey($key)){
                    $observations[$key]=!$consoles[$idx].HasExited
                    Write-ControllerEvent retirement @{phase=$idx;pid=$consoles[$idx].Id;elapsed=[int]$elapsed;
                        threshold=$threshold;alive=$observations[$key];workerAlive=!$hosts[$idx].HasExited}
                }
            }
        }
    }
    if(!$editor.HasExited){Write-Lifecycle 'timeout';throw 'Disposable editor timeout'}
    $children=@($hosts+$consoles)
    if($ordinary){$children+=$ordinary}
    $shutdown=[datetime]::UtcNow.AddSeconds(25)
    while(@($children|Where-Object {!$_.HasExited}).Count -and [datetime]::UtcNow -lt $shutdown){Start-Sleep -Milliseconds 250}
    Write-Lifecycle 'shutdown'
    $remaining=@($children|Where-Object {!$_.HasExited}).Count
    $pipes=@([IO.Directory]::GetFiles('\\.\pipe\')|ForEach-Object {[IO.Path]::GetFileName($_)})
    $bound=@($consoles|Where-Object {"PPTPipeCode$($_.Id)" -in $pipes}).Count
    $ended=if(Test-Path -LiteralPath "$probe/read-end.json"){Get-Content -LiteralPath "$probe/read-end.json" -Raw|ConvertFrom-Json}
    $ping=@(Get-Content -LiteralPath "$probe/ordinary.jsonl" -ErrorAction SilentlyContinue|ForEach-Object {$_|ConvertFrom-Json})
    $delivered=@(Get-Content -LiteralPath "$probe/ledger.jsonl" -ErrorAction SilentlyContinue|ForEach-Object {$_|ConvertFrom-Json})
    Write-ControllerEvent shutdown @{remaining=$remaining;bound=$bound;exitCode=$editor.ExitCode;readEnd=$ended;
        receipts=$delivered.Count;pings=$ping.Count;crashes=$kills}
    # Only record the known error classifications from this disposable user's Pro Tools output.
    $reports = @(foreach($f in Get-ChildItem -LiteralPath "$user/logs" -Recurse -File -Filter '*.log' -ErrorAction SilentlyContinue){
        if($f.Name -notlike '*PowerShell Pro Tools*'){continue}
        $content = Get-Content -LiteralPath $f.FullName -Raw
        if(!$content){continue}
        foreach($part in [regex]::Split($content,'(?m)^\[(?=\d+:\d+:\d+[.]\d+\])')){
            if($part -notmatch '^(\d+:\d+:\d+[.]\d+)\] Editor command failed\.'){continue}
            $when=$Matches[1]
            $kind = switch -Regex ($part) {
                'GetEditorCommandTimeout' {'expired-on-arrival';break}
                'Editor command expired[\s\S]*Scheduler' {'expired-on-dispatch';break}
                'Editor command expired' {'expired';break}
                're-entered or its ownership' {'ownership';break}
                'No pushed PowerShell session' {'no-push';break}
                'active PowerShell session is not' {'different';break}
                'could not enter the selected' {'enter';break}
                'PowerShell Editor Services cannot identify' {'frame';break}
                'ObjectDisposedException' {'disposed';break}
                'InvalidOperationException' {'invalid';break}
                'Finish editing' {'draft';break}
                'cancel' {'cancelled';break}
                'Return to the local' {'remote';break}
                'debugging' {'debug';break}
                'TimeoutException' {'timeout';break}
                default {'unknown'}
            }
            [ordered]@{time=$when;kind=$kind}
        }
    })
    ConvertTo-Json -InputObject $reports -Depth 4 -Compress | Tee-Object "$root/reports/$name-errors.json"
    if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
    $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
    $checks = foreach ($i in 0,1) {
        $old = @($settings,$workspace)[$i]
        $new = Get-Content -LiteralPath $files[$i] -Raw | ConvertFrom-Json -AsHashtable
        $keys = @($old.Keys) + @($new.Keys) | Sort-Object -Unique
        $changed = @($keys | Where-Object {
            !$old.ContainsKey($_) -or !$new.ContainsKey($_) -or
            (ConvertTo-Json $old[$_] -Compress) -cne (ConvertTo-Json $new[$_] -Compress)
        })
        [ordered]@{ scope=@('user','workspace')[$i]; keys=$changed
            identical=($initial[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash) }
    }
    $checks | ConvertTo-Json -Depth 5 -Compress | Tee-Object "$root/reports/$name-settings.json"
    if ($checks | Where-Object { $_['keys'] -match '^(terminal|poshProTools)\.' }) { throw 'Terminal or product settings changed' }
    if ($checks | Where-Object {!$_.identical}) { throw 'Settings changed' }
    if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).reason)" }
    $samples=@($events|Where-Object event -eq result)
    $completed=@($events|Where-Object event -eq done)
    $candidate=($Scenario -eq 'candidate')
    if($editor.ExitCode -ne 0 -or $remaining -or $bound -or $children.Count -ne 7){throw 'Shutdown failed'}
    if($kills -ne 2 -or @($events|Where-Object event -eq start).Count -ne 3 -or @($events|Where-Object event -eq active).Count -ne 3 -or
       $samples.Count -ne 3 -or $completed.Count -ne 1 -or $completed[0].duration -lt 125000 -or $completed[0].crashes -ne 2 -or
       @($samples.runspace|Sort-Object -Unique).Count -ne 3 -or @($samples.instance|Sort-Object -Unique).Count -ne 3 -or
       @($samples.ordinary|Sort-Object -Unique).Count -ne 1 -or @($samples.window|Sort-Object -Unique).Count -ne 1 -or
       @($samples|Where-Object {!$_.matched -or !$_.noReplay -or $_.delivered -ne $candidate}).Count){throw 'Incomplete recovery'}
    if($candidate -and (@($samples.worker|Sort-Object -Unique).Count -ne 3 -or
       $completed[0].stale -ne 12 -or $completed[0].deliveries -ne 3 -or $completed[0].acks -ne 6)){throw 'Incomplete command checks'}
    if($ended.nonempty -or $ping.Count -ne 6 -or @($ping|Where-Object {!$_.valid}).Count -or
       $delivered.Count -ne (17+3*[int]$candidate) -or (Test-Path -LiteralPath "$probe/stale.txt")){throw 'Possible replay or unexpected input'}
    $held=@($events|Where-Object event -eq held)
    $reused=@($events|Where-Object event -eq reuse)
    $guards=@($events|Where-Object event -eq guard)
    $minimum=if($candidate){608000}else{100000}
    if($held.Count -ne 1 -or $held[0].issued -ne $candidate -or $held[0].pending -ne $candidate -or !$held[0].promptUnanswered -or
       $held[0].elapsed -lt 1000 -or $reused.Count -ne 1 -or $held[0].job -ne $reused[0].job -or
       $held[0].instance -ne $reused[0].old -or $reused[0].old -eq $reused[0].instance -or
       $guards.Count -ne 7 -or @($guards|Where-Object {!$_.unread -or $_.job -ne $held[0].job}).Count -or
       @($guards|Where-Object {$_.replacement -and $_.instance -eq $reused[0].instance}).Count -ne 6 -or
       $samples[-1].observedMs -lt $minimum -or $samples[-1].job -eq $held[0].job -or
       'settlement' -in $events.event -or (Test-Path -LiteralPath "$probe/settled.json")){throw 'Pending delivery or reuse checks failed'}
    if($reports.Count){throw 'Editor command errors'}
    if(!$observations.ContainsKey('0-90000') -or !$observations.ContainsKey('1-90000')){throw 'Short observation window'}
    if($observations['0-90000'] -or $observations['1-90000'] -or $samples[-1].priorTerminals){throw 'Prior console still present after recovery interval'}
}
$problems=@()
foreach($scenario in 'candidate','baseline'){
    try {Invoke-TerminalCase abrupt ([bool]::Parse($env:KEEP)) -Scenario $scenario}
    catch {Write-Warning "$scenario failed at line $($_.InvocationInfo.ScriptLineNumber) - $($_.Exception.Message)";$problems+=$scenario}
}
if($problems.Count){throw "Failed profiles $problems"}
