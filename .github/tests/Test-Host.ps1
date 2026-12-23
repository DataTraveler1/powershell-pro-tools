$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/source"
$sdk = if ($env:BUILD_KIND -eq 'control') { '7.2.2' } else { '7.2.3' }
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
$PSNativeCommandUseErrorActionPreference = $false
dotnet test $test -c Release --no-restore --logger "trx;LogFileName=host.trx" --results-directory results --verbosity normal
$code = $LASTEXITCODE
$PSNativeCommandUseErrorActionPreference = $true
$trx = [xml](Get-Content results/host.trx -Raw)
$result = @($trx.TestRun.Results.UnitTestResult)
$counters = $trx.TestRun.ResultSummary.Counters
Write-Host "Host counters $($counters.OuterXml)"
foreach ($item in ($result | Where-Object outcome -ne 'Passed')) { Write-Host "$($item.outcome) $($item.testName) $($item.Output.ErrorInfo.Message)" }
foreach ($feature in 'RapidSenseServiceTest','Refactoring') {
    $passed = @($result | Where-Object { $_.testName -like "*$feature*" -and $_.outcome -eq 'Passed' })
    Write-Host "Passed $feature $($passed.Count)"
    if (!$passed.Count) { throw "$feature coverage missing" }
}
if (!($result.testName -match 'ShouldCompleteCommand')) { throw 'No command discovery test' }
if ($code) { throw "dotnet test returned $code" }
