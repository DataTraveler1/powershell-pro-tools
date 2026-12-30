$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-PinCase([string]$Scenario, [bool]$Enabled) {
    $name = "restart-$Enabled-$Scenario"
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
    '{}' | Set-Content "$project/.vscode/settings.json"
    '# pinned' | Set-Content "$project/pinned.ps1"
    '# local' | Set-Content "$project/local.ps1"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    Copy-Item "$root/unpacked/extension" $target -Recurse
    if ($Scenario -eq "observer") {
        Copy-Item "$root/observed.js" "$target/out/extension.js" -Force
        Copy-Item "$root/diagnostic-host/PowerShellProTools.VSCode.dll" "$target/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll" -Force
    }
    Copy-Item "$PSScriptRoot/probe.js","$PSScriptRoot/LocalSession.ps1" $probe
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; scenario=$Scenario; version=$env:PSEXT
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(780)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 1
        if (Test-Path $report) {
            $items = @(Get-Content $report)
            $items | Select-Object -Skip $lines | ForEach-Object { Write-Host $_ }
            $lines = $items.Count
        }
    }
    if (!$editor.HasExited) { throw 'Disposable editor timeout' }
    # Inspect only the extension's own output channel. No log lines leave this runner.
    $output=@(Get-ChildItem -LiteralPath "$user/logs" -Recurse -File -Filter '*PowerShell Pro Tools.log')
    $diagnosis=[ordered]@{scenario=$Scenario;outputs=$output.Count;commands=0;expired=0;noChild=0;entryChanged=0;cancelled=0;other=0}
    foreach($log in $output) {
        $text=Get-Content -LiteralPath $log.FullName -Raw
        if(!$text){continue}
        $blocks=$text -split 'Editor command failed\. '
        for($n=1;$n -lt $blocks.Count;$n++) {
            $diagnosis.commands++
            $block=($blocks[$n] -split '(?m)^\[\d+[:.]')[0]
            if ($block -match 'Editor command expired') { $diagnosis.expired++ }
            elseif ($block -match 'No pushed PowerShell session') { $diagnosis.noChild++ }
            elseif ($block -match 'not the pinned session|re-entered|session has changed') { $diagnosis.entryChanged++ }
            elseif ($block -match 'CanceledException') { $diagnosis.cancelled++ }
            else { $diagnosis.other++ }
        }
    }
    $diagnosis|ConvertTo-Json -Compress|Tee-Object "$root/reports/$name-classification.json"
    if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
    $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
    $checks = foreach ($i in 0,1) {
        [ordered]@{ scope=@('user','workspace')[$i]
            identical=($initial[$i] -ceq (Get-FileHash -LiteralPath $files[$i]).Hash) }
    }
    $checks | ConvertTo-Json -Depth 5 -Compress | Tee-Object "$root/reports/$name-settings.json"
    if ($checks | Where-Object { !$_.identical }) { throw 'Disposable profile settings changed' }
    if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).message)" }
    $result=@($events | Where-Object event -eq done)
    if ($result.Count -ne 1 -or !$result[0].replaced) {throw 'Missing replacement'}
    if (!$result[0].safe -or !$result[0].passed -or $result[0].cycles -ne 10 -or @($events|Where-Object event -eq cycle).Count -ne 10) {throw 'Unexpected session transition'}
}
foreach($caseName in 'packaged','observer') {
    try { Invoke-PinCase $caseName ([bool]::Parse($env:KEEP)) }
    catch { $errorsSeen.Add("$caseName $($_.Exception.Message)") }
}
if ($errorsSeen.Count) {throw ($errorsSeen -join ', ')}
