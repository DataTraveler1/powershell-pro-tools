$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [string]$Scenario) {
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
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    Copy-Item "$root/guarded" $target -Recurse
    Copy-Item "$root/observed.js" "$target/out/extension.js" -Force
    Copy-Item "$PSScriptRoot/probe.js","$PSScriptRoot/LocalSession.ps1" $probe
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(150)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 1
        if (Test-Path $report) {
            $items = @(Get-Content $report)
            $items | Select-Object -Skip $lines | ForEach-Object { Write-Host $_ }
            $lines = $items.Count
        }
    }
    if (!$editor.HasExited) {
        throw 'Disposable editor timeout'
    }
    if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
    $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
    if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).message)" }
    if ('done' -notin $events.event) { throw 'Missing completion' }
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
    if ($checks | Where-Object { !$_.identical }) { throw 'Disposable profile settings changed' }
    $result=($events | Where-Object event -eq done)
    if (!$result.complete -or !$result.stable -or !$result.confirmed -or !$result.pinned -or $result.transitions -lt 2) {
        throw 'Incomplete or unconfirmed navigation sample'
    }
    if (!$result.passed -or !$result.serial -or !$result.matched -or $result.errors) { throw 'Session transitions were unsafe' }
    if ($Scenario -in '-empty','-slow' -and $result.ops.Count -ne 2) { throw 'Missing deliberate transitions' }
    if ($Scenario -eq '-empty' -and !$result.cleared) { throw 'Missing empty editor observation' }
    Write-Host "Recorded $name, routing match $($result.matched), errors $($result.errors)"
}
$enabled=[bool]::Parse($env:PERSISTENCE)
foreach($caseName in '-slow','-fast-to-b','-fast-to-a','-burst-to-b','-burst-to-a','-ten-to-b','-empty') {
    try { Invoke-TerminalCase observed $enabled -Scenario $caseName }
    catch { $errorsSeen.Add("$caseName $($_.Exception.Message)") }
}
if ($errorsSeen.Count) {throw ($errorsSeen -join ', ')}
