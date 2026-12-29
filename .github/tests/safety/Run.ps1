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
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    'class Fixture {}' | Set-Content "$project/seed.cs"
    'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"

    if ($Override) { $workspace['terminal.integrated.enablePersistentSessions'] = $Enabled }
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    if ($Mode -ne 'microsoft') {
        $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
        Copy-Item "$root/unpacked/extension" $target -Recurse

    }
    $entry = if ($Scenario -match 'prompt|draft') {'prompt.js'} else {'line.js'}
    Copy-Item "$PSScriptRoot/$entry" "$probe/probe.js"

    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        ambiguity=($Scenario -eq '-selection'); manual=($Scenario -eq '-manual')
        debug=($Scenario -eq '-debug')
        candidate=($env:PRODUCT -ne $env:CONTROL); scenario=$Scenario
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
    if ($checks | Where-Object {!$_.identical}) { throw 'Settings changed' }
    if (@($events | Where-Object event -eq result).Count -ne 1) { throw 'Missing observation' }
}
$enabled = ($env:KEEP -eq 'true')
foreach ($case in 'controlprompt','prompt','controldraft','draft','controlps','ps','ps2','controlcs','cs','cs2') {
    $mode = if ($case.StartsWith('control')) {'microsoft'} else {'exact'}
    try { Invoke-TerminalCase $mode $enabled -Scenario $case }
    catch { Write-Warning "$case $_"; $errorsSeen.Add($case) }
}
if ($errorsSeen.Count) { throw "Incomplete observations for $($errorsSeen -join ', ')" }
