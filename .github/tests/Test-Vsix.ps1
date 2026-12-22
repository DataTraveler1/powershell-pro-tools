$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$chain = 'json-rpc2','faye-websocket','websocket-driver','websocket-extensions'
$tree = npm ls --omit=dev --all --json | Out-String
$lock = Get-Content -LiteralPath package-lock.json -Raw
foreach ($dep in $chain) {
    if ($tree.Contains('"' + $dep + '"') -or $lock.Contains($dep)) { throw "Found $dep after the clean build" }
}
Write-Host 'Fresh lockfile and installed production tree exclude the entire WebSocket dependency chain.'
$vsix = @(Get-ChildItem -LiteralPath kit -Filter '*.vsix' -File)
if ($vsix.Count -ne 1) { throw "Expected one VSIX, found $($vsix.Count)" }
$zip = [IO.Compression.ZipFile]::OpenRead($vsix[0].FullName)
try {
    $entries = $zip.Entries.FullName
    if ($entries -match '(^|/)node_modules/|(^|/)package-lock\.json$|json-rpc2|faye-websocket|websocket-driver|websocket-extensions') {
        throw 'Unexpected dependency content in the VSIX'
    }
    foreach ($entry in 'extension/package.json','extension/out/extension.js','extension/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll','extension/Modules/PowerShellProTools/PowerShellToolsPro.Cmdlets.dll','extension/Modules/PowerShellProTools/FormDesigner/WinFormDesigner.exe') {
        if ($entries -notcontains $entry) { throw "Missing $entry in the VSIX" }
    }
    $reader = [IO.StreamReader]::new($zip.GetEntry('extension/package.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $reader.Dispose() }
    if ($manifest.main -notin './out/extension.js','out/extension.js') { throw 'Unexpected extension entry point' }
    foreach ($dep in $chain) {
        if ($manifest.dependencies.Contains($dep)) { throw "Unexpected $dep in packaged manifest" }
    }
    $stream = $zip.GetEntry('extension/out/extension.js').Open()
    try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } finally { $stream.Dispose() }
    if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Packaged bundle mismatch' }
    Write-Host "Validated $($vsix[0].Name) with $($entries.Count) entries. Packaged JS SHA256 $hash"
} finally { $zip.Dispose() }
node --check out/extension.js
npm run bundle -- --metafile=out/inputs.json
if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Inspected bundle differs from the packaged one' }
if (Select-String -Path out/inputs.json -SimpleMatch -Pattern $chain -Quiet) { throw 'Unexpected bundle input or external import' }
Write-Host 'Packaged bundle matches the inspected esbuild output. No WebSocket chain in its inputs or imports.'
