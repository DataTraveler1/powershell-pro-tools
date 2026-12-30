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
    if ($env:ENGINE -cne '7.7.1') {throw 'Expected PowerShell 7.7.1'}
    $settings['powershell.powerShellAdditionalExePaths']=@{ 'Fixture 7.7.1'=(Join-Path $root 'pwsh771\pwsh.exe') }
    $settings['powershell.powerShellDefaultVersion']='Fixture 7.7.1'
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
    $bundle = Join-Path $target 'out/extension.js'
    $original = (Get-FileHash $bundle).Hash
    if ($original -cne '144648B6CC67E4CFEEF784E6B04D14E4EFB8A3C9EAE8124B5F33F49E9B6F3E3C') { throw 'Wrong source bundle' }
    Copy-Item "$PSScriptRoot/Cycle.ps1" $probe
    Copy-Item "$PSScriptRoot/probe.js" $probe

    @{
        name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./probe.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{
        engine=$env:ENGINE; report=$report; enabled=$Enabled; mode=$Mode; version=$env:PSEXT
        scenario=$Scenario; hash=$original
    } | ConvertTo-Json | Set-Content "$probe/case.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds(360)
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
    if ($editor.ExitCode -ne 0 -or @($events | Where-Object event -eq identity).Count -ne 2 -or
        @($events | Where-Object event -eq native).Count -ne 2 -or
        @($events | Where-Object event -eq outcome).Count -ne 3 -or
        @($events | Where-Object event -eq done).Count -ne 1) { throw 'Incomplete observation' }

    # Preserve counts only. The observed state of the jobs is decisive, not logger coverage.
    $trace = @(foreach ($file in Get-ChildItem -LiteralPath "$user/logs" -Recurse -File -Filter '*.log') {
        if ($file.Name -notlike '*PowerShell Pro Tools*') {continue}
        $log = Get-Content -LiteralPath $file.FullName -Raw
        if (!$log) {continue}
        [ordered]@{
            workerStop = [regex]::Matches($log,'Executing command: Stop-Job -Id [0-9]+').Count
            editorRemove = [regex]::Matches($log,'Scheduling command for main runspace: Remove-Job -Id [0-9]+').Count
            noJob = [regex]::Matches($log,'(?im)Error executing PowerShell: [^\n]*(?:cannot find a job|no job|job [^\n]*not found)').Count
            errors = [regex]::Matches($log,'Error executing PowerShell:').Count
        }
    })
    ConvertTo-Json -InputObject $trace -Compress | Tee-Object "$root/reports/$name-log-counts.json"
    Write-Host "Observation complete. Check the $Scenario outcome rows for product behavior."
}
foreach ($case in 'receive','remove','stop') {
    try { Invoke-TerminalCase jobs ([bool]::Parse($env:KEEP)) -Scenario $case }
    catch {
        $errorsSeen.Add("$case - $($_.Exception.Message)")
        Write-Warning $errorsSeen[-1]
    }
}
if ($errorsSeen.Count) { throw ($errorsSeen -join ', ') }
