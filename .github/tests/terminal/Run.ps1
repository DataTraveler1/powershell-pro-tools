$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [switch]$Restart, [switch]$Cycle, [switch]$Override) {
    $name = "$Mode-$Enabled" + $(if ($Override) { '-override' })
    $profile = "$root/$name"
    $user = "$profile/user"
    $extensions = "$profile/ext"
    $probe = "$extensions/fixture.ppt-probe-0.0.1"
    $project = "$profile/project"
    $report = "$root/reports/$name.jsonl"
    Write-Host "Testing $name on VS Code $env:EDITOR, Microsoft PowerShell $env:PSEXT"
    $null = New-Item -Type Directory -Path "$user/User",$probe,"$project/.vscode"
    $settings = @{
        'update.mode'='none'; 'extensions.autoUpdate'=$false; 'extensions.autoCheckUpdates'=$false
        'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
        'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$Enabled -xor $Override.IsPresent
        'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
        'poshProTools.statusBar.performanceVisibility'=$false
    }
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    if ($Override) { $workspace['terminal.integrated.enablePersistentSessions'] = $Enabled }
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    if ($Mode -ne 'microsoft') {
        $src = if ($Mode -eq 'diagnostic') { 'guarded' } else { $Mode }
        $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
        Copy-Item "$root/$src" $target -Recurse
        if ($Mode -eq 'diagnostic') { Copy-Item "$root/diagnostic.js" "$target/out/extension.js" -Force }
    }
    Copy-Item "$PSScriptRoot/probe.js" $probe
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        restart=$Restart.IsPresent; cycle=$Cycle.IsPresent
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    foreach ($launch in 1,2) {
        $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds($(if ($Cycle) { 240 } else { 120 }))
        $lines = 0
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
    if (($initial -join ',') -cne ((Get-FileHash -LiteralPath $files).Hash -join ',')) { throw 'Settings changed' }
    Write-Host "$name finished. User and workspace settings remained byte-identical."
}
function Test-TerminalCase {
    param([string]$Mode,[bool]$Enabled,[switch]$Restart,[switch]$Cycle,[switch]$Override)
    try { Invoke-TerminalCase @PSBoundParameters }
    catch { $errorsSeen.Add("$Mode-$Enabled $_"); Write-Warning "$Mode-$Enabled $_" }
}
$stable = $env:PSEXT -eq '2025.4.0'
Test-TerminalCase microsoft $true -Restart -Cycle:$stable
if ($stable) {
    Test-TerminalCase microsoft $false -Restart -Cycle
    Test-TerminalCase upstream $true
    Test-TerminalCase upstream $false
}
Test-TerminalCase guarded $true
Test-TerminalCase guarded $false
Test-TerminalCase diagnostic $true -Restart -Cycle:$stable
if ($stable) {
    Test-TerminalCase diagnostic $false -Restart -Cycle
    Test-TerminalCase guarded $true -Override
    Test-TerminalCase guarded $false -Override
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ' / ') }
