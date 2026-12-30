param([switch]$Control)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ((git rev-parse HEAD) -eq $env:BASE_SHA) { $Control = $true }
$chain = if ($Control) { @() } else { @('axios','follow-redirects','json-rpc2','websocket-driver','websocket-extensions','faye-websocket','http-parser-js','jsonparse','es5class','better-curry','object-assign') }
npm ls --all --json | Out-Null
$tree = npm ls --omit=dev --all --json | Out-String
$lock = Get-Content -LiteralPath package-lock.json -Raw
foreach ($dep in $chain) {
    if ($tree.Contains('"' + $dep + '"') -or $lock.Contains($dep)) { throw "Found $dep after the clean build" }
}
Write-Host 'Checked fresh production tree and regenerated lockfile.'
$vsix = @(Get-ChildItem -LiteralPath kit -Filter '*.vsix' -File)
if ($vsix.Count -ne 1) { throw "Expected one VSIX, found $($vsix.Count)" }
$zip = [IO.Compression.ZipFile]::OpenRead($vsix[0].FullName)
try {
    $entries = $zip.Entries.FullName
    if ($entries -match '(^|/)node_modules/|(^|/)package-lock\.json$') {
        throw 'Unexpected dependency content in the VSIX'
    }
    if (!$Control -and ($entries -match 'axios|follow-redirects|json-rpc2|websocket-driver')) { throw 'Removed dependency in candidate VSIX' }
    foreach ($entry in 'extension/package.json','extension/out/extension.js','extension/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll','extension/Modules/PowerShellProTools/PowerShellToolsPro.Cmdlets.dll','extension/Modules/PowerShellProTools/FormDesigner/WinFormDesigner.exe') {
        if ($entries -notcontains $entry) { throw "Missing $entry in the VSIX" }
    }
    $reader = [IO.StreamReader]::new($zip.GetEntry('extension/package.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $reader.Dispose() }
    if ($manifest.main -notin './out/extension.js','out/extension.js') { throw 'Unexpected extension entry point' }
    $declared = Get-Content package.json -Raw | ConvertFrom-Json -AsHashtable
    $expectedEntries = if ($Control) { 125 } else { 109 }
    if ($entries.Count -ne $expectedEntries -or ($entries -match '^extension/(src/test/|out/test/|\.vscode/)')) { throw 'Unexpected VSIX contents' }
    if (Compare-Object @($declared.scripts.Keys) @($manifest.scripts.Keys) -CaseSensitive) { throw 'Different packaged scripts' }
    foreach ($scriptName in $declared.scripts.Keys) {
        if ($declared.scripts[$scriptName] -cne $manifest.scripts[$scriptName]) { throw "Unexpected script $scriptName" }
    }
    foreach ($section in 'dependencies','devDependencies','engines') {
        $expected = @($declared[$section].Keys | ForEach-Object { "$_=$($declared[$section][$_])" })
        $actual = @($manifest[$section].Keys | ForEach-Object { "$_=$($manifest[$section][$_])" })
        if (Compare-Object $expected $actual -CaseSensitive) { throw "VSIX $section differs from the built manifest" }
    }
    foreach ($dep in $chain) {
        if ($manifest.dependencies.Contains($dep)) { throw "Unexpected $dep in packaged manifest" }
    }
    $stream = $zip.GetEntry('extension/Modules/PowerShellProTools/FormDesigner/WinFormDesigner.exe').Open()
    try { $designerHash = (Get-FileHash -InputStream $stream).Hash } finally { $stream.Dispose() }
    $binary = '../../WinFormDesigner/bin/x64/Release/WinFormDesigner.exe'
    if (!(Test-Path -LiteralPath $binary)) { $binary = '../../WinFormDesigner/bin/Release/WinFormDesigner.exe' }
    if ((Get-FileHash $binary).Hash -ne $designerHash) { throw 'Designer hash mismatch' }
    Write-Host "Packaged $binary SHA256 $designerHash"
    if (!$Control -and ($entries -match 'YamlDotNet')) { throw 'Unexpected YAML assembly' }
    $stream = $zip.GetEntry('extension/out/extension.js').Open()
    try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } finally { $stream.Dispose() }
    if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Packaged bundle mismatch' }
    $bundle = Join-Path $env:RUNNER_TEMP 'packaged-html-extension.js'
    [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry('extension/out/extension.js'), $bundle)
    if ($hash -cne (Get-FileHash -LiteralPath $bundle).Hash) { throw 'Extracted bundle differs from VSIX' }
    Write-Host "Validated $($vsix[0].Name) with $($entries.Count) entries. Packaged JS SHA256 $hash"
} finally { $zip.Dispose() }
node --check out/extension.js
npm run bundle -- --metafile=out/inputs.json
if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Inspected bundle differs from the packaged one' }
if (!$Control -and (Select-String -Path out/inputs.json -SimpleMatch -Pattern $chain -Quiet)) { throw 'Unexpected bundle input or external import' }
Write-Host 'Packaged bundle matches the inspected esbuild output.'
if (!$env:NODE12) { throw 'Missing Node 12 runtime' }
$mode = if ($Control) { 'packaged-upstream' } else { 'packaged-candidate' }
$reference = Join-Path $env:RUNNER_TEMP 'ppt-html-vsix.json'
$priorBundle = $env:TEST_BUNDLE
try {
    $env:TEST_BUNDLE = $bundle
    foreach ($runtime in 'node',$env:NODE12) {
        & $runtime "$PSScriptRoot/test-html.cjs"
        & $runtime "$PSScriptRoot/test-html-edge.js" $mode $reference
    }
} finally { $env:TEST_BUNDLE = $priorBundle }
