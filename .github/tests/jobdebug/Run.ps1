$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-JobCase([string]$Mode, [bool]$Enabled, [string]$Scenario='') {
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
        'powershell.startAutomatically'=$true; 'debug.confirmOnExit'='never'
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
    $folder = if ($Mode -eq 'corrected') { 'corrected' } else { 'unpacked' }
    Copy-Item "$root/$folder/extension" $target -Recurse
    $bundle = Join-Path $target 'out/extension.js'
    $original = (Get-FileHash $bundle).Hash
    $expected = if ($Mode -eq 'corrected') { '5342A7EE7D204CB8E23B1C08EBC8A2CC0B2F12CCDAA4A902C221F4CAD03AC8EC' } else { '5342A7EE7D204CB8E23B1C08EBC8A2CC0B2F12CCDAA4A902C221F4CAD03AC8EC' }
    if ($original -cne $expected) {throw 'Wrong source bundle'}
    $hostFile = Join-Path $target 'Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll'
    $expectedHost = if ($Mode -eq 'corrected') { 'E3FA3D61D60D59EC63468ACB79F3EB6CD7531AF132C04E2F7D19AE2F88FB915B' } else { 'BECABC01A1892145E477AACC9606FDC6745923D413001A468039FB08A4CC99A6' }
    if ((Get-FileHash -LiteralPath $hostFile).Hash -cne $expectedHost) {throw 'Wrong installed host'}
    foreach ($item in 'Setup.ps1','Target.ps1','probe.js') { Copy-Item "$PSScriptRoot/$item" $probe }
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario; hash=$original; hostHash=$expectedHost
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(185)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 600
    }
    if (!$editor.HasExited) { throw 'Disposable editor timeout' }
    if ((Get-FileHash -LiteralPath $hostFile).Hash -cne $expectedHost) {throw 'Changed installed host'}
    # Only classify diagnostic entries in this disposable profile's Pro Tools
    # output. Do not include log text, source, paths or user settings.
    $diagnostics = @(foreach ($file in Get-ChildItem -LiteralPath "$user/logs" -Recurse -File -Filter '*PowerShell Pro Tools*.log') {
        $content = Get-Content -LiteralPath $file.FullName -Raw
        if (!$content) {continue}
        foreach ($section in [regex]::Split($content,'(?m)^\[(?=\d+:\d+:\d+[.]\d+\])')) {
            if ($section -notmatch '^\d+:\d+:\d+[.]\d+\] Editor command failed\.') {continue}
            [ordered]@{
                wrongMode = ($section -match 'DebugJobWrongDebugMode')
                diagnostic = ($section -match 'The current PowerShell debugger mode does not support Debug-Job \(DebugJobWrongDebugMode\)\.')
            }
        }
    })
    ConvertTo-Json -InputObject $diagnostics -Compress | Tee-Object "$root/reports/$name-diagnostic.json"
    if (!(Test-Path -LiteralPath $report)) { throw "Probe did not activate. Exit $($editor.ExitCode)" }
    $events = @(Get-Content -LiteralPath $report | ForEach-Object {
        Write-Host $_
        $_ | ConvertFrom-Json
    })
    $checks = foreach ($i in 0,1) {
        [ordered]@{scope=@('user','workspace')[$i]; identical=($initial[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash)}
    }
    $checks | ConvertTo-Json -Compress | Tee-Object "$root/reports/$name-settings.json"
    if ($checks | Where-Object {!$_.identical}) { throw 'Settings changed' }
    if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).reason)" }
    if ($editor.ExitCode -ne 0 -or @($events | Where-Object event -eq start).Count -ne 1 -or
        @($events | Where-Object event -eq dispatch).Count -ne 1 -or
        @($events | Where-Object event -eq done).Count -ne 1) {throw 'Incomplete observation'}
    $done = $events | Where-Object event -eq done
    $done | Add-Member -NotePropertyName diagnostics -NotePropertyValue $diagnostics
    $script:results["$Mode-$Scenario"] = $done
}
$script:results = @{}
if ($env:GATE -eq 'diagnostic') {
    Invoke-JobCase 'corrected' $true -Scenario 'quiet'
    $script:results | ConvertTo-Json -Depth 5 | Tee-Object "$root/reports/diagnostic.json"
    $row = $script:results['corrected-quiet']
    if (!$row.observed -or $row.starts -ne 1 -or $row.stops) {throw 'No matching held and released job'}
    if ($row.active -or $row.ends -ne 1) {Write-Warning 'Debug session termination was not observed at 45 seconds'}
    return
}
if ($env:GATE -ne 'default') {throw 'Unexpected test gate'}
$case = 'default'
foreach ($mode in 'native','prior','corrected') {
        try { Invoke-JobCase $mode ([bool]::Parse($env:KEEP)) -Scenario $case }
        catch {
            $errorsSeen.Add("$case $mode - $($_.Exception.Message)")
            Write-Warning $errorsSeen[-1]
        }
}
$script:results | ConvertTo-Json -Depth 5 | Tee-Object "$root/reports/comparison.json"
# Require independent evidence from the PowerShell error stream, public
# command, background process and the Pro Tools channel.
foreach ($mode in 'native','prior','corrected') {
    $row = $script:results["$mode-default"]
    if (!$row -or !$row.early -or !$row.stillRunning -or !$row.unchangedMode -or $row.errorCount -ne 1 -or
        $row.active -or $row.starts -or $row.stops) { $errorsSeen.Add("$mode default job state") }
    if ($mode -eq 'native' -and (!$row.wrongMode -or $row.accepted -or
        $row.reason -notlike 'DebugJobWrongDebugMode,*')) { $errorsSeen.Add('Native refusal control') }
    if ($mode -eq 'prior' -and (!$row.accepted -or !$row.acknowledgedRejection)) {
        $errorsSeen.Add('Prior acknowledgment control')
    }
    if ($mode -eq 'corrected' -and ($row.accepted -or !$row.wrongMode -or $row.reason -ne 'command-failure' -or
        !($row.diagnostics | Where-Object { $_.wrongMode -and $_.diagnostic }))) {
        $errorsSeen.Add('Missing explicit refusal or output diagnostic')
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ', ') }
