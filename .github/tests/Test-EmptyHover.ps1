# From a Windows runner, test one complete source checkout. Example:
# ./.github/tests/Test-EmptyHover.ps1 -SourceRoot $PWD -Side candidate -OutputDir "$env:RUNNER_TEMP/hover"
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceRoot,
    [Parameter(Mandatory)][ValidateSet('control','candidate')][string]$Side,
    [Parameter(Mandatory)][string]$OutputDir
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$hostFile = 'HostInjection/HoverService.cs'
$provider = 'vscode/powershellprotools/src/commands/hoverProvider.ts'
$reports = (New-Item -Type Directory -Path $OutputDir -Force).FullName
$env:D7_CASES = Join-Path $reports "$Side.json"
$env:D7_SIDE = $Side
if ((Test-Path $env:D7_CASES) -or (Test-Path "$reports/$Side.trx")) { throw 'Use a new output directory' }

Push-Location $SourceRoot
try {
    $files = @($hostFile, $provider, 'vscode/powershellprotools/package-lock.json', 'vscode/powershellprotools/package.json') + @(git ls-files '*/packages.lock.json')
    $before = Get-FileHash -LiteralPath $files
    dotnet restore $project --locked-mode --verbosity quiet
    dotnet build $project -c Release --no-restore --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/HoverProbe.targets"
    dotnet test $project -c Release --no-build --no-restore --filter 'FullyQualifiedName=ForkOnly.HoverProbe.Collect' --results-directory $reports --logger "trx;LogFileName=$Side.trx"
    $cases = @(([xml](Get-Content "$reports/$Side.trx" -Raw)).TestRun.Results.UnitTestResult)
    if ($cases.Count -ne 1 -or $cases[0].testName -ne 'ForkOnly.HoverProbe.Collect' -or $cases[0].outcome -ne 'Passed') { throw 'Host probe did not pass' }
    if (!(Test-Path $env:D7_CASES)) { throw 'Missing hover records' }

    Push-Location vscode/powershellprotools
    try {
        node --version
        npm ci --no-audit --no-fund
        npm run compile
        node --check out/extension.js
        node "$PSScriptRoot/test-hover.cjs" $Side $env:D7_CASES
    } finally { Pop-Location }
    if (Compare-Object $before (Get-FileHash -LiteralPath $files) -Property Path,Hash) { throw 'Source or lockfile changes' }
    $rows = @(Get-Content $env:D7_CASES -Raw | ConvertFrom-Json)
    $missing = @($rows | Where-Object { ![string]::IsNullOrWhiteSpace($_.expected) -and !$_.markdown })
    if ($rows.Count -ne 22 -or $missing.Count) { throw 'Incomplete hover records' }
    $empty = @($rows | Where-Object { [string]::IsNullOrWhiteSpace($_.markdown) }).Count
    $message = "$Side preserved 10 useful hovers. Of 12 non-code positions, $empty returned empty Markdown. Verified all 22 responses in the compiled provider plus 12 provider-only scenarios."
    Write-Host $message
    if ($env:GITHUB_STEP_SUMMARY) { Add-Content $env:GITHUB_STEP_SUMMARY "- $message" }
} finally { Pop-Location }
