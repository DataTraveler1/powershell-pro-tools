$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = $env:BASE_SHA
if (!$base -or !$env:PRODUCT_SHA -or !$env:NODE12) { throw 'Missing source revisions or Node 12 runtime' }
$control = Join-Path $env:RUNNER_TEMP 'ppt-locked-upstream'
$reference = Join-Path $env:RUNNER_TEMP 'ppt-html-locked.json'
$ext = 'vscode/powershellprotools'
git diff --exit-code $env:PRODUCT_SHA HEAD -- vscode
git worktree add --detach $control $base
git diff --stat $base HEAD -- vscode
node --version
npm --version
$digests = @{}
foreach ($name in 'baseline','locked') {
    $repo = if ($name -eq 'baseline') { $control } else { $env:GITHUB_WORKSPACE }
    Push-Location "$repo/$ext"
    try {
        npm ci --no-audit --no-fund
        npm run compile
        node --check out/extension.js
        $original = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ((Get-FileHash out/extension.js).Hash -ne $original) { throw 'Metafile changed the bundle' }
        git diff --exit-code -- package.json package-lock.json
        foreach ($file in 'out/extension.js','src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs') {
            $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $file).Hash
            Write-Host "$name $file bytes $((Get-Item $file).Length) SHA256 $hash"
            if ($name -eq 'baseline') { $digests[$file] = $hash }
            elseif ($hash -ne $digests[$file]) {
                if ($file -ne 'out/extension.js' -or $env:BATCH -notmatch 'A6') { throw "Changed generated output $file" }
                Write-Host "Bundle changed for $env:BATCH, comparing command behavior"
            }
        }
        & "$PSScriptRoot/Test-Extension.ps1" -Stage $name
        $mode = if ($name -eq 'baseline') { 'original' } else { 'candidate' }
        node "$PSScriptRoot/../custom-tree91/test-client.cjs" $mode
        $paths = @((Get-Content -Raw out/inputs.json | ConvertFrom-Json -AsHashtable).inputs.Keys | Sort-Object)
        if ($name -eq 'baseline') {
            $expected = $paths
        } else {
            $removed = @(Compare-Object $expected $paths -CaseSensitive | Where-Object SideIndicator -eq '<=')
            $added = @(Compare-Object $expected $paths -CaseSensitive | Where-Object SideIndicator -eq '=>')
            $dropped = @('node_modules/randombytes/index.js','node_modules/randomstring/index.js','node_modules/randomstring/lib/charset.js','node_modules/randomstring/lib/randomstring.js')
            if (Compare-Object $dropped @($removed.InputObject -match '^node_modules/(randombytes|randomstring)/') -CaseSensitive) { throw 'Unexpected dependency input delta' }
            if ($expected.Count -ne 370 -or $paths.Count -ne 82 -or $added.Count -ne 5 -or (Compare-Object @($added.InputObject) @('src/commands/formOutputs.ts', 'src/commands/sessionPins.ts', 'src/services/powerShellSession.ts', 'src/services/sessionTransport.ts', 'src/services/editorBootstrap.ts') -CaseSensitive) -or !$removed.Count -or ($removed | Where-Object { $_.InputObject -notlike 'node_modules/*' })) {
                Compare-Object $expected $paths -CaseSensitive | Format-Table
                throw 'Expected a strict subset of vendor inputs and every extension input'
            }
            Write-Host "All extension inputs retained. Bundle graph now $($paths.Count) inputs instead of $($expected.Count)."


        }
        node "$PSScriptRoot/test-html-edge.js" $name $reference
        & $env:NODE12 "$PSScriptRoot/test-html-edge.js" $name $reference
    } finally { Pop-Location }
}
Write-Host "Locked comparison for $env:BATCH passed"
