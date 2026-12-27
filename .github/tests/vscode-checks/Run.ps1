$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location $env:TEST_ROOT
$launch = (Get-Content .vscode/launch.json -Raw | ConvertFrom-Json).configurations | Where-Object name -eq 'Extension Tests'
$task = (Get-Content .vscode/tasks.json -Raw | ConvertFrom-Json).tasks | Where-Object label -eq $launch.preLaunchTask
if ($task.script -ne 'bundle-tests' -or $task.dependsOn -ne 'Watch with Debug Modules') { throw 'Wrong prelaunch command' }
$entry = ($launch.args | Where-Object { $_ -like '--extensionTestsPath=*' }).Replace('--extensionTestsPath=${workspaceFolder}/','')
if ($entry -cne 'out/test/index.js' -or !(Test-Path "$entry.map")) { throw 'Bad test launch path or missing source map' }
$manifest = Get-Content package.json -Raw | ConvertFrom-Json
if ($manifest.scripts.test -cne "node ./$entry") { throw 'Entry points differ' }
npm run $task.script
$env:ENTRY_FILE = "./$entry"
foreach ($runtime in 'node',$env:NODE12) {
    & $runtime --version
    & $runtime --check out/extension.js
    & $runtime --check $entry
    $standalone = & $runtime $entry | Out-String
    $extension = & $runtime -e 'const result = require(process.env.ENTRY_FILE).run(); require("assert")(result instanceof Promise); result.catch(e => { console.error(e); process.exitCode=1 });' | Out-String
    if ($standalone.Trim() -cne 'Passed 6 module version comparisons.' -or $extension -cne $standalone) { throw 'Entry point mismatch' }
    Write-Host "CLI and exported run() reported $($standalone.Trim())"
}
