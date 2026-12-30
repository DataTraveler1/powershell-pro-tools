$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-DeadlineCase([string]$Scenario, [bool]$Enabled) {
    $name = "deadline-$Enabled-$Scenario"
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
    '# fixture' | Set-Content "$project/fixture.ps1"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    $bundles=(Get-Content "$root/reports/versions.json" -Raw|ConvertFrom-Json).bundles
    $source=if($Scenario -eq 'candidate'){$bundles.downloaded}else{$bundles.control}
    Copy-Item "$root/$Scenario/extension" $target -Recurse
    Copy-Item "$root/observed.js" "$target/out/extension.js" -Force
    if((Get-FileHash "$target/out/extension.js").Hash -cne $bundles.observed.hash -or
        (Get-FileHash "$target/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash -cne $source.host){
        throw 'Unexpected JS observer or host'
    }
    Copy-Item "$PSScriptRoot/probe.js","$PSScriptRoot/Jobs.ps1" $probe
    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        report=$report; enabled=$Enabled; scenario=$Scenario; version=$env:PSEXT; hostHash=$source.host; product=$source.sha
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $lines = 0
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(300)
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 1
        if (Test-Path $report) {
            $items = @(Get-Content $report)
            $items | Select-Object -Skip $lines | ForEach-Object { Write-Host $_ }
            $lines = $items.Count
        }
    }
    if (!$editor.HasExited) { throw 'Disposable editor timeout' }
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
    if ($result.Count -ne 1 -or !$result[0].measured -or !$result[0].noReplay -or $result[0].requests -ne 24) {throw 'Incomplete deadline coverage'}
}
foreach($caseName in 'control','candidate'){
    try {Invoke-DeadlineCase $caseName ([bool]::Parse($env:KEEP))}
    catch {$errorsSeen.Add("$caseName $($_.Exception.Message)")}
}
if($errorsSeen.Count){throw ($errorsSeen -join ', ')}
