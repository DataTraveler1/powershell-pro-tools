$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$old = '50cb9b243beb62a6f46c9c254233919fc210e09c'
$new = '17a78aefc8f6e99ec7c93c507b7c26ec85f48791'
$fixes = @('b6f0594c2046c2b3b822db7c66b4abe117f97512','cdbde0f12e19b6c4bdc55b15b3a3902987cfaeef','17de5660851400ff6a4b7d8bfa2fb40cec60724d','a5a6dce524bd899956afcfb3a90a4f7841ca8f43')
$prs = @(Get-Content .github/tests/build33/PrHeads.txt | ForEach-Object { ($_ -split ' ')[1] })
if ($prs.Count -ne 33 -or (Compare-Object $prs @(git rev-list --no-merges "$env:BASE_SHA..$old"))) {
    throw 'The original 33 submitted changes must all be present'
}
git merge-base --is-ancestor $old $new
git merge-base --is-ancestor $new HEAD
git diff --exit-code $new HEAD -- . ':!.github/tests/' ':!.github/workflows/test-followups.yml'
git diff --exit-code $old $new -- .github/
if (Compare-Object $fixes @(git rev-list --no-merges "$old..$new")) { throw 'Unexpected product commits' }
$expected = [Collections.Generic.List[string]]::new()
foreach ($fix in $fixes) {
    if ((git show -s --format=%P $fix) -cne $env:BASE_SHA) { throw "Unexpected base $fix" }
    $paths = @(git diff --name-only $env:BASE_SHA $fix)
    git diff --exit-code $fix $new -- @paths
    $expected.AddRange([string[]]$paths)
    git show -s --format='%H %s' $fix
}
if (Compare-Object $expected @(git diff --name-only $old $new)) { throw 'Unexpected or overlapping edits' }
Write-Host "Verified all 33 original changes and $($fixes.Count) isolated fixes in $($expected.Count) files"

$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
dotnet restore $project --locked-mode --verbosity quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true
$env:PSModuleAnalysisCachePath = "$env:RUNNER_TEMP/host.cache"
dotnet test $project -c Release --no-build --no-restore --results-directory "$env:RUNNER_TEMP/reports" --logger 'trx;LogFileName=host.trx' --blame-hang-timeout 120s --verbosity quiet
$tests = @(([xml](Get-Content "$env:RUNNER_TEMP/reports/host.trx" -Raw)).TestRun.Results.UnitTestResult)
if ($tests.Count -ne 47 -or ($tests | Where-Object outcome -ne Passed) -or
    $tests.testName -notcontains 'PowerShellToolsPro.Test.RapidSenseServiceTest.ShouldCompleteFile') { throw 'Expected 47 host tests to pass' }
Write-Host 'All 47 host tests passed'
