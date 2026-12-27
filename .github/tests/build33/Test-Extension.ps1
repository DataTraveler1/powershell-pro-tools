param([ValidateSet('baseline','locked','fresh')]$Stage, [switch]$Control)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$upstream = $Control -or $Stage -eq 'baseline' -or ($Stage -eq 'fresh' -and (git rev-parse HEAD) -eq $env:BASE_SHA)
$graphStage = if ($upstream) { 'baseline' } else { $Stage }
Write-Host "Checking $env:BATCH ($Stage, control=$upstream)"
if (!$env:NODE12) { throw 'Missing Node 12 runtime' }
node --version
npm --version
$mode = if ($upstream) { 'original' } else { 'candidate' }
$inputs = (Get-Content -Raw out/inputs.json | ConvertFrom-Json -AsHashtable).inputs
if (!$inputs.Contains('src/treeView/moduleTreeView.ts') -or ($inputs.Keys -match '^src/test/')) { throw 'Unexpected extension inputs' }
if (!$upstream) {
    $before = (Get-FileHash out/extension.js).Hash
    npm test
    if (!(Test-Path out/test/index.js.map) -or $before -cne (Get-FileHash out/extension.js).Hash) { throw 'Unexpected test output or shipping bundle change' }
    & $env:NODE12 out/test/index.js
    foreach ($runtime in 'node',$env:NODE12) {
        & $runtime -e "require('./out/test/index.js').run().catch(e => {console.error(e); process.exitCode = 1;})"
    }
    git diff --exit-code -- package.json src/test
}
& "$PSScriptRoot/../module-cache/Run.ps1" $mode
npm ls --all
npm ls --omit=dev --all
node "$PSScriptRoot/check-graph.cjs" $graphStage
node "$PSScriptRoot/test-html.cjs"
& $env:NODE12 "$PSScriptRoot/test-html.cjs"
node "$PSScriptRoot/test-pipe.cjs"
node "$PSScriptRoot/test-watch.cjs"
