$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location $env:TEST_ROOT
$fixture = 'src/test/lintProbe.ts'
if (Test-Path $fixture) { throw 'Unexpected source collision' }
Set-Content $fixture 'export const lintProbe = 1'
$issues = npm.cmd --silent run lint -- --format json | ConvertFrom-Json
$diagnostics = @($issues | Where-Object { $_.name -match 'lintProbe.ts$' -and $_.ruleName -eq 'semicolon' })
if ($diagnostics.Count -ne 1) { throw 'New source was not linted' }
Write-Host "npm run lint reported $($diagnostics[0].failure) on the test fixture"
$path = 'src/utilities/versioning.ts'
$source = Get-Content $path -Raw
$broken = $source.Replace('x[i] < y[i]', 'x[i] > y[i]')
if ($source -ceq $broken) { throw 'Fixture did not modify the comparator' }
Set-Content $path $broken -NoNewline
$PSNativeCommandUseErrorActionPreference = $false
$result = npm.cmd test 2>&1 | Out-String
$code = $LASTEXITCODE
if ($code -ne 1 -or $result -notmatch 'AssertionError' -or $result -notmatch '1\.9\.0 vs 1\.10\.0') {
    Write-Host $result
    throw 'Expected npm test to reject the reversed comparator'
}
Write-Host "npm test detected the reversed version comparison with exit code $code"
$PSNativeCommandUseErrorActionPreference = $true
git diff --exit-code HEAD -- package.json package-lock.json
