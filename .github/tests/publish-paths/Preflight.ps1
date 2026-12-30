$ErrorActionPreference = 'Stop'
# Reproduce the lookup failures in the original workflow with the actual build outputs.
$old = (git show "${env:BASE}:.github/workflows/publish.yml") -join "`n"
foreach ($path in 'FormDesigner.Host\version.txt','WinFormDesigner\bin\x64\Release\*.exe','WinFormDesigner\bin\x64\Release\WinFormDesigner.$Version.exe') {
    if (!$old.Contains($path) -or (Test-Path -Path $path.Replace('$Version', '2026.2.1'))) { throw "Check original path $path" }
    Write-Host "Original lookup matched zero files: $path"
}
$version = (Get-Content WinFormDesigner/version.txt -Raw).Trim()
$designer = 'WinFormDesigner/bin/Release/WinFormDesigner.exe'
$hash = (Get-FileHash -LiteralPath $designer).Hash
if ($version -cne '2026.2.1') { throw "Check version $version" }
if (@(Get-ChildItem -Path 'bin/Release/PowerShellTools.*.vsix' -File).Count -ne 2) { throw 'Check Visual Studio output' }
if (!(Get-ChildItem -LiteralPath 'IronmanPowerShellHost/bin/Release' -File -Recurse)) { throw 'Check host output' }
Rename-Item -LiteralPath .\PowerShellToolsPro.Cmdlets\out -NewName PowerShellProTools
$module = 'PowerShellToolsPro.Cmdlets/PowerShellProTools'
if (!(Test-Path -LiteralPath "$module/PowerShellProTools.psd1") -or (Get-FileHash -LiteralPath "$module/FormDesigner/WinFormDesigner.exe").Hash -cne $hash) {
    throw 'Check the renamed module directory'
}
$extension = (Resolve-Path -LiteralPath 'vscode/powershellprotools').Path
$package = Get-Content "$extension/package.json" -Raw | ConvertFrom-Json
$vsix = "$extension/kit/powershellprotools-$($package.version).vsix"
$archive = [IO.Compression.ZipFile]::OpenRead($vsix)
try {
    $entry = $archive.GetEntry('extension/Modules/PowerShellProTools/FormDesigner/WinFormDesigner.exe')
    $stream = $entry.Open()
    try {
        if ((Get-FileHash -InputStream $stream).Hash -cne $hash) { throw 'Designer mismatch in VSIX' }
    } finally { $stream.Dispose() }
} finally { $archive.Dispose() }
Write-Host "Confirmed host, two Visual Studio packages, renamed module, and VS Code/OVSX path $vsix"
Write-Host "WinFormDesigner $version matches the renamed module and VSIX. SHA256 $hash"
"EXPECTED_VERSION=$version" >> $env:GITHUB_ENV
"DESIGNER_HASH=$hash" >> $env:GITHUB_ENV
# Decoys expose wildcard selection in the source and artifact steps.
Copy-Item -LiteralPath 'WinFormDesigner/version.txt' -Destination 'WinFormDesigner/bin/Release/WinFormDesigner.other.exe'
Copy-Item -LiteralPath 'WinFormDesigner/version.txt' -Destination 'WinFormDesigner.other.zip'
