$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-RapidCase([string]$Mode, [bool]$Enabled) {
    $name="$Mode-$Enabled"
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
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$Enabled
        'terminal.integrated.persistentSessionReviveProcess'='onExitAndWindowClose'
    }
    $settings | ConvertTo-Json | Set-Content "$user/User/settings.json"
    $workspace = @{}
    @'
function Get-PptDocOnly { }
$PptBufferOnly = 1
Get-
$
Get-PptDoc
'@ | Set-Content "$project/observer.ps1"
    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    if ($Mode -ne 'microsoft') {
        $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
        Copy-Item "$root/guarded" $target -Recurse
        if ($Mode -eq 'observed') { Copy-Item "$root/observed.js" "$target/out/extension.js" -Force }
    }
    Copy-Item "$PSScriptRoot/probe.js" $probe
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(370)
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
    if (!(($events | Where-Object event -eq done))) { throw 'Missing completion' }
    if ($Mode -eq 'observed' -and 'reloaded' -notin $events.event) { throw 'Missing reload evidence' }
    if ((Get-FileHash -LiteralPath $files[0]).Hash -ne $initial[0] -or (Get-FileHash -LiteralPath $files[1]).Hash -ne $initial[1]) { throw 'Settings changed' }
    Write-Host "$name finished with unchanged settings."
}
foreach ($case in 'microsoft','observed','disabled') {
    try {
        if ($case -eq 'disabled') { Invoke-RapidCase observed $false }
        else { Invoke-RapidCase $case $true }
    } catch {
        $errorsSeen.Add("$case $_")
        Write-Warning "$case $_"
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ' / ') }
