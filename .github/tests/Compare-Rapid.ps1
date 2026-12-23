$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$report = @{}
foreach ($kind in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    $modulePath = $env:PSModulePath
    try {
        $sdk = if ($kind -eq 'control') { '7.2.2' } else { '7.2.3' }
        $test = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
        dotnet restore $test --locked-mode -v quiet
        git diff --exit-code -- '*/packages.lock.json'
        $target = (Get-Content PowerShellProTools.Host.Tests/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
        if (!$target["Microsoft.PowerShell.SDK/$sdk"]) { throw "Wrong SDK $kind" }
        $import = "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\Supplement.targets"
        dotnet build $test -c Release --no-restore $import -v quiet
        $out = (Resolve-Path 'PowerShellProTools.Host.Tests/bin/Release/net6.0').Path
        $env:PSModulePath = Join-Path $out 'runtimes\win\lib\net6.0\Modules'
        Write-Host "$kind SDK $sdk with module root $env:PSModulePath. Checking the imported command, two targeted cases and the inherited suite."
        Get-ChildItem "$env:PSModulePath" -Directory | Select-Object -ExpandProperty Name
        $PSNativeCommandUseErrorActionPreference = $false
        dotnet test $test -c Release --no-build $import --filter 'FullyQualifiedName~ImportedRapidSenseTests' --logger "trx;LogFileName=rapid.trx" --results-directory results --blame-hang-timeout 75s --verbosity minimal
        $code = $LASTEXITCODE
        $PSNativeCommandUseErrorActionPreference = $true
        $env:PSModulePath = $modulePath
        $trx = [xml](Get-Content results/rapid.trx -Raw)
        $results = @($trx.TestRun.Results.UnitTestResult)
        $counters = $trx.TestRun.ResultSummary.Counters
        Write-Host "$kind SDK $sdk supplemental test exit $code counters $($counters.OuterXml)"
        $report[$kind] = @($results | ForEach-Object {
            $reason = ([string]$_.Output.ErrorInfo.Message).Replace($PWD.Path,'<checkout>')
            "$($_.testName) $($_.outcome) $reason"
        } | Sort-Object)
        $report[$kind] | ForEach-Object { Write-Host "$kind $_" }
        git diff --exit-code -- PowerShellProTools.Host.Tests PowerShellProTools.Host HostInjection
    } finally { $env:PSModulePath = $modulePath; Pop-Location }
}
if ($report.candidate.Count -ne 18 -or $report.control.Count -ne 18) { throw 'Expected two new and 16 inherited tests' }
$diff = Compare-Object $report.control $report.candidate -CaseSensitive
if ($diff) { $diff | Format-List; throw 'Differences in supplemental outcomes' }
foreach ($name in 'HasActualCompletionCmdlet','DiscoversGetVariableAndNameParameterWithoutEnumeratingAllTypes','ShouldCompleteCommand','ShouldCompleteVariable','ShouldCompleteTypes') {
    if (!($report.candidate -match "$name Passed")) { throw "Unverified $name" }
}
Write-Host 'Same supplemental outcomes and working command, parameter, variable and type discovery.'
