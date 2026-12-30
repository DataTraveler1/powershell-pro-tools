$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$errorsSeen = [Collections.Generic.List[string]]::new()
function Invoke-TerminalCase([string]$Mode, [bool]$Enabled, [string]$Scenario='') {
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
    'class Fixture {}' | Set-Content "$project/seed.cs"
    'function Get-PairMarker {}' | Set-Content "$project/seed.ps1"

    $workspace | ConvertTo-Json | Set-Content "$project/.vscode/settings.json"
    $files = "$user/User/settings.json","$project/.vscode/settings.json"
    $initial = (Get-FileHash -LiteralPath $files).Hash
    Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse

    $target = "$extensions/ironmansoftware.powershellprotools-2026.2.1"
    Copy-Item "$root/unpacked/extension" $target -Recurse
    $dll="$target/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll"
    Copy-Item "$root/diagnostic-host/PowerShellProTools.VSCode.dll" $dll -Force
    $hashes=(Get-Content "$root/reports/versions.json" -Raw|ConvertFrom-Json).bundles
    if ((Get-FileHash $dll).Hash -cne $hashes.diagnostic.host -or (Get-FileHash "$target/out/extension.js").Hash -cne $hashes.downloaded.bundle) { throw 'Unexpected test files' }
    Copy-Item "$PSScriptRoot/LocalSession.ps1" $probe
    Copy-Item "$PSScriptRoot/probe.js" $probe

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
    $deadline = [datetime]::UtcNow.AddMinutes(17)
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
    # Only record the known error classifications from this disposable user's Pro Tools output.
    $reports = @(foreach($f in Get-ChildItem -LiteralPath "$user/logs" -Recurse -File -Filter '*.log' -ErrorAction SilentlyContinue){
        if($f.Name -notlike '*PowerShell Pro Tools*'){continue}
        $content = Get-Content -LiteralPath $f.FullName -Raw
        if(!$content){continue}
        foreach($part in [regex]::Split($content,'(?m)^\[(?=\d+:\d+:\d+[.]\d+\])')){
            if($part -notmatch '^(\d+:\d+:\d+[.]\d+)\] Editor command failed\.'){continue}
            $when=$Matches[1]
            $kind = switch -Regex ($part) {
                'GetEditorCommandTimeout' {'expired-on-arrival';break}
                'Editor command expired[\s\S]*Scheduler' {'expired-on-dispatch';break}
                'Editor command expired' {'expired';break}
                're-entered or its ownership' {'ownership';break}
                'No pushed PowerShell session' {'no-push';break}
                'active PowerShell session is not' {'different';break}
                'could not enter the selected' {'enter';break}
                'PowerShell Editor Services cannot identify' {'frame';break}
                'ObjectDisposedException' {'disposed';break}
                'InvalidOperationException' {'invalid';break}
                'Finish editing' {'draft';break}
                'cancel' {'cancelled';break}
                'Return to the local' {'remote';break}
                'debugging' {'debug';break}
                'TimeoutException' {'timeout';break}
                default {'unknown'}
            }
            [ordered]@{time=$when;kind=$kind}
        }
    })
    ConvertTo-Json -InputObject $reports -Depth 4 -Compress | Tee-Object "$root/reports/$name-errors.json"
    if (!(Test-Path $report)) { throw "Probe did not activate. Editor exit $($editor.ExitCode)" }
    $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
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
    if ('failure' -in $events.event) { throw "Probe failed: $(($events | Where-Object event -eq failure).reason)" }
    if (!(($events | Where-Object event -eq done))) { throw 'Missing completion' }
    $exitLog=@(Import-Csv "$root/reports/exits.csv" -Header stage,expires,at)
    if ($exitLog.Count -ne 15 -or ($exitLog.stage -join ',') -ne ((@('receive','dispatch','popped') * 5) -join ',')) { throw 'Missing explicit exit records' }
    if (@($events|Where-Object {$_.event -eq 'explicit' -and $_.ok}).Count -ne 5) {throw 'Unconfirmed explicit exits'}
    foreach($i in 0..4){
        $a,$b,$c=$exitLog[($i*3)..($i*3+2)]
        $budget=[long]$a.expires-[long]$a.at
        $cutoff=[long]$b.expires-[long]$a.at
        if($budget -ne @(9999,10000,10001,10002,10050)[$i] -or $cutoff -ne @(9999,10000,10000,10000,10000)[$i] -or $c.expires -ne $b.expires -or [long]$b.at -ge [long]$b.expires) {throw 'Unexpected editor cutoff'}
        Write-Host "Controlled receipt $budget ms, editor cutoff $cutoff ms"
    }
    $observations = @($events | Where-Object event -eq result)
    if ($observations.Count -ne 5 -or ($observations | Where-Object {!$_.connected -or !$_.matched -or !$_.noReplay})) { throw 'Missing or unsafe route' }
    $completed = $events | Where-Object event -eq done
    if ($completed.declined -ne 15 -or $completed.delivered -ne 14 -or !$completed.noReplay) { throw 'Incomplete stress coverage' }
}
foreach ($case in 'long') {
    try { Invoke-TerminalCase exact ([bool]::Parse($env:KEEP)) -Scenario $case }
    catch {
        $errorsSeen.Add("$case - $($_.Exception.Message)")
        Write-Warning $errorsSeen[-1]
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ', ') }
