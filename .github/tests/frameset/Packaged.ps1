$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:PACKAGE_ROOT/vscode/powershellprotools"
& "$PSScriptRoot/Test-Vsix.ps1" -Control:($env:PAIR -eq 'upstream')
$vsix = Get-ChildItem -LiteralPath kit -Filter '*.vsix' -File
$zip = [IO.Compression.ZipFile]::OpenRead($vsix.FullName)
try {
    $env:TEST_BUNDLE = "$env:RUNNER_TEMP/packaged-extension.js"
    $entry = $zip.GetEntry('extension/out/extension.js')
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $env:TEST_BUNDLE)
    if ((Get-FileHash $env:TEST_BUNDLE).Hash -cne (Get-FileHash out/extension.js).Hash) { throw 'Unexpected bundle' }
} finally { $zip.Dispose() }
foreach ($runtime in 'node',$env:NODE12) {
    & $runtime "$PSScriptRoot/test-html.cjs"
    & $runtime "$PSScriptRoot/test-html-edge.js" packaged "$env:RUNNER_TEMP/ordinary.json"
}
git diff --exit-code HEAD -- src/commands/convertToUdElement.ts package.json
Write-Host "Verified actual VSIX command for $env:PAIR"
