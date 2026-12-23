$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
foreach ($label in 'control','source') {
    Push-Location "$env:RUNNER_TEMP/$label"
    try {
        dotnet restore $project --locked-mode -v quiet
        git diff --exit-code -- '*/packages.lock.json'
        $PSNativeCommandUseErrorActionPreference = $false
        dotnet test $project -c Release --no-restore --logger "trx;LogFileName=host.trx" --results-directory results --verbosity quiet
        $code = $LASTEXITCODE
        $PSNativeCommandUseErrorActionPreference = $true
        $trx = [xml](Get-Content results/host.trx -Raw)
        $results = @($trx.TestRun.Results.UnitTestResult)
        Write-Host "$label dotnet test exit $code $($trx.TestRun.ResultSummary.Counters.OuterXml)"
        foreach ($feature in 'RapidSenseServiceTest','Refactoring') {
            $passed = @($results | Where-Object { $_.testName -like "*$feature*" -and $_.outcome -eq 'Passed' })
            Write-Host "$label passed $feature $($passed.Count)"
            $executed = @($results | Where-Object { $_.testName -like "*$feature*" -and $_.outcome -in 'Passed','Failed' })
            Write-Host "$label executed $feature $($executed.Count)"
            if (!$executed.Count) { throw "Missing $feature coverage" }
        }
        if ($results.Count -ne 44 -or @($results | Where-Object outcome -eq 'Failed').Count -ne 21 -or
            @($results | Where-Object outcome -eq 'Passed').Count -ne 22) { throw 'Recheck observed counts against the isolated runs' }
        foreach ($result in $results | Where-Object outcome -ne 'Passed') {
            Write-Host "$label $($result.outcome) $($result.testName) $($result.Output.ErrorInfo.Message)"
        }
        $outcomes = @($results | ForEach-Object { "$($_.testName) $($_.outcome) $($_.Output.ErrorInfo.Message)" } | Sort-Object)
        if ($label -eq 'control') { $control = $outcomes; $controlCode = $code }
        else {
            $diff = Compare-Object $control $outcomes
            if ($diff -or $code -ne $controlCode) { $diff | Format-Table; throw 'Different test outcomes' }
            if ($code) { Write-Warning "Both test suites returned $code. See identical failures above." }
            Write-Host "All $($outcomes.Count) named outcomes matched"
        }
    } finally { Pop-Location }
}
