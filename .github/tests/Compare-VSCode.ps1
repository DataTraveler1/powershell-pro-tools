$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = '73d0c4afcf90e1678c5dee981d6c74e97bb274f1'
$control = Join-Path $env:RUNNER_TEMP 'ppt-upstream'
$ext = 'vscode/powershellprotools'
$chain = 'json-rpc2','faye-websocket','websocket-driver','websocket-extensions'
$removed = $chain + @('better-curry','es5class','http-parser-js','jsonparse','object-assign')
git worktree add --detach $control $base
$before = Get-Content "$control/$ext/package-lock.json" -Raw | ConvertFrom-Json -AsHashtable
$after = Get-Content "$ext/package-lock.json" -Raw | ConvertFrom-Json -AsHashtable
if ($before.packages['node_modules/websocket-driver'].version -ne '0.7.5') { throw 'Unexpected upstream version' }
foreach ($name in $removed) {
    if (!$before.packages.Contains("node_modules/$name")) { throw "Missing baseline dependency $name" }
    $before.packages.Remove("node_modules/$name")
}
$before.packages[''].dependencies.Remove('json-rpc2')
if (($before | ConvertTo-Json -Depth 80 -Compress) -cne ($after | ConvertTo-Json -Depth 80 -Compress)) {
    throw 'Other lockfile changes detected'
}
Write-Host "Only the nine unused entries and the root declaration were removed. $($after.packages.Count - 1) package entries retained."

node --version
npm --version
$digests = @{}
foreach ($name in 'upstream','patched') {
    $repo = if ($name -eq 'upstream') { $control } else { $env:GITHUB_WORKSPACE }
    Push-Location "$repo/$ext"
    try {
        npm ci --no-audit --no-fund
        $tree = npm ls --omit=dev --all --json | Out-String
        foreach ($dep in $chain) {
            $found = $tree.Contains('"' + $dep + '"')
            if ($found -ne ($name -eq 'upstream')) { throw "Unexpected presence of $dep in $name" }
        }
        Write-Host "Verified $name production tree. websocket-driver present = $($name -eq 'upstream')"
        npm run compile
        node --check out/extension.js
        $original = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ((Get-FileHash out/extension.js).Hash -ne $original) { throw 'Metafile changed the bundle' }
        if (Select-String -Path out/inputs.json -SimpleMatch -Pattern $removed -Quiet) {
            throw "Unexpected dependency in $name bundle inputs or imports"
        }
        git diff --exit-code -- package.json package-lock.json
        foreach ($file in 'out/extension.js','src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs') {
            $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash
            Write-Host "$name $file SHA256 $hash"
            if ($name -eq 'upstream') { $digests[$file] = $hash }
            elseif ($hash -ne $digests[$file]) { throw "Changed generated output $file" }
        }
    } finally { Pop-Location }
}
Write-Host 'Both locked builds passed. The extension bundle and both generated API files are byte-identical.'
