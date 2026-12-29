$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$failed = [Collections.Generic.List[string]]::new()
function Invoke-Profile([string]$Mode) {
    $profile = "$root/fixture-$Mode"
    $user = "$profile/user"
    $extensions = "$profile/extensions"
    $probe = "$extensions/fixture.busy-check-0.0.1"
    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    if ($Mode -eq 'history-draft') { $target = "$extensions/[a] fixture's PPT" }
    $project = "$profile/project"
    $report = "$root/reports/$Mode.jsonl"
    $null = New-Item -Type Directory -Path "$user/User",$probe,"$project/.vscode","$profile/signals"
    @{
        'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
        'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
        'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
        'powershell.startAutomatically'=$true
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$true
    } | ConvertTo-Json | Set-Content "$user/User/settings.json"
    '{}' | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    Copy-Item "$root/guarded" $target -Recurse
    Copy-Item "$root/observed.js" "$target/out/extension.js" -Force
    Copy-Item "$PSScriptRoot/probe.js","$root/resolver.js" $probe
    @{
        name='busy-check'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; mode=$Mode; version=$env:PSEXT; editor=$env:EDITOR; attempt=$env:ATTEMPT
        timing=$env:TIMING; signals="$profile/signals"
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    if (!$editor.WaitForExit(135000)) { $editor.Kill($true); throw 'Isolated editor timed out' }
    if (!(Test-Path -LiteralPath $report)) { throw 'No observer evidence' }
    Get-Content -LiteralPath $report
    $events = @(Get-Content -LiteralPath $report | ForEach-Object { $_ | ConvertFrom-Json })
    $unchanged = !(Compare-Object $initial (Get-FileHash -LiteralPath $files).Hash)
    [ordered]@{mode=$Mode;unchanged=$unchanged} | ConvertTo-Json -Compress | Add-Content -LiteralPath $report
    if (!$unchanged -or 'failure' -in $events.event -or 'result' -notin $events.event) { throw 'Observation incomplete' }
}
$cases = @('idle','selection','sleep','prompt')
if ($env:TIMING -eq 'receive') {
    $cases += 'expired'
    $cases += if ($env:ATTEMPT -eq '1') {'history-empty'} else {'history-draft'}
}
foreach ($mode in $cases) {
    Write-Host "Testing $env:PSEXT $env:TIMING $mode attempt $env:ATTEMPT"
    try { Invoke-Profile $mode }
    catch { $failed.Add($mode); Write-Warning "Incomplete observation for $mode" }
}
if ($failed.Count) {throw ('Missing observations in ' + ($failed -join ', '))}
