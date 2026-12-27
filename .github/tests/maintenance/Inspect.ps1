$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:PACKAGE_ROOT/vscode/powershellprotools"
$withoutFramesetFix = $env:TREE -in 'upstream','standalone'
& "$PSScriptRoot/../build31/Test-Vsix.ps1" -Control:$withoutFramesetFix
node "$PSScriptRoot/../build31/test-pipe.cjs"

$vsix = Get-ChildItem -LiteralPath kit -Filter '*.vsix' -File
$zip = [IO.Compression.ZipFile]::OpenRead($vsix.FullName)
try {
    $paths = $zip.Entries.FullName | Sort-Object -CaseSensitive
    if ($paths -match '^extension/(src/test/|out/test/|\.vscode/)') { throw 'Unexpected development files' }
    $expected = if ($withoutFramesetFix) { 125 } else { 109 }
    if ($paths.Count -ne $expected) { throw "Unexpected entry count $($paths.Count)" }
    $reader = [IO.StreamReader]::new($zip.GetEntry('extension/package.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $reader.Dispose() }
    $original = Get-Content -Raw package.json | ConvertFrom-Json -AsHashtable
    foreach ($key in 'compile','pretest','test','lint','bundle-tests') {
        if ($manifest.scripts[$key] -cne $original.scripts[$key]) { throw "Unexpected packaged script $key" }
    }
    $manifest.Remove('scripts')
    $clean = $manifest | ConvertTo-Json -Depth 100 -Compress
    $manifestHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($clean)))
} finally { $zip.Dispose() }

$report = [ordered]@{
    Tree = $env:TREE
    Source = $env:PRODUCT
    Workflow = $env:GITHUB_SHA
    Bundle = (Get-FileHash out/extension.js).Hash
    Html = (Get-FileHash "$env:RUNNER_TEMP/ppt-html-vsix.json").Hash
    ManifestWithoutScripts = $manifestHash
    GeneratedCS = (Get-FileHash ../../HostInjection/Generated/VSCodeApi.g.cs).Hash
    GeneratedTS = (Get-FileHash src/generated/vscodeApiMetadata.ts).Hash
    Paths = $paths
}
$directory = New-Item -Type Directory -Path "$env:RUNNER_TEMP/inventory"
$report | ConvertTo-Json -Depth 4 | Set-Content -Encoding utf8 -LiteralPath "$directory/$env:TREE.json"
