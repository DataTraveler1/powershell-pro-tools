param([ValidateSet('baseline','locked','fresh')]$Stage, [switch]$Control)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$upstream = $Control -or $Stage -eq 'baseline' -or ($Stage -eq 'fresh' -and (git rev-parse HEAD) -eq $env:BASE_SHA)
$graphStage = if ($upstream) { 'baseline' } else { $Stage }
Write-Host "Checking $env:BATCH ($Stage, control=$upstream)"
if (!$env:NODE12) { throw 'Missing Node 12 runtime' }
node --version
npm --version
npm ls --all
npm ls --omit=dev --all
node "$PSScriptRoot/check-graph.cjs" $graphStage
node "$PSScriptRoot/test-html.cjs"
& $env:NODE12 "$PSScriptRoot/test-html.cjs"
node "$PSScriptRoot/test-pipe.cjs"
Write-Host "Declared ESLint? $(Test-Path node_modules/eslint/package.json). Test entry after compilation? $(Test-Path out/test/runTest.js)"
node "$PSScriptRoot/test-watch.cjs"
