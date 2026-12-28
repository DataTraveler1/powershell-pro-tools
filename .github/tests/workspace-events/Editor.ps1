$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools') { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
# Reuse the pinned editor, Microsoft extension and guarded build from the lifecycle experiment.
git worktree add --quiet --detach "$root/harness" $env:HARNESS
Push-Location "$root/harness"
try {
    if ((git rev-parse HEAD) -cne $env:HARNESS) { throw 'Unexpected harness' }
    & ./.github/tests/terminal/Prepare.ps1
} finally { Pop-Location }
git worktree add --quiet --detach "$root/client" $env:CLIENT
git worktree add --quiet --detach "$root/server" $env:SERVER
git diff --exit-code $env:PRODUCT $env:CLIENT -- . ':!vscode/powershellprotools/src'
git diff --exit-code $env:PRODUCT $env:SERVER -- . ':!HostInjection'
Push-Location "$root/client/vscode/powershellprotools"
try {
    npm ci --no-audit --no-fund
    npm run compile
    git diff --exit-code HEAD -- package*.json src
} finally { Pop-Location }
Push-Location "$root/server"
try {
    dotnet restore HostInjection/PowerShellProTools.Common.csproj --locked-mode --verbosity quiet
    dotnet build HostInjection/PowerShellProTools.Common.csproj --no-restore -c Release -o "$root/newhost" --verbosity quiet
    git diff --exit-code HEAD -- '*/packages.lock.json'
} finally { Pop-Location }
function Test-Editor([string]$Case) {
    $profile = "$root/check-$Case"
    $user = "$profile/user"
    $ext = "$profile/ext"
    $probe = "$ext/fixture.workspace-probe-0.0.1"
    $ppt = "$ext/ironmansoftware.powershellprotools-2026.2.1"
    $project = "$profile/project.code-workspace"
    $report = "$root/reports/$Case.jsonl"
    $null = New-Item -Type Directory "$user/User",$probe,"$profile/left","$profile/right"
    @{
        'update.mode'='none'; 'extensions.autoUpdate'=$false; 'extensions.autoCheckUpdates'=$false
        'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
        'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
        # Select a startup root in this two-folder fixture without a workspace picker.
        'powershell.startAutomatically'=$true; 'powershell.cwd'='left'
        'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
        'terminal.integrated.enablePersistentSessions'=$false
        'poshProTools.statusBar.performanceVisibility'=$false
    } | ConvertTo-Json | Set-Content "$user/User/settings.json"
    @{folders=@(@{path='left'},@{path='right'})} | ConvertTo-Json -Depth 5 | Set-Content $project
    'function Get-Left {}' | Set-Content "$profile/left/First item.ps1"
    'function Get-Right {}' | Set-Content "$profile/right/Second.psm1"
    Copy-Item "$root/microsoft/extension" "$ext/ms-vscode.powershell-$env:PSEXT" -Recurse
    Copy-Item "$root/guarded" $ppt -Recurse
    $client = $server = $env:PRODUCT
    if ($Case -ne 'guarded') {
        Copy-Item "$root/client/vscode/powershellprotools/out/extension.js" "$ppt/out/extension.js" -Force
        $client = $env:CLIENT
    }
    if ($Case -eq 'paired') {
        Copy-Item "$root/newhost/*" "$ppt/Modules/PowerShellProTools.VSCode" -Recurse -Force
        $server = $env:SERVER
    }
    # Expose only the existing service object to the runner's companion extension.
    $bundle = "$ppt/out/extension.js"
    $source = [IO.File]::ReadAllText($bundle)
    $anchor = 'await finishActivation(context);'
    if ([regex]::Matches($source,[regex]::Escape($anchor)).Count -ne 1) { throw 'Unexpected activation bundle' }
    [IO.File]::WriteAllText($bundle,$source.Replace($anchor,"$anchor return service;"))
    Copy-Item "$PSScriptRoot/editor.js" $probe
    @{
        name='workspace-probe'; publisher='fixture'; version='0.0.1'; main='./editor.js'
        engines=@{vscode='^1.95.0'}; activationEvents=@('onStartupFinished')
    } | ConvertTo-Json | Set-Content "$probe/package.json"
    @{ mode=$Case; report=$report; client=$client; server=$server; harness=$env:HARNESS; validation=$env:GITHUB_SHA
        bundle=(Get-FileHash $bundle).Hash } | ConvertTo-Json | Set-Content "$probe/config.json"
    $arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
                   '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$ext",$project)
    $editor = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
    if (!$editor.WaitForExit(110000)) {
        $editor.Kill($true)
        if (Test-Path $report) { Get-Content $report | Write-Host }
        Get-ChildItem "$user/logs" -Filter exthost.log -Recurse | Select-String -Pattern 'workspace-probe|Activating extension .+ failed' | Select-Object -Last 10 | ForEach-Object { Write-Host $_.Line }
        throw 'Editor timeout'
    }
    if (!(Test-Path $report)) { throw 'Editor probe missing' }
    Get-Content $report | Write-Host
    $events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
    if ('failure' -in $events.event -or 'done' -notin $events.event) { throw "Probe failed: $Case" }
}
$failures = @()
foreach ($case in 'guarded','legacy','paired') {
    try { Test-Editor $case }
    catch { $failures += "$case $_"; Write-Warning "$case $_" }
}
if ($failures.Count) { throw ($failures -join ' / ') }
