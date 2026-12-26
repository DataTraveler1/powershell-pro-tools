# Test the bytes extracted from the finished extension in the same testhost as the source probes.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$reports = (New-Item -Type Directory -Path "$env:RUNNER_TEMP/packaged-hover").FullName
$extension = "$PWD/vscode/powershellprotools"
$packages = @(Get-ChildItem -Path "$extension/kit/*.vsix" -File)
if ($packages.Count -ne 1) { throw 'Expected one packaged VS Code extension' }
$root = "$env:RUNNER_TEMP/hover-product"
$targets = (Resolve-Path "$PSScriptRoot/../member/MemberProbes.targets").Path
$env:D4_SIDE = if ($env:BUILD_KIND -eq 'upstream') { 'control' } else { 'candidate' }
$env:SDK = if ($env:D4_SIDE -eq 'control') { '7.2.2' } else { '7.2.3' }
$revision = if ($env:D4_SIDE -eq 'control') { $env:BASE_SHA } else { $env:PRODUCT_SHA }
if ((git rev-parse HEAD) -cne $revision) { throw 'Unexpected packaging checkout' }
git worktree add --detach $root $revision
Push-Location $root
try {
    $project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
    dotnet restore $project --locked-mode --verbosity quiet
    dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$targets"
    $output = "$root/PowerShellProTools.Host.Tests/bin/Release/net6.0"
    $dll = "$output/PowerShellProTools.VSCode.dll"
    $relative = 'Modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll'
    if (!(Test-Path -LiteralPath $dll)) { throw "Missing expected host assembly in $output" }
    $package = [IO.Compression.ZipFile]::OpenRead($packages[0].FullName)
    try {
        $entry = $package.GetEntry("extension/$relative")
        if (!$entry) { throw 'Missing hover host in VSIX' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dll, $true)
    } finally { $package.Dispose() }
    $env:PACKAGED_HOVER_SHA = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash
    if ($env:PACKAGED_HOVER_SHA -cne (Get-FileHash -LiteralPath "$extension/$relative" -Algorithm SHA256).Hash) {
        throw 'Packaged and staged hover assemblies differ'
    }
    Write-Host "Extracted hover host from $($packages[0].Name) SHA256 $env:PACKAGED_HOVER_SHA"
    $env:D4_DLL = (Resolve-Path "$env:WINDIR/Microsoft.NET/assembly/GAC_MSIL/Microsoft.IIS.PowerShell.Provider/v4.0_10.0.0.0__31bf3856ad364e35/Microsoft.IIS.PowerShell.Provider.dll").Path
    $env:D4_REPORT = "$reports/member.json"
    $env:PSModuleAnalysisCachePath = "$root/hover.cache"
    $env:PSModulePath = "$output/runtimes/win/lib/net6.0/Modules"
    dotnet test $project -c Release --no-build --no-restore --filter 'FullyQualifiedName=ForkOnly.MemberHoverProbe.Check' --logger 'trx;LogFileName=member.trx' --results-directory $reports --verbosity minimal
    $record = Get-Content -Raw $env:D4_REPORT | ConvertFrom-Json
    $errors = @($record.cases | Where-Object error).Count
    if ($record.cases.Count -ne 18 -or $record.assemblyHash -cne $env:PACKAGED_HOVER_SHA) { throw 'Test did not cover the packaged DLL' }
    $summary = "$env:BUILD_KIND VSIX host ran 18 checks with $errors exceptions. After IIS, Math.Abs returned $($record.shortAfter)"
    Write-Host $summary
    $summary >> $env:GITHUB_STEP_SUMMARY
} finally { Pop-Location }
