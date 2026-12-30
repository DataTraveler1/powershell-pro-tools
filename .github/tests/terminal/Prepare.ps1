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
if ((Get-FileHash $package[0].FullName).Hash -cne '9D8213FD738D4DF61669833B7DEB6388400A018836589400E791C33D6149B733') {throw 'Unexpected package digest'}
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,"$root/unpacked")
$dir = "$root/unpacked/extension"
$record.bundles.downloaded = @{ sha=$env:PRODUCT; vsix=(Get-FileHash $package[0].FullName).Hash
    bundle=(Get-FileHash "$dir/out/extension.js").Hash
    host=(Get-FileHash "$dir/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll").Hash }
$diagnostics="$root/diagnostics"
git worktree add --quiet --detach $diagnostics $env:PRODUCT
Push-Location $diagnostics
try {
    $file=Join-Path $diagnostics 'HostInjection/PoshToolsServer.Session.cs'
    $code=[IO.File]::ReadAllText($file)
    $from='var remaining = GetEditorCommandTimeout(expires, now);'
    $to='var remaining = GetEditorCommandTimeout(expires, now);'
    if ([regex]::Matches($code,[regex]::Escape($from)).Count -ne 1) {throw 'Unexpected host check'}
    # Correlate ordered explicit Exit calls with host receipt, dispatch and completion.
    # This is a runner-only observer. Do not record arguments, output or console text.
    $guard='operation == "Exit" && !expectedSession.HasValue'
    $append='System.IO.File.AppendAllText(System.IO.Path.Combine(System.Environment.GetEnvironmentVariable("RUNNER_TEMP"),"reports","exits.csv"), '
    $audit='if ('+$guard+') '+$append+'"receive," + expires + "," + now + System.Environment.NewLine);'
    # Diagnostic build only. Supply known budgets immediately before the real decision.
    # Leave clock APIs, calculator, timer, scheduler and ownership checks unchanged.
    $anchor='internal static int GetEditorCommandTimeout(long expires, long now)'
    if ([regex]::Matches($code,[regex]::Escape($anchor)).Count -ne 1) {throw 'Unexpected helper'}
    $code=$code.Replace($anchor,'private int _fixtureExitIndex;'+[Environment]::NewLine+'        '+$anchor)
    $audit='if ('+$guard+') { expires = now + new int[] {9999,10000,10001,10002,10050}[_fixtureExitIndex++]; } '+$audit
    [IO.File]::WriteAllText($file,$code.Replace($from,$audit+[Environment]::NewLine+'            '+$to))
    $file=Join-Path $diagnostics 'HostInjection/VSCodeHelpers.cs'
    $code=[IO.File]::ReadAllText($file)
    $enter='if (operation == "Exit")'
    $exit='host.PopRunspace();'
    foreach ($anchor in $enter,$exit) {
        if ([regex]::Matches($code,[regex]::Escape($anchor)).Count -ne 1) {throw 'Unexpected scheduler'}
    }
    $tail='+ expires + "," + System.DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + System.Environment.NewLine);'
    $dispatch='if ('+$guard+') '+$append+'"dispatch," '+$tail
    $popped='if ('+$guard+') '+$append+'"popped," '+$tail
    $code=$code.Replace($enter,$dispatch+[Environment]::NewLine+'                    '+$enter)
    $code=$code.Replace($exit,$exit+[Environment]::NewLine+'                        '+$popped)
    [IO.File]::WriteAllText($file,$code)
    dotnet restore HostInjection/PowerShellProTools.Common.csproj --locked-mode --verbosity quiet
    dotnet build HostInjection/PowerShellProTools.Common.csproj --no-restore -c Release -o "$root/diagnostic-host" -p:SignAssembly=false --verbosity quiet
    $record.bundles.diagnostic=@{sha=$env:PRODUCT;host=(Get-FileHash "$root/diagnostic-host/PowerShellProTools.VSCode.dll").Hash}
    git diff --exit-code HEAD -- '*/packages.lock.json'
} finally { Pop-Location }
if ($record.bundles.downloaded.bundle -cne '144648B6CC67E4CFEEF784E6B04D14E4EFB8A3C9EAE8124B5F33F49E9B6F3E3C' -or $record.bundles.downloaded.host -cne 'A6A3DFAB5F53F2365CEF6AF3E5085C68160007158E4A2E6C98498100D8E750F4') {throw 'Unexpected candidate code'}
$record | ConvertTo-Json -Depth 6 | Tee-Object -FilePath "$root/reports/versions.json"
