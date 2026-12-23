param([ValidateSet('baseline','locked','fresh')]$Stage)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Write-Host "Checking $env:BATCH ($Stage)"
node --version
npm --version
npm ls --all
npm ls --omit=dev --all
node "$PSScriptRoot/check-graph.cjs" $Stage
node "$PSScriptRoot/test-html.cjs"
if ($env:NODE12) { & $env:NODE12 "$PSScriptRoot/test-html.cjs" }
node "$PSScriptRoot/test-pipe.cjs"
Write-Host "Declared ESLint? $(Test-Path node_modules/eslint/package.json). Test entry after compilation? $(Test-Path out/test/runTest.js)"
if ($env:BATCH -match 'A6') { node "$PSScriptRoot/test-watch.cjs" }
