$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [string]$Scenario='') {
    $name = "$Mode-$Enabled$Scenario"
    $longIdle=$Scenario -eq 'reload' -and $env:EDITOR -eq '1.151.1'
    $minimum=if($longIdle){1800000}else{14000}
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
    if($env:ENGINE -eq '7.7.1'){
        $settings['powershell.powerShellAdditionalExePaths']=@{ 'Fixture 7.7.1'=(Join-Path $root 'pwsh771\pwsh.exe') }
        $settings['powershell.powerShellDefaultVersion']='Fixture 7.7.1'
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
    if ($Scenario -ne 'baseline') {Copy-Item "$root/unpacked/extension" $target -Recurse}
    Copy-Item "$PSScriptRoot/Control.ps1","$PSScriptRoot/Probe.ps1" $probe
    Copy-Item "$PSScriptRoot/probe.js" $probe

    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        longIdle=$longIdle; editor=$env:EDITOR; engine=$env:ENGINE; polling=$env:POLLING; report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario;pwsh=(Get-Command pwsh.exe -CommandType Application|Select-Object -First 1).Source
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $minutes=if($longIdle){44}else{8}
    $deadline = [datetime]::UtcNow.AddMinutes($minutes)
    $progressAt = [DateTime]::UtcNow.AddMinutes(2)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 1
        # Keep the workflow log live without interacting with the editor or its terminals.
        if ([DateTime]::UtcNow -ge $progressAt) {
            Write-Host "Disposable $Scenario editor remains open. Observations received $lines"
            $progressAt = [DateTime]::UtcNow.AddMinutes(2)
        }
        if (Test-Path $report) {
            $items = @(Get-Content $report)
            $items | Select-Object -Skip $lines | ForEach-Object { Write-Host $_ }
            $lines = $items.Count
        }
    }
    if (!$editor.HasExited) {
        $editor.Kill($true)
        throw 'Disposable editor timeout'
    }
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
    if (!(($events | Where-Object event -eq done))) { throw 'Missing completion' }
    $observations = @($events | Where-Object event -eq result)
    $audits = @($events | Where-Object event -eq audit)
    $done = $events | Where-Object event -eq done
    $passive=@($events|Where-Object event -eq passive)
    $expectedPhases=2
    if($passive.Count -ne $expectedPhases -or @($passive|Where-Object {
        !$_.microsoft -or !$_.beforeRegistration -or !$_.matched -or $_.product -ne ($Scenario -ne 'baseline') -or
        $_.endpoint -ne ($Scenario -ne 'baseline') -or $_.restored -ne ($_.phase -ne 0)
    }).Count){throw 'Missing passive activation evidence'}
    if($observations.Count -ne $passive.Count -or ($passive.pid -join ',') -ne ($observations.pid -join ',')){throw 'Passive PID changed'}
    $last=$observations[-1]
    $tracked=@($last.host,$last.pid,$last.ordinary)+@($events | Where-Object {$_.event -eq 'ambient' -and $_.phase -eq $last.phase} | ForEach-Object pid)
    $until=[DateTime]::UtcNow.AddSeconds(25)
    do {
        $alive=@(Get-Process -Id $tracked -ErrorAction SilentlyContinue|Where-Object {$_.StartTime -le $editor.ExitTime})
        if(!$alive.Count){break}
        Start-Sleep -Milliseconds 400
    } while([DateTime]::UtcNow -lt $until)
    $shutdown=[ordered]@{main=$editor.Id;code=$editor.ExitCode;tracked=$tracked;remaining=@($alive|ForEach-Object Id)}
    $shutdown|ConvertTo-Json -Depth 4 -Compress|Tee-Object "$root/reports/$name-exit.json"
    if($editor.ExitCode -ne 0 -or $alive.Count){throw 'Editor did not exit cleanly'}
    $pre=@($events|Where-Object {$_.event -eq 'unattended' -and $_.phase -eq 0})
    $post=@($events|Where-Object {$_.event -eq 'unattendedComplete' -and $_.phase -eq 0})
    $reload=@($events|Where-Object event -eq reload)
    if($pre.Count -ne 1 -or $post.Count -ne 1 -or $reload.Count -ne 1 -or
       $post[0].idleMs -lt $minimum -or ($post[0].ms-$pre[0].ms) -lt $minimum -or
       $observations[0].ms -le $post[0].ms -or $reload[0].ms -lt $observations[0].ms -or
       $passive[1].ms -le $reload[0].ms -or !$passive[1].restored -or
       ($observations|Where-Object main -ne $editor.Id) -or @($events|Where-Object event -eq retired).Count -ne 1) {throw 'Incomplete idle / live / reload sequence'}
    if(@($observations.runspace|Sort-Object -Unique).Count -ne 2){throw 'Runspace replacement'}
    $expected=if($Enabled){1}else{2}
    if(@($observations.session|Sort-Object -Unique).Count -ne $expected){throw 'Wrong persistence state'}
    if($Scenario -eq 'baseline'){return}
    if ($observations | Where-Object {!$_.connected -or !$_.matched -or !$_.noReplay}) {throw 'Unsafe or incomplete reload'}
    if ($done.duration -lt $minimum -or $done.receipts -ne 8 -or $done.pings -ne 4) {throw 'Missing coverage'}
    if ($audits.Count -ne 4 -or @($audits.job|Sort-Object -Unique).Count -ne 4 -or ($audits|Where-Object {!$_.consumed})) {throw 'Delivery gap'}
    if (($observations.stale|Measure-Object -Sum).Sum -ne 4) {throw 'Reference coverage'}
    foreach($key in 'worker','scope'){
        if (@($observations.$key|Sort-Object -Unique).Count -ne 2) {throw "Unexpected $key"}
    }
    $live=@($events|Where-Object event -eq live)
    if($live.Count -ne 2 -or $live[0].ms -lt $post[0].ms -or $live[0].ms -gt $reload[0].ms){throw 'Missing live check'}
    if($reports.Count){throw 'Unexpected editor command failure'}
}
$failures=@()
foreach($scenario in 'baseline','reload'){
    $env:POLLING=if ($scenario -eq 'baseline') {'microsoft'} else {'default'}
    try { Invoke-TerminalCase exact ([bool]::Parse($env:KEEP)) -Scenario $scenario }
    catch {
        $failures+="$scenario failed. $($_.Exception.Message)"
        Write-Warning $failures[-1]
    }
}
if($failures.Count){throw ($failures -join ' / ')}
