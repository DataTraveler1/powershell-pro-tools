$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location $env:TEST_ROOT
if (!(Test-Path out/test/index.js) -or !(Test-Path out/test/index.js.map)) { throw 'Missing test bundle' }
npm install -g @vscode/vsce --no-audit --no-fund
vsce --version
$file = Join-Path $env:RUNNER_TEMP 'unit-check.vsix'
vsce package --out $file
$zip = [IO.Compression.ZipFile]::OpenRead($file)
try {
    $unexpected = @($zip.Entries.FullName | Where-Object { $_ -match '^extension/(src/|\.vscode/|out/(?!extension\.js$))' })
    if ($unexpected.Count) { throw "Unexpected files $unexpected" }
    $extension = $zip.GetEntry('extension/out/extension.js')
    $stream = $extension.Open()
    try { $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
    finally { $stream.Dispose() }
    if ($hash -cne $env:BUNDLE_HASH) { throw 'Packaged extension changed' }
    Write-Host "Unsigned VSIX with $($zip.Entries.Count) entries excludes test sources, bundles and maps. Production SHA256 $hash"
} finally {
    $zip.Dispose()
}
git diff --exit-code HEAD -- package.json package-lock.json
