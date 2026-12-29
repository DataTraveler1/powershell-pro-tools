$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Fork Windows jobs only' }
git merge-base --is-ancestor $env:CONTROL HEAD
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
$package = @(Get-ChildItem "$root/shipped-input/*.vsix" -File)
if ($package.Count -ne 1) {throw 'Missing downloaded VSIX'}
if ((Get-FileHash $package[0].FullName).Hash -cne 'AF0B2257E4D3E0B1E18B43A777BD80E17B9DF10E5D9DB2222D5C9E43B5689A9F') {throw 'Unexpected package digest'}
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,"$root/unpacked")
$dir = "$root/unpacked/extension"
$record.bundles.downloaded = @{ sha=$env:PRODUCT; vsix=(Get-FileHash $package[0].FullName).Hash
    bundle=(Get-FileHash "$dir/out/extension.js").Hash
    host=(Get-FileHash "$dir/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash }
$source="$root/candidate"
git worktree add --quiet --detach $source $env:PRODUCT
Push-Location $source
try {
    $file=Resolve-Path 'HostInjection/VSCodeHelpers.cs'
    $code=[IO.File]::ReadAllText($file)
    $find='var task = (Task)_enqueue.Invoke(_internalHost, new object[] { "PowerShell Pro Tools", null, run, token });'
    $next=@'
object priority = null;
                if (operation == "Exit" && expectedSession.HasValue)
                {
                    priority = Activator.CreateInstance(_executionOptions.GetType());
                    var property = priority.GetType().GetProperty("Priority");
                    property.SetValue(priority, Enum.Parse(property.PropertyType, "Next"));
                }
                var task = (Task)_enqueue.Invoke(_internalHost, new object[] { "PowerShell Pro Tools", priority, run, token });
'@
    if(!$code.Contains($find)){throw 'Unexpected queue implementation'}
    [IO.File]::WriteAllText($file,$code.Replace($find,$next))
    dotnet restore HostInjection/PowerShellProTools.Common.csproj --locked-mode --verbosity quiet
    dotnet build HostInjection/PowerShellProTools.Common.csproj --no-restore -c Release -o "$root/next" --verbosity quiet
    $record.bundles.next=@{sha=$env:PRODUCT;host=(Get-FileHash "$root/next/PowerShellProTools.VSCode.dll").Hash}
} finally {Pop-Location}
$record | ConvertTo-Json -Depth 6 | Tee-Object -FilePath "$root/reports/versions.json"
