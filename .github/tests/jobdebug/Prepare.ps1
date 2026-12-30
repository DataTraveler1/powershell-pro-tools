$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
git merge-base --is-ancestor $env:CONTROL HEAD
git diff --exit-code $env:PRODUCT HEAD -- . ':!.github/tests/jobdebug/' ':!.github/workflows/job-debug.yml'
if ((git log -1 --format=%H HEAD -- . ':!.github/') -cne $env:PRODUCT) { throw 'Unexpected product' }
$root = $env:RUNNER_TEMP
$null = New-Item -ItemType Directory "$root/reports"
$ProgressPreference = 'SilentlyContinue'
$versions = @{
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
$editor = Invoke-RestMethod "https://update.code.visualstudio.com/api/versions/$env:EDITOR/win32-x64-archive/stable"
if ($editor.name -ne $env:EDITOR -or $editor.url -notlike 'https://vscode.download.prss.microsoft.com/*') { throw 'Unexpected editor source' }
Invoke-WebRequest $editor.url -OutFile "$root/editor.zip" -MaximumRetryCount 2
if ((Get-FileHash "$root/editor.zip").Hash -ne $editor.sha256hash) { throw 'Unexpected editor zip' }
[IO.Compression.ZipFile]::ExtractToDirectory("$root/editor.zip","$root/editor")
$record = [ordered]@{
    validation=$env:GITHUB_SHA; editor=$editor.name; editorHash=$editor.sha256hash
    extension=$ms.version; extensionHash=$hash; engine=$ms.engines.vscode
    image=$env:ImageVersion; bundles=@{}
}
$package = @(Get-ChildItem "$root/shipped-input/*.vsix" -File)
if ($package.Count -ne 1) {throw 'Missing downloaded VSIX'}
if ((Get-FileHash $package[0].FullName).Hash -cne '3815F46661B0D919B3154969C24E6781CE7C923003052504AE107C227F0CF6B3') {throw 'Unexpected package digest'}
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,"$root/unpacked")
$dir = "$root/unpacked/extension"
$record.bundles.prior = @{ sha=$env:CONTROL; vsix=(Get-FileHash $package[0].FullName).Hash
    bundle=(Get-FileHash "$dir/out/extension.js").Hash
    host=(Get-FileHash "$dir/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash }
if ($record.bundles.prior.bundle -cne '5342A7EE7D204CB8E23B1C08EBC8A2CC0B2F12CCDAA4A902C221F4CAD03AC8EC' -or $record.bundles.prior.host -cne 'BECABC01A1892145E477AACC9606FDC6745923D413001A468039FB08A4CC99A6') {throw 'Unexpected comparison code'}
$package = @(Get-ChildItem "$root/corrected-input/*.vsix" -File)
if ($package.Count -ne 1) {throw 'Missing downloaded VSIX'}
if ((Get-FileHash $package[0].FullName).Hash -cne 'CE4B2AEB5CC79BE47252F90BFB8A8F547B33609384AA6DE77666C7D0D9CC199B') {throw 'Unexpected package digest'}
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,"$root/corrected")
$dir = "$root/corrected/extension"
$record.bundles.corrected = @{ sha=$env:PRODUCT; vsix=(Get-FileHash $package[0].FullName).Hash
    bundle=(Get-FileHash "$dir/out/extension.js").Hash
    host=(Get-FileHash "$dir/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash }
if ($record.bundles.corrected.bundle -cne '5342A7EE7D204CB8E23B1C08EBC8A2CC0B2F12CCDAA4A902C221F4CAD03AC8EC' -or $record.bundles.corrected.host -cne 'E3FA3D61D60D59EC63468ACB79F3EB6CD7531AF132C04E2F7D19AE2F88FB915B') {throw 'Unexpected corrected code'}
$record.requestedPowerShell=$env:ENGINE
if ($env:ENGINE -eq '7.7.1') {
    $zip = Join-Path $root 'PowerShell-7.7.1-win-x64.zip'
    Invoke-WebRequest 'https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip' -OutFile $zip -MaximumRetryCount 2
    $record.engineHash=(Get-FileHash $zip).Hash
    if ($record.engineHash -ne '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48') {throw 'Unexpected PowerShell archive'}
    [IO.Compression.ZipFile]::ExtractToDirectory($zip,"$root/pwsh771")
} elseif ($env:ENGINE -ne '7.6.11') { throw 'Unexpected engine' }
$record | ConvertTo-Json -Depth 6 | Tee-Object -FilePath "$root/reports/versions.json"
