$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$evidence = (New-Item -ItemType Directory npm-checks).FullName
$old = '0cb52a941cdd66cfe58353541fd55c7c5aad80db'
$updated = 'b844883171da2e0225d3504d5c265346a244bf33'
$final = '20d6e74035ac3228f7bc5e0f19f80aa9bc4a209e'
if ((git rev-parse HEAD~3) -cne $old -or (git rev-parse HEAD~2) -cne $updated -or (git rev-parse HEAD~1) -cne $final) { throw 'Check product commits' }
node --version
npm --version
& $env:NODE12 --version
$stages = [ordered]@{ a5 = $old; patch = $updated; final = $final; freshBefore = $old; freshAfter = $final }
$report = [ordered]@{}
foreach ($stage in $stages.Keys) {
    $revision = $stages[$stage]
    $fresh = $stage.StartsWith('fresh')
    $root = Join-Path $env:RUNNER_TEMP "diff-product-$stage"
    git worktree add --detach --quiet $root $revision
    $folder = Join-Path $root 'vscode/powershellprotools'
    if ($fresh) {
        $scratch = (New-Item -ItemType Directory "$env:RUNNER_TEMP/$stage/vscode/powershellprotools" -Force).FullName
        Get-ChildItem -LiteralPath $folder -Force | Where-Object { $_.Name -ne 'package-lock.json' } | Copy-Item -Destination $scratch -Recurse
        $folder = $scratch
        if ((Test-Path "$folder/package-lock.json") -or (Test-Path "$folder/node_modules")) { throw 'Expected a new workspace' }
    }
    Push-Location $folder
    try {
        Write-Host "Checking $stage at $revision"
        $p = (Get-FileHash package.json).Hash
        if ($stage -eq 'a5') { $manifest = $p }
        if ($p -cne $manifest) { throw 'Unexpected manifest difference' }
        if ($fresh) {
            npm install --no-audit --no-fund
        } else {
            npm ci --no-audit --no-fund
        }
        $pin = (Get-FileHash package-lock.json).Hash
        $lock = (Get-Content package-lock.json -Raw | ConvertFrom-Json -AsHashtable).packages
        $current = $lock['node_modules/diff']
        $installed = Get-Content node_modules/diff/package.json -Raw | ConvertFrom-Json
        if ($installed.version -cne $current.version -or !$current.dev -or $lock['node_modules/tslint'].dependencies.diff -cne '^4.0.1') { throw 'Unexpected installed version or parent' }
        if ($stage -eq 'a5') {
            if ($current.version -ne '4.0.2') { throw 'Unexpected old version' }
        } elseif ($current.version -ne '4.0.4') { throw "Unexpected candidate version $($current.version)" }
        Copy-Item package-lock.json "$evidence/$stage-lock.json"
        npm ls --all --json > "$evidence/$stage-tree.json"
        npm ls --omit=dev --all --json > "$evidence/$stage-production.json"
        foreach ($kind in 'all','production') {
            $opts = @('audit','--json')
            if ($kind -eq 'production') { $opts += '--omit=dev' }
            $path = "$evidence/$stage-audit-$kind.json"
            $PSNativeCommandUseErrorActionPreference = $false
            try {
                npm @opts > $path
                $auditExit = $LASTEXITCODE
            } finally {
                $PSNativeCommandUseErrorActionPreference = $true
            }
            $audit = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
            if ($auditExit -notin 0,1 -or $audit.error -or $null -eq $audit.metadata.vulnerabilities.total) { throw "No usable audit for $stage $kind" }
            Write-Host "$stage $kind audit $($audit.metadata.vulnerabilities | ConvertTo-Json -Compress) affected $($audit.vulnerabilities.Keys -join ',')"
            if ($stage -ne 'a5' -and $audit.vulnerabilities.Contains('diff')) { throw 'The development advisory remains' }
        }
        npm test
        $extension = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ($extension -cne (Get-FileHash out/extension.js).Hash) { throw 'Bundle hash changed after npm test' }
        node --check out/extension.js
        $inputs = @((Get-Content out/inputs.json -Raw | ConvertFrom-Json -AsHashtable).inputs.Keys)
        if ($inputs -match 'node_modules/(diff|tslint|cheerio|extract-zip|nth-check|css-what)/') { throw 'Unexpected bundle input' }
        $ts = (Get-FileHash src/generated/vscodeApiMetadata.ts).Hash
        $cs = (Get-FileHash ../../HostInjection/Generated/VSCodeApi.g.cs).Hash
        if ($stage -ne 'a5' -and ($ts -cne $report.a5.ts -or $cs -cne $report.a5.cs)) { throw 'Generated API changed' }
        $comparison = if ($fresh) { $report.freshBefore } else { $report.a5 }
        if ($comparison -and ($extension -cne $comparison.bundle -or (Compare-Object $inputs $comparison.inputs))) { throw "Bundle drift in $stage" }
        $report[$stage] = [ordered]@{ commit=$revision; bundle=$extension; bytes=(Get-Item out/extension.js).Length; ts=$ts; cs=$cs; inputs=$inputs; lock=$pin; entries=$lock.Count; diff=$installed.version }
        Write-Host "$stage diff $($installed.version) inputs $($inputs.Count) bytes $($report[$stage].bytes) lock entries $($lock.Count) SHA256 $extension"
        foreach ($runtime in 'node',$env:NODE12) {
            & $runtime out/test/index.js
            & $runtime -e "require('./out/test/index.js').run().catch(e => {console.error(e); process.exitCode = 1;})"
            & $runtime "$PSScriptRoot/test-html.cjs"
            & $runtime "$PSScriptRoot/test-html-edge.js" locked "$evidence/reference.json"
        }
        if ((Get-FileHash "$evidence/reference.json").Hash -ne '7e237ecb10dec24cb2465c06c58b786c9caf6697185334aed12f95e115069a60') { throw 'HTML output drift' }
        npm install --package-lock-only --ignore-scripts --no-audit --no-fund
        if ($p -cne (Get-FileHash package.json).Hash -or $pin -cne (Get-FileHash package-lock.json).Hash) { throw 'Lock verification changed files' }
        if (!$fresh) { git diff --exit-code -- package.json package-lock.json src/test }
    } finally { Pop-Location }
}
$report | ConvertTo-Json -Depth 8 | Set-Content "$evidence/results.json"
