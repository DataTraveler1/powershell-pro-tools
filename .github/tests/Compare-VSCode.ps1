$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = '73d0c4afcf90e1678c5dee981d6c74e97bb274f1'
$control = Join-Path $env:RUNNER_TEMP 'ppt-upstream'
$ext = 'vscode/powershellprotools'
$chain = 'axios','follow-redirects','json-rpc2','websocket-driver','websocket-extensions','faye-websocket','http-parser-js','jsonparse','es5class','better-curry','object-assign'
$removed = $chain
git worktree add --detach $control $base
$before = Get-Content "$control/$ext/package-lock.json" -Raw | ConvertFrom-Json -AsHashtable
$after = Get-Content "$ext/package-lock.json" -Raw | ConvertFrom-Json -AsHashtable
if ($before.packages['node_modules/axios'].version -ne '0.21.4') { throw 'Unexpected upstream version' }
foreach ($name in $removed) {
    if (!$before.packages.Contains("node_modules/$name")) { throw "Missing baseline dependency $name" }
    $before.packages.Remove("node_modules/$name")
}
$before.packages[''].dependencies.Remove('axios')
$before.packages[''].dependencies.Remove('json-rpc2')
$oldManifest = Get-Content "$control/$ext/package.json" -Raw | ConvertFrom-Json -AsHashtable
$newManifest = Get-Content "$ext/package.json" -Raw | ConvertFrom-Json -AsHashtable
$oldManifest.dependencies.Remove('axios')
$oldManifest.dependencies.Remove('json-rpc2')
if (($oldManifest | ConvertTo-Json -Depth 100 -Compress) -cne ($newManifest | ConvertTo-Json -Depth 100 -Compress)) {
    throw 'Unexpected changes to the extension manifest'
}
if (($before | ConvertTo-Json -Depth 80 -Compress) -cne ($after | ConvertTo-Json -Depth 80 -Compress)) {
    throw 'Other lockfile changes detected'
}
Write-Host "Verified $($removed.Count) removals and two root declarations. $($after.packages.Count - 1) package entries retained."

node --version
npm --version
$digests = @{}
foreach ($name in 'upstream','patched') {
    $repo = if ($name -eq 'upstream') { $control } else { $env:GITHUB_WORKSPACE }
    Push-Location "$repo/$ext"
    try {
        npm ci --no-audit --no-fund
        npm ls --all --json | Out-Null
        $tree = npm ls --omit=dev --all --json | Out-String
        foreach ($dep in $chain) {
            $found = $tree.Contains('"' + $dep + '"')
            if ($found -ne ($name -eq 'upstream')) { throw "Unexpected presence of $dep in $name" }
        }
        Write-Host "Verified $name production tree. Removed packages present = $($name -eq 'upstream')"
        npm run compile
        node --check out/extension.js
        if ($name -eq 'upstream') {
            $PSNativeCommandUseErrorActionPreference = $false
            npm run lint
            Write-Host "Upstream lint exit code $LASTEXITCODE"
            npm --ignore-scripts test
            Write-Host "Upstream test entry point exit code $LASTEXITCODE"
            $PSNativeCommandUseErrorActionPreference = $true
        }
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
