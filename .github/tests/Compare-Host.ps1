$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$report = @{}
foreach ($kind in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        $sdk = if ($kind -eq 'control') { '7.2.2' } else { '7.2.3' }
        $test = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
        dotnet restore $test --locked-mode -v quiet
        git diff --exit-code -- '*/packages.lock.json'
        foreach ($p in 'PowerShellProTools.Host','PowerShellProTools.Host.Tests') {
            $target = (Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
            if (!$target) { throw "Wrong TFM $p" }
            foreach ($id in 'Microsoft.PowerShell.SDK','System.Management.Automation','Microsoft.PowerShell.Commands.Management','Microsoft.PowerShell.Commands.Utility','Microsoft.PowerShell.Security','Microsoft.PowerShell.ConsoleHost','Microsoft.Management.Infrastructure.CimCmdlets','Microsoft.WSMan.Management') {
                if (!$target["$id/$sdk"]) { throw "Missing $p $id/$sdk" }
                Write-Host "$p net6.0 $id/$sdk"
            }
        }
        $env:BUILD_KIND = $kind
        foreach ($mode in 'original','supplement') {
            $options = if ($mode -eq 'supplement') {
                @("-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\Supplement.targets", '--filter', 'FullyQualifiedName~ImportedRapidSenseTests')
            } else { @() }
            $PSNativeCommandUseErrorActionPreference = $false
            dotnet test $test -c Release --no-restore --logger "trx;LogFileName=$mode.trx" --results-directory results --verbosity minimal @options
            $code = $LASTEXITCODE
            $PSNativeCommandUseErrorActionPreference = $true
            $trx = [xml](Get-Content "results/$mode.trx" -Raw)
            $result = @($trx.TestRun.Results.UnitTestResult)
            $counters = $trx.TestRun.ResultSummary.Counters
            Write-Host "$kind $mode exited $code counters $($counters.OuterXml)"
            $passed = @($result | Where-Object outcome -eq 'Passed')
            $failed = @($result | Where-Object outcome -eq 'Failed')
            $skipped = @($result | Where-Object outcome -eq 'NotExecuted')
            if (!$result.Count -or ($code -ne 0 -and !$failed.Count)) { throw 'Invalid test run' }
            $key = "$kind-$mode"
            $report[$key] = @($result | ForEach-Object {
                $reason = ([string]$_.Output.ErrorInfo.Message).Replace($PWD.Path,'<checkout>')
                "$($_.testName) $($_.outcome) $reason"
            } | Sort-Object)
            $report[$key] | ForEach-Object { Write-Host "$key $_" }
            if ($failed.Count) { Write-Warning "$key has $($failed.Count) failures. This check compares outcomes." }
            if ($mode -eq 'original') {
                if ($result.Count -ne 44 -or $passed.Count -lt 22 -or $failed.Count -gt 21 -or $skipped.Count -ne 1) { throw 'Unexpected original suite counts' }
            }
        }
        git diff --exit-code -- PowerShellProTools.Host PowerShellProTools.Host.Tests HostInjection
        & "$PSScriptRoot/Probe-Host.ps1"
    } finally { Pop-Location }
}
foreach ($mode in 'original','supplement') {
    $diff = Compare-Object $report["control-$mode"] $report["candidate-$mode"] -CaseSensitive
    if ($diff) {
        $diff | Format-List
        throw "$mode test outcomes differ"
    }
    Write-Host "$mode has identical names, outcomes and failure messages in both runs"
}
$supplement = $report['candidate-supplement']
if ($supplement.Count -ne 17) { throw 'Expected the 16 inherited tests and the module identity check' }
foreach ($name in 'HasActualCompletionCmdlet','ShouldCompleteCommand','ShouldCompleteVariable','ShouldCompleteTypes') {
    if (!($supplement -match "$name Passed")) { throw "Supplemental $name failed" }
}
Write-Host 'Verified actual Get-CompletionItem import and command, variable and type completions.'
