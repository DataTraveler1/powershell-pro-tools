$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$evidence = (New-Item -ItemType Directory npm-checks).FullName
$old = 'cb184179371ea9d60dafd63c28871a69f32aae9a'
$first = '1cd053909ba83496befa6dc6ccb92854c3fe9b5d'
$last = '0cb52a941cdd66cfe58353541fd55c7c5aad80db'
if ((git rev-parse HEAD~3) -cne $old -or (git rev-parse HEAD~2) -cne $first -or (git rev-parse HEAD~1) -cne $last) { throw 'Unexpected parents' }
node --version
npm --version
& $env:NODE12 --version
$stages = [ordered]@{ original = $old; a1 = $first; a5 = $last }
$report = [ordered]@{}
$unused = @('extract-zip','node-fetch','moment','uuid')
$pruned = @('debug','ms')
$selector = @('cheerio','css-select','nth-check','css-what','lodash')
$removed = @('axios','follow-redirects','json-rpc2','websocket-driver')
foreach ($stage in $stages.Keys) {
    $revision = $stages[$stage]
    $root = Join-Path $env:RUNNER_TEMP "npm-product-$stage"
    git worktree add --detach --quiet $root $revision
    Push-Location "$root/vscode/powershellprotools"
    try {
        Write-Host "Checking $stage at $revision"
        $p = Get-Content package.json -Raw | ConvertFrom-Json -AsHashtable
        $l = (Get-Content package-lock.json -Raw | ConvertFrom-Json -AsHashtable).packages
        if ($stage -eq 'original') {
            $original = $l
            $scripts = $p.scripts | ConvertTo-Json
        } elseif (($p.scripts | ConvertTo-Json) -cne $scripts) { throw 'The PR 225 commands changed' }
        foreach ($k in $l.Keys) {
            if (!$k) { continue }
            if (!$original.Contains($k) -or $l[$k].version -cne $original[$k].version -or $l[$k].integrity -cne $original[$k].integrity) { throw "Unrelated change to $k" }
        }
        if ($stage -eq 'a1') { $removed += $unused + $pruned }
        if ($stage -eq 'a5') {
            $removed += $selector
            if ($p.dependencies.parse5 -cne '3.0.3') { throw 'Wrong parser pin' }
        } elseif ($p.dependencies.cheerio -cne '1.0.0-rc.2' -or $l['node_modules/lodash'].version -cne '4.18.1') { throw 'Lost the PR 202 graph too early' }
        npm ci --no-audit --no-fund
        npm ls --all --json > "$evidence/$stage-tree.json"
        npm ls --all --omit=dev --json > "$evidence/$stage-production.json"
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
        }
        npm test
        $extension = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ($extension -cne (Get-FileHash out/extension.js).Hash) { throw 'Bundle hash changed after npm test' }
        node --check out/extension.js
        $inputs = (Get-Content out/inputs.json -Raw | ConvertFrom-Json -AsHashtable).inputs.Keys
        $inputs | Sort-Object | Set-Content "$evidence/$stage-inputs.txt"
        foreach ($name in $removed) {
            $pattern = '(^|/)node_modules/' + [regex]::Escape($name) + '($|/)'
            if (($l.Keys -match $pattern) -or (Test-Path "node_modules/$name") -or $p.dependencies.Contains($name) -or ($inputs -match $pattern)) { throw "Unexpected $name" }
        }
        if (!($inputs -match 'node_modules/parse5/') -or ($stage -ne 'a5' -and !($inputs -match 'node_modules/cheerio/'))) { throw 'Parser inputs do not match the configuration' }
        $ts = (Get-FileHash src/generated/vscodeApiMetadata.ts).Hash
        $cs = (Get-FileHash ../../HostInjection/Generated/VSCodeApi.g.cs).Hash
        if ($stage -ne 'original') {
            if ($ts -cne $report.original.ts -or $cs -cne $report.original.cs) { throw 'Generated API changed' }
            if ($stage -eq 'a1' -and ($extension -cne $report.original.bundle -or (Compare-Object @($inputs) $report.original.inputs))) { throw 'Bundle changed with unused package removal' }
        }
        $report[$stage] = [ordered]@{ commit=$revision; bundle=$extension; bytes=(Get-Item out/extension.js).Length; ts=$ts; cs=$cs; inputs=@($inputs); entries=$l.Count }
        Write-Host "$stage inputs $($inputs.Count) bytes $($report[$stage].bytes) graph $($l.Count) SHA256 $extension"
        foreach ($runtime in 'node',$env:NODE12) {
            & $runtime out/test/index.js
            & $runtime -e "require('./out/test/index.js').run().catch(e => {console.error(e); process.exitCode = 1;})"
            & $runtime "$PSScriptRoot/test-html.cjs"
            & $runtime "$PSScriptRoot/test-html-edge.js" locked "$evidence/reference.json"
        }
        if ((Get-FileHash "$evidence/reference.json").Hash -ne '7e237ecb10dec24cb2465c06c58b786c9caf6697185334aed12f95e115069a60') { throw 'HTML comparison differs from the 38-PR baseline' }
        npm install --package-lock-only --ignore-scripts --no-audit --no-fund
        git diff --exit-code -- package.json package-lock.json src/test
    } finally { Pop-Location }
}
$report | ConvertTo-Json -Depth 8 | Set-Content "$evidence/results.json"
