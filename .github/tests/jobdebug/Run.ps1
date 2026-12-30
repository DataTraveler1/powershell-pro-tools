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
    $folder = if ($Mode -eq 'legacy') { 'legacy' } else { 'unpacked' }
    Copy-Item "$root/$folder/extension" $target -Recurse
    $bundle = Join-Path $target 'out/extension.js'
    $original = (Get-FileHash $bundle).Hash
    $expected = if ($Mode -eq 'legacy') { '144648B6CC67E4CFEEF784E6B04D14E4EFB8A3C9EAE8124B5F33F49E9B6F3E3C' } else { '5342A7EE7D204CB8E23B1C08EBC8A2CC0B2F12CCDAA4A902C221F4CAD03AC8EC' }
    if ($original -cne $expected) {throw 'Wrong source bundle'}
    foreach ($item in 'Setup.ps1','Target.ps1','probe.js') { Copy-Item "$PSScriptRoot/$item" $probe }
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario; hash=$original
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(185)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 600
    }
    if (!$editor.HasExited) { throw 'Disposable editor timeout' }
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
    $script:results["$Mode-$Scenario"] = ($events | Where-Object event -eq done)
}
$script:results = @{}
foreach ($case in 'default','quiet','break') {
    foreach ($mode in 'native','legacy','candidate') {
        try { Invoke-JobCase $mode ([bool]::Parse($env:KEEP)) -Scenario $case }
        catch {
            $errorsSeen.Add("$case $mode - $($_.Exception.Message)")
            Write-Warning $errorsSeen[-1]
        }
    }
}
$script:results | ConvertTo-Json -Depth 5 | Tee-Object "$root/reports/comparison.json"
# Check that a native refusal is observable independently from what the
# command reports. Keep the diagnostic result separate from positive cases.
if (!$script:results['native-default'].wrongMode) { $errorsSeen.Add('Native default mode control not reproduced') }
foreach ($case in 'quiet','break') {
    if (!$script:results["native-$case"].positive) {
        $errorsSeen.Add("Native positive unconfirmed for $case")
    } elseif (!$script:results["legacy-$case"].positive) {
        $errorsSeen.Add("Legacy positive unconfirmed for $case")
    } elseif (!$script:results["candidate-$case"].positive) {
        $errorsSeen.Add("Candidate positive unconfirmed for $case")
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ', ') }
