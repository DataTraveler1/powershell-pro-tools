$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/$env:BUILD_KIND"
$pin = if ($env:BUILD_KIND -eq 'control') { '7.1.4' } else { '7.1.7' }
$test = (Get-Content PowerShellTools.Test/output-path.txt -Raw).Trim()
$dir = Split-Path $test -Parent
$refs = @(Get-Content PowerShellTools.Test/compiler-refs.txt)
Write-Host "Built $test with $($refs.Count) references, SMA $($refs -match 'System.Management.Automation')"
if (!$refs.Count -or ($refs -match 'Microsoft\.PowerShell\.SDK[\\/]7\.1\.')) { throw 'Unexpected references from the SDK' }
if (@($refs -match 'PowerShellStandard\.Library[\\/]5\.1\.0[\\/].*System\.Management\.Automation\.dll$').Count -ne 1) {
    throw 'Expected the PowerShellStandard.Library 5.1.0 compiler reference'
}
$assets = Get-Content PowerShellTools.Test/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
$package = "Microsoft.PowerShell.SDK/$pin"
$target = $assets.targets['.NETFramework,Version=v4.7.2'][$package]
Write-Host "$package net472 groups $($target.Keys)"
if (!$target.contentFiles -or $target.runtime -or $target.compile -or $target.build) { throw 'SDK groups changed' }
$copy = @($target.contentFiles.Keys | Where-Object { $target.contentFiles[$_].copyToOutput })
$present = 0
$match = 0
foreach ($inputPath in $copy) {
    $out = Join-Path $dir $target.contentFiles[$inputPath].outputPath
    $file = Join-Path @($assets.packageFolders.Keys)[0] $assets.libraries[$package].path $inputPath
    if (Test-Path $out) {
        $present++
        if ((Get-FileHash $out).Hash -eq (Get-FileHash $file).Hash) { $match++ }
    }
}
Write-Host "$package content declared $($copy.Count), present $present, byte matches $match"
if ($copy.Count -ne 168 -or $present -ne 168 -or $match -ne 168) { throw 'Expected all 168 SDK content files to match' }
$devenv = .\Build\vswhere.exe -latest -property productPath | Split-Path
$vstest = Join-Path $devenv 'CommonExtensions\Microsoft\TestWindow\vstest.console.exe'
if (!(Test-Path $vstest)) {
    $vstest = (Get-ChildItem "$devenv\CommonExtensions\Microsoft" -Filter vstest.console.exe -Recurse -File | Select-Object -First 1).FullName
}
if (!$vstest) { throw 'No vstest.console.exe found' }
& $vstest $test /ListTests | Tee-Object discovery.log
$names = @(Select-String -Path discovery.log -Pattern 'BreakpointOn')
if ($names.Count -ne 15) { throw "VSTest discovered $($names.Count) matching breakpoint tests, expected 15" }
& $vstest $test /Tests:BreakpointOn '/Logger:trx;LogFileName=legacy.trx' /ResultsDirectory:results
$trx = [xml](Get-Content results/legacy.trx -Raw)
$counters = $trx.TestRun.ResultSummary.Counters
Write-Host "VSTest results $($counters.OuterXml)"
if ($counters.total -ne 15 -or $counters.passed -ne 15) { throw 'Expected all 15 selected VSTest methods to pass' }
powershell.exe -NoProfile -NonInteractive -File "$PSScriptRoot/Run-LegacyTests.ps1" -Path $test -Ide $devenv
