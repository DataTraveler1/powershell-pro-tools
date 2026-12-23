$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$vsix = @(Get-ChildItem -LiteralPath kit -Filter '*.vsix' -File)
if ($vsix.Count -ne 1) { throw "Expected one VSIX, found $($vsix.Count)" }
$zip = [IO.Compression.ZipFile]::OpenRead($vsix[0].FullName)
try {
    $entries = $zip.Entries.FullName
    if ($entries -match '(^|/)node_modules/|(^|/)package-lock\.json$') { throw 'Unexpected dependency content in the VSIX' }
    foreach ($entry in 'extension/package.json','extension/out/extension.js','extension/Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll','extension/Modules/PowerShellProTools/PowerShellToolsPro.Cmdlets.dll','extension/Modules/PowerShellProTools/FormDesigner/WinFormDesigner.exe') {
        if ($entries -notcontains $entry) { throw "Missing $entry in the VSIX" }
    }
    $reader = [IO.StreamReader]::new($zip.GetEntry('extension/package.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable } finally { $reader.Dispose() }
    if ($manifest.main -notin './out/extension.js','out/extension.js') { throw 'Unexpected extension entry point' }
    $source = Get-Content package.json -Raw | ConvertFrom-Json -AsHashtable
    if (($source.dependencies | ConvertTo-Json -Compress) -cne ($manifest.dependencies | ConvertTo-Json -Compress)) { throw 'Packaged dependency mismatch' }
    $stream = $zip.GetEntry('extension/out/extension.js').Open()
    try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } finally { $stream.Dispose() }
    if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Packaged bundle mismatch' }
    Write-Host "Validated $($vsix[0].Name) with $($entries.Count) entries. Packaged JS SHA256 $hash"
} finally { $zip.Dispose() }
node --check out/extension.js
npm run bundle -- --metafile=out/inputs.json
if ($hash -ne (Get-FileHash -LiteralPath out/extension.js).Hash) { throw 'Inspected bundle differs from the packaged one' }
& "$PSScriptRoot/Test-Extension.ps1" -Stage fresh
