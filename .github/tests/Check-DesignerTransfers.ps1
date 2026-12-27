param([string]$Wrapper)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$workflow = '.github/workflows/publish.yml'
$upstream = '73d0c4afcf90e1678c5dee981d6c74e97bb274f1'
$combined = '30565e79586b73ea629fe466136026fb6365d416'
$hasPaths = $env:TREE -eq 'combined'
$revision = if ($hasPaths) { $combined } else { $upstream }
$blob = if ($hasPaths) { '94593186e00a2a3da5c1627497bb26f8b684f4ab' } else { '886ad84786582eb083fb9ad584279706d869550a' }
if ((git rev-parse "${revision}:$workflow") -cne $blob) { throw 'Unrecognized publish workflow' }
Write-Host "PowerShell $($PSVersionTable.PSVersion) on $env:ImageVersion, revision $revision"

# Restrict input to the pinned designer block. Replace every remote command AND
# destination before writing any runnable script. Never load a release secret.
$source = (git show "${revision}:$workflow") -join "`n"
$section = ($source -split '    - name: Publish Windows Form Designer\n')[1]
$block = ((($section -split '      run: \|\n')[1] -split '      env:\n')[0] -replace '(?m)^        ', '').Trim()
$transfer = '(?m)^azcopy copy (.+?) "https://imsreleases\.blob\.core\.windows\.net/psscriptpad\?\$\(\$env:SAS\)"$'
if ([regex]::Matches($block, $transfer).Count -ne 5) { throw 'Expected five transfers' }
$local = $block -creplace $transfer, '.\Transfer.cmd copy $1 "local-only?$($env:DUMMY_TOKEN)"'
if ($local -match 'azcopy|https?:|env:SAS|secrets|Publish-Module' -or
    [regex]::Matches($local, '(?m)^\.\\Transfer\.cmd copy ').Count -ne 5) {
    throw 'Unexpected remote command or missing local substitution'
}

# Preserve the exact pwsh prologue and exit-code handling injected by Actions.
$runner = Get-Content -Raw -LiteralPath $Wrapper
$entry = '& ./.github/tests/Check-DesignerTransfers.ps1 -Wrapper $PSCommandPath'
if (!$runner.Contains($entry) -or $runner -notmatch 'ErrorActionPreference' -or $runner -notmatch 'LASTEXITCODE') {
    throw 'Unexpected Actions pwsh wrapper'
}
$script = $runner.Replace($entry, $local)
$files = @('version.txt','WinFormDesigner.exe','WinFormDesigner.2026.2.1.zip','WinFormDesigner.zip','WinFormDesigner.2026.2.1.exe')
$pwsh = (Get-Process -Id $PID).Path
$PSNativeCommandUseErrorActionPreference = $false
foreach ($failure in 0..5) {
    # Supply precisely the paths each revision expects. Upstream's old locations
    # are synthetic so that the independent path defect cannot mask exit handling.
    $root = Join-Path $env:RUNNER_TEMP "designer-case-$failure"
    $bin = if ($hasPaths) { 'WinFormDesigner\bin\Release' } else { 'WinFormDesigner\bin\x64\Release' }
    New-Item -ItemType Directory -Path (Join-Path $root $bin) -Force | Out-Null
    Push-Location $root
    try {
        '2026.2.1' | Set-Content .\WinFormDesigner\version.txt
        if (!$hasPaths) {
            New-Item -ItemType Directory -Path .\FormDesigner.Host | Out-Null
            Copy-Item .\WinFormDesigner\version.txt .\FormDesigner.Host\version.txt
        }
        'fixture only' | Set-Content "$bin\WinFormDesigner.exe"
        $env:GITHUB_OUTPUT = Join-Path $root 'local-output.txt'
        $env:DUMMY_TOKEN = [guid]::NewGuid().ToString('N')
        $env:FAIL_NAME = if ($failure) { $files[$failure - 1] } else { 'none' }
        @'
@echo off
if not "%~1"=="copy" exit /b 91
if not exist "%~2" exit /b 92
if not "%~3"=="local-only?%DUMMY_TOKEN%" exit /b 93
echo %~nx2>>calls.txt
if /i "%~nx2"=="%FAIL_NAME%" (
    echo %~nx2>failed.txt
    exit /b 17
)
exit /b 0
'@ | Set-Content .\Transfer.cmd -Encoding ascii
        $script | Set-Content .\Step.ps1 -Encoding utf8
        $output = (& $pwsh -NoLogo -NoProfile -NonInteractive -File .\Step.ps1 2>&1 | Out-String)
        $exit = $LASTEXITCODE
        if ($output.Contains($env:DUMMY_TOKEN)) { throw 'A dummy destination value appeared in the output' }
        $calls = @(Get-Content .\calls.txt)
        if ($failure -and (Get-Content .\failed.txt) -cne $env:FAIL_NAME) { throw 'Wrong failure injected' }
        if (!$failure -and (Test-Path .\failed.txt)) { throw 'Unexpected failure injected' }
        $expectedExit = if ($failure -eq 5) { 17 } else { 0 }
        if ($exit -ne $expectedExit -or ($calls -join ',') -cne ($files -join ',')) {
            throw "Failure $failure, exit $exit, calls $calls. $output"
        }
        if ($hasPaths -and @(Get-Content $env:GITHUB_OUTPUT).Count -ne 2) { throw 'Missing step outputs' }
        Write-Host "Failure=$failure exit=$exit calls=$($calls.Count) $calls"
    } finally {
        Pop-Location
    }
}
# The final child is expected to fail. Return the result of the assertions.
exit 0
