$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [switch]$Restart, [switch]$Cycle, [switch]$Override, [string]$Scenario='') {
    $name = "$Mode-$Enabled$Scenario" + $(if ($Override) { '-override' })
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
        'powershell.startAutomatically'=($Scenario -ne '-manual')
        'powershell.integratedConsole.startInBackground'=($Scenario -eq '-hidden')
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$Enabled -xor $Override.IsPresent
        'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
    }
    if ($env:TRACK -eq 'control') { $settings['poshProTools.statusBar.performanceVisibility']=$false }
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"
    if ($Scenario -eq '-windows') {
        $null = New-Item -Type Directory "$profile/second"
        Copy-Item "$project/seed.ps1" "$profile/second"
    }
    if ($Override) { $workspace['terminal.integrated.enablePersistentSessions'] = $Enabled }
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    if ($Mode -ne 'microsoft') {
        $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
        Copy-Item "$root/guarded" $target -Recurse
        if ($Mode -eq 'observed') { Copy-Item "$root/observed.js" "$target/out/extension.js" -Force }
        if ($Scenario -eq '-retry') {
            $manifest = "$target/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.psd1"
            Move-Item -LiteralPath $manifest -Destination "$probe/held.psd1"
        }
    }
    Copy-Item "$PSScriptRoot/probe.js" $probe
    if ($Scenario -eq '-debug') {
        if ($env:RESOLVER) { Copy-Item "$root/resolver.js" $probe }
        @'
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'debug.id'), [string]$PID)
Start-Sleep -Seconds 6
'@ | Set-Content "$project/debug.ps1"
    }
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        ambiguity=($Scenario -eq '-selection'); manual=($Scenario -eq '-manual')
        debug=($Scenario -eq '-debug')
        candidate=($env:PRODUCT -ne $env:CONTROL); scenario=$Scenario
        track=$env:TRACK
        restart=$Restart.IsPresent; cycle=$Cycle.IsPresent
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    foreach ($launch in 1,2) {
        $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds($(if ($Cycle) { 240 } else { 120 }))
        while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Seconds 1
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
        if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
        $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
        if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).message)" }
        if ('done' -in $events.event) { break }
        if ($launch -ne 1 -or !$Cycle -or (Get-Content "$probe/phase") -ne 'relaunch') { throw 'Unexpected early exit' }
    }
    if (!(($events | Where-Object event -eq done))) { throw 'Missing completion' }
    if ($Cycle -and (Compare-Object @('cold','reload','extension-host','relaunch') @($events | Where-Object event -eq start | ForEach-Object phase))) { throw 'Incomplete lifecycle' }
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
    if ($Mode -in 'observed','exact') {
        if ($checks | Where-Object { !$_.identical }) { throw 'Disposable profile settings changed' }
        $phases = if ($Cycle) { 4 } elseif ($Scenario -eq '-windows') { 2 } else { 1 }
        if ($Scenario -eq '-windows' -and 'peer-ok' -notin $events.event) { throw 'Missing second window confirmation' }
        $restarts = if (!$Restart) { 0 } elseif ($Cycle) { 2 } else { 1 }
        if ($Scenario -eq '-logger') { $phases++ }
        if (@($events | Where-Object event -eq ready-check).Count -ne ($phases+$restarts)) { throw 'Missing readiness confirmation' }
        if (@($events | Where-Object event -eq recovered).Count -ne $restarts) { throw 'Missing replacement confirmation' }
        $transitions = $restarts + $(if ($Cycle) { 3 } else { 0 })
        Write-Host "Validated $transitions transitions on persistence $Enabled."
    }
    if ($Mode -eq 'guarded') {
        $activated = @($events | Where-Object event -eq activated)
        if ($activated.Count -ne 1) { throw 'Missing activation' }
        if ($Enabled) {
            $prompt = $events | Where-Object event -eq prompt
            if (!$prompt.pending -or $activated[0].reverse -ne 'ENOENT') { throw 'Activation block not reproduced' }
        } elseif ($activated[0].reverse -ne 'ok') { throw 'Control failed' }
        $replacement = $events | Where-Object event -eq replaced
        if (!$replacement.changed -or $replacement.current -ne 'ENOENT' -or (!$Enabled -and $replacement.previous -ne 'ok')) { throw 'Restart control changed' }
    }
    Write-Host "$name finished."
}
function Test-TerminalCase {
    param([string]$Mode,[bool]$Enabled,[switch]$Restart,[switch]$Cycle,[switch]$Override,[string]$Scenario='')
    try { Invoke-TerminalCase @PSBoundParameters }
    catch { $errorsSeen.Add("$Mode-$Enabled $_"); Write-Warning "$Mode-$Enabled $_" }
}
if ($env:TRACK -in 'polling','control','foreground') {
    Test-TerminalCase observed $true -Scenario '-long'
} elseif ($env:TRACK -eq 'startup') {
    Test-TerminalCase observed $true
} elseif ($env:TRACK -eq 'smoke') {
    Test-TerminalCase observed $true -Restart -Cycle
    Test-TerminalCase observed $false -Restart
    Test-TerminalCase exact $true -Restart
} elseif ($env:TRACK -eq 'focus') {
    Test-TerminalCase observed $true -Scenario '-retry'
    Test-TerminalCase observed $true -Scenario '-selection'
    Test-TerminalCase observed $true -Scenario '-logger'
    Test-TerminalCase observed $true -Scenario '-debug'
    Test-TerminalCase observed $true -Restart -Scenario '-windows'
    Test-TerminalCase observed $true -Restart -Scenario '-manual'
    Test-TerminalCase observed $true -Restart -Scenario '-hidden'
    Test-TerminalCase exact $false -Restart -Cycle -Override
    Test-TerminalCase exact $true -Restart -Cycle -Override
} elseif ($env:TRACK -eq 'preview') {
    Test-TerminalCase observed $true -Restart -Cycle
    Test-TerminalCase observed $false -Restart -Cycle
    Test-TerminalCase observed $true -Scenario '-selection'
    Test-TerminalCase observed $true -Scenario '-debug'
    Test-TerminalCase exact $true -Restart
} elseif ($env:TRACK -eq 'repeat') {
    foreach ($index in 1,2) {
        Test-TerminalCase observed ($env:KEEP -eq 'true') -Restart -Cycle -Scenario "-round$index"
    }
} elseif ($env:RESOLVER) {
    Test-TerminalCase microsoft $true -Restart -Scenario '-debug'
} else {
    Test-TerminalCase microsoft $true -Restart
    Test-TerminalCase guarded $true -Restart
    Test-TerminalCase guarded $false -Restart
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ' / ') }
