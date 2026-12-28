$ErrorActionPreference='Stop'
$target = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP 'prior output')
$sentinel = Join-Path $target 'unrelated.txt'
Set-Content -LiteralPath $sentinel -Value 'preserve' -NoNewline
$observations = [Collections.Generic.List[string]]::new()
function Import-Module { param($Name, $RequiredVersion, [switch]$PassThru, $ErrorAction) 'fixture' }
function Install-Module { throw 'Unexpected install' }
function dotnet { $global:LASTEXITCODE = $exit }
function Remove-Item { $observations.Add('remove'); throw 'Unexpected cleanup' }
function New-Item { throw 'Unexpected creation' }
$original = (Get-Location).Path
foreach ($exit in 17,0) {
    $caught = ''
    try { & "$env:RUNNER_TEMP/product/PowerShellToolsPro.Cmdlets/build.ps1" -OutputDirectory $target.FullName }
    catch { $caught = $_.Exception.Message }
    $expected = if ($exit) { 'publish failed with exit code 17' } else { 'new or empty directory' }
    if ($caught -notmatch $expected -or $observations.Count -ne 0 -or
        (Get-Content -LiteralPath $sentinel -Raw) -ne 'preserve' -or (Get-Location).Path -ne $original) {
        throw "Unexpected output handling with exit $exit, result $caught"
    }
    Write-Host "Preserved populated output with mocked publish exit $exit"
}
$global:LASTEXITCODE = 0
