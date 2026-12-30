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
    if($Scenario -eq 'packaged'){Copy-Item "$root/unpacked/extension" $target -Recurse}
    Copy-Item "$PSScriptRoot/Cycle.ps1" $probe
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
    $deadline = [datetime]::UtcNow.AddSeconds(540)
    $state=0
    $armed=$null
    $track=@()
    function Write-Reply([string]$File,[hashtable]$Data){
        [IO.File]::WriteAllText("$probe/$File.tmp",($Data|ConvertTo-Json -Compress))
        [IO.File]::Move("$probe/$File.tmp","$probe/$File.json")
    }
    while (!$editor.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 250
        if (Test-Path $report) {
            $items = @(Get-Content $report)
            $items | Select-Object -Skip $lines | ForEach-Object {
                Write-Host $_
                if ($_ -like '*"event":"done"*') {
                    $row=$_|ConvertFrom-Json
                    $track=@(Get-Process -Id $row.pid,$row.ordinary)
                    foreach($t in $track){$null=$t.Handle}
                }
            }
            $lines = $items.Count
        }
        if ($state -lt 2 -and !$armed -and (Test-Path -LiteralPath "$probe/arm-$state.json")) {
            $request=Get-Content "$probe/arm-$state.json" -Raw|ConvertFrom-Json
            $proof=Get-Content "$probe/$($state*10)-prepare.json" -Raw|ConvertFrom-Json
            $armed=Get-Process -Id $request.pid
            $null=$armed.Handle
            if($armed.HasExited -or $armed.ProcessName -ne 'pwsh' -or $armed.Path -ne $request.exe -or
               $armed.StartTime -lt $editor.StartTime -or $request.pid -in $PID,$request.host,$request.ordinary,$editor.Id -or
               $proof.pid -ne $armed.Id -or $proof.id -ne $request.space -or $request.application -ne $editor.Id -or
               $editor.Path -ne (Resolve-Path "$root/editor/Code.exe").Path){throw 'Wrong process identity'}
            $ancestor=$armed.Id
            for($hops=0;$hops -lt 12 -and $ancestor -ne $editor.Id;$hops++) {
                $proc=Get-CimInstance Win32_Process -Filter "ProcessId=$ancestor"
                if(!$proc){throw 'Disconnected process tree'}
                $ancestor=$proc.ParentProcessId
            }
            if($ancestor -ne $editor.Id -or $armed.HasExited){throw 'Outside disposable editor'}
            Write-Reply "armed-$state" @{pid=$armed.Id}
        }
        if ($armed -and (Test-Path -LiteralPath "$probe/stop-$state.json")) {
            $stop=Get-Content "$probe/stop-$state.json" -Raw|ConvertFrom-Json
            if($stop.pid -ne $armed.Id -or $stop.space -ne $request.space -or $armed.HasExited -or $editor.HasExited){throw 'Owner changed'}
            $armed.Kill()
            if(!$armed.WaitForExit(8000) -or $armed.ExitCode -eq 0){throw 'Could not verify process termination'}
            Write-Reply "stopped-$state" @{pid=$armed.Id;code=$armed.ExitCode;utc=[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()}
            $armed.Dispose()
            $armed=$null
            $state++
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
                'Editor command expired' {'expired';break}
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
    if($editor.ExitCode -ne 0 -or $state -ne 2 -or @($events|Where-Object event -eq audit).Count -ne 7 -or
       @($events|Where-Object event -eq sentinel).Count -ne 8 -or @($events|Where-Object event -eq identity).Count -ne 3 -or
       @($events|Where-Object event -eq retired).Count -ne 2 -or $reports.Count -ne 0){throw 'Incomplete or failed observation'}
    if($track.Count -ne 2){throw 'Missing tracked processes'}
    foreach($t in $track){if(!$t.WaitForExit(15000)){throw 'Leaked child process'}}
    @{code=$editor.ExitCode;terminated=$state;retired=$track.Count}|ConvertTo-Json|Set-Content "$root/reports/$name-shutdown.json"
}
foreach ($case in 'baseline','packaged') {
    try { Invoke-TerminalCase exact ([bool]::Parse($env:KEEP)) -Scenario $case }
    catch {
        $errorsSeen.Add("$case - $($_.Exception.Message)")
        Write-Warning $errorsSeen[-1]
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ', ') }
