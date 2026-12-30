$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
git merge-base --is-ancestor $env:CONTROL HEAD
git diff --exit-code $env:CONTROL $env:PRODUCT -- vscode/powershellprotools
git diff --exit-code $env:PRODUCT HEAD -- . ':!.github/'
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
function Read-Package([string]$Name,[string]$Path,[string]$Hash,[string]$Revision) {
    $package=@(Get-ChildItem "$root/$Path/*.vsix" -File)
    if($package.Count -ne 1 -or (Get-FileHash $package[0].FullName).Hash -cne $Hash) {throw "Unexpected $Name package"}
    [IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,"$root/$Name")
    $dir="$root/$Name/extension"
    return @{sha=$Revision;vsix=$Hash;bundle=(Get-FileHash "$dir/out/extension.js").Hash
        host=(Get-FileHash "$dir/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash}
}
$record.bundles.control=Read-Package control shipped-input '951C4C337723A63442FE8C33CB32C6C698EB80C98686E9E3DFE815A9D050FC61' $env:CONTROL
$record.bundles.downloaded=Read-Package candidate candidate-input $env:CANDIDATE_HASH $env:PRODUCT
if ($record.bundles.control.host -cne 'FB5648C6EEE72D536BD30AEF0881481F16AB025B4386FA5983CED79FFC36DDF4' -or
    $record.bundles.downloaded.host -cne $env:CANDIDATE_HOST -or
    $record.bundles.downloaded.bundle -cne $record.bundles.control.bundle -or
    $record.bundles.downloaded.host -ceq $record.bundles.control.host) {throw 'Expected only the host to differ between builds'}
# Keep the original VSIX intact. Only the separate observer needs a rebuilt bundle.
Push-Location vscode/powershellprotools
try {
    npm ci --no-audit --no-fund
    npm run compile
    if ((Get-FileHash out/extension.js).Hash -cne $record.bundles.downloaded.bundle) {throw 'Unexpected JS bundle'}
    node "$PSScriptRoot/observe.cjs" "$root/observed.js"
    $record.bundles.observed = @{sha=$env:PRODUCT;hash=(Get-FileHash "$root/observed.js").Hash}
    git diff --exit-code HEAD -- package.json package-lock.json
} finally { Pop-Location }
$record | ConvertTo-Json -Depth 6 | Tee-Object -FilePath "$root/reports/versions.json"
