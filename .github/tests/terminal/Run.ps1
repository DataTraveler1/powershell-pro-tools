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
    if ($Scenario -ne 'baseline') {Copy-Item "$root/unpacked/extension" $target -Recurse}
    Copy-Item "$PSScriptRoot/Control.ps1","$PSScriptRoot/Probe.ps1" $probe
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
    $minutes=if($Scenario -eq 'baseline'){5}else{50}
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
    $expectedPhases=if($Scenario -eq 'baseline'){2}else{6}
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
    if($Scenario -eq 'baseline'){
        if($observations.Count -ne 2 -or ($observations|Where-Object main -ne $editor.Id) -or @($events|Where-Object event -eq retired).Count -ne 1){throw 'Missing baseline'}
        return
    }
    if ($observations.Count -ne 6 -or ($observations | Where-Object {!$_.connected -or !$_.matched -or !$_.noReplay -or $_.main -ne $editor.Id})) {throw 'Unsafe or incomplete reload'}
    $pre=@($events|Where-Object event -eq unattended)
    $post=@($events|Where-Object event -eq unattendedComplete)
    $reload=@($events|Where-Object {$_.event -eq 'reload' -and $_.phase -eq 1})
    if($pre.Count -ne 1 -or $post.Count -ne 1 -or $reload.Count -ne 1 -or $pre[0].phase -ne 1 -or $post[0].phase -ne 1 -or
        $post[0].idleMs -lt 1800000 -or ($post[0].ms-$pre[0].ms) -lt 1800000 -or $reload[0].ms -lt $post[0].ms -or
        $passive[2].ms -le $reload[0].ms -or !$passive[2].restored -or $observations[2].phase -ne 2 -or $observations[2].idleMs -lt 60000) {throw 'Incomplete idle / reload / post-recovery sequence'}
    if ($done.duration -lt 2100000 -or ($observations.idleMs|Measure-Object -Sum).Sum -lt 309950 -or $done.receipts -ne 24 -or $done.pings -ne 12) {throw 'Missing coverage'}
    if ($audits.Count -ne 12 -or @($audits.job|Sort-Object -Unique).Count -ne 12 -or ($audits|Where-Object {!$_.consumed})) {throw 'Delivery gap'}
    if (($observations.stale|Measure-Object -Sum).Sum -ne 60 -or @($events|Where-Object event -eq retired).Count -ne 5) {throw 'Reference coverage'}
    foreach($key in 'runspace','worker','scope'){
        if (@($observations.$key|Sort-Object -Unique).Count -ne 6) {throw "Unexpected $key"}
    }
    $expected=if($Enabled){1}else{6}
    if(@($observations.session|Sort-Object -Unique).Count -ne $expected){throw 'Wrong persistence state'}
    if($reports.Count){throw 'Unexpected editor command failure'}
}
$issues=@()
foreach($case in 'baseline','reload'){
    try {Invoke-TerminalCase exact ([bool]::Parse($env:KEEP)) -Scenario $case}
    catch {$issues+="${case} $($_.Exception.Message)"; Write-Warning $issues[-1]}
}
if ($issues.Count){throw ($issues -join '; ')}
