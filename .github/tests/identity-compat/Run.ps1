$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
$root = $env:RUNNER_TEMP
$user = "$root/profile"
$extensions = "$root/extensions"
$probe = "$extensions/fixture.ppt-probe-0.0.1"
$project = "$root/project"
$report = "$probe/checks.jsonl"
$null = New-Item -Type Directory -Path "$user/User",$probe,$project
$ProgressPreference = 'SilentlyContinue'
$versions = @{
    '2024.4.0' = @{ size=21910859; hash='9d01954fe417877871200e7a9df0392610d795b9164c286dd0556b6759cc2c57' }
    '2025.0.0' = @{ size=21763021; hash='a82d5f7524ad38cfac348b6a448ae9cb80541c4fbd5c0548a2e6d4a5ee4f3690' }
    '2025.4.0' = @{ size=20672771; hash='458eef45b6110e3d9867d23943b843ca4a9d0d96d1672db5ad156bc178f6b283' }
    '2026.1.2' = @{ size=20830854; hash='63109b41e76fc9df07b8a3ed75b4e0d35251e3c0c8100ef7d93efe16d753bd4b'; suffix='-preview' }
}
$v = $versions[$env:PSEXT]
if (!$v) { throw 'Unrecognized extension' }
$release = "https://github.com/PowerShell/vscode-powershell/releases/download/v$env:PSEXT$($v.suffix)/powershell-$env:PSEXT.vsix"
Invoke-WebRequest $release -OutFile "$root/microsoft.vsix" -MaximumRetryCount 2
$hash = (Get-FileHash "$root/microsoft.vsix").Hash
if ((Get-Item "$root/microsoft.vsix").Length -ne $v.size -or ($v.hash -and $hash -ne $v.hash)) { throw 'Unexpected VSIX' }
[IO.Compression.ZipFile]::ExtractToDirectory("$root/microsoft.vsix","$root/microsoft")
$ms = Get-Content "$root/microsoft/extension/package.json" -Raw | ConvertFrom-Json
if ($ms.version -ne $env:PSEXT -or "$($ms.publisher).$($ms.name)" -ne 'ms-vscode.powershell') { throw 'Unexpected extension identity' }
"Microsoft PowerShell $env:PSEXT $hash, minimum $($ms.engines.vscode)"
Copy-Item "$root/microsoft/extension" "$extensions/ms-vscode.powershell-$env:PSEXT" -Recurse
$editor = Invoke-RestMethod "https://update.code.visualstudio.com/api/versions/$env:EDITOR/win32-x64-archive/stable"
if ($editor.name -ne $env:EDITOR -or $editor.url -notlike 'https://vscode.download.prss.microsoft.com/*') { throw 'Unexpected editor source' }
Invoke-WebRequest $editor.url -OutFile "$root/editor.zip" -MaximumRetryCount 2
if ((Get-FileHash "$root/editor.zip").Hash -ne $editor.sha256hash) { throw 'Unexpected editor zip' }
[IO.Compression.ZipFile]::ExtractToDirectory("$root/editor.zip","$root/editor")
"VS Code $env:EDITOR $($editor.sha256hash)"
@{
    'update.mode'='none'; 'extensions.autoUpdate'='off'; 'extensions.autoCheckUpdates'=$false
    'telemetry.telemetryLevel'='off'; 'workbench.startupEditor'='none'; 'window.confirmBeforeClose'='never'
    'powershell.enableProfileLoading'=$false; 'powershell.promptToUpdatePowerShell'=$false
    'powershell.startAutomatically'=$true
    'terminal.integrated.confirmOnExit'='never'; 'terminal.integrated.confirmOnKill'='never'
    'terminal.integrated.enablePersistentSessions'=$true
} | ConvertTo-Json | Set-Content "$user/User/settings.json"
Copy-Item "$PSScriptRoot/busy.js","$PSScriptRoot/adapter.js","$root/probes/*.js" $probe
@{
    name='ppt-probe'; publisher='fixture'; version='0.0.1'; main='./busy.js'
    engines=@{vscode='^1.94.0'}; activationEvents=@('onStartupFinished')
} | ConvertTo-Json | Set-Content "$probe/package.json"
foreach ($module in 'PowerShellProTools','PowerShellProTools.VSCode') {
    $null = New-Item -ItemType Directory -Path "$probe/Modules/$module"
    '@{}' | Set-Content "$probe/Modules/$module/$module.psd1"
}
@'
[IO.File]::WriteAllText((Join-Path $env:RUNNER_TEMP 'busy.id'), [string]$PID); Start-Sleep -Seconds 8; [IO.File]::WriteAllText((Join-Path $env:RUNNER_TEMP 'idle.id'), [string]$PID)
'@ | Set-Content "$project/busy.ps1"
$arguments = @('--new-window','--disable-gpu','--disable-workspace-trust','--skip-welcome','--skip-release-notes',
               '--disable-updates','--disable-telemetry',"--user-data-dir=$user","--extensions-dir=$extensions",$project)
$process = Start-Process "$root/editor/Code.exe" -ArgumentList $arguments -PassThru -WindowStyle Hidden
if (!$process.WaitForExit(130000)) {
    $process.Kill($true)
    if (Test-Path $report) {Get-Content $report}
    throw 'Disposable editor timed out'
}
Get-Content $report
$events = @(Get-Content $report | ForEach-Object { $_ | ConvertFrom-Json })
if ($events.event -contains 'failure' -or $events.event -notcontains 'done') {throw 'Dispatch probe failed'}
