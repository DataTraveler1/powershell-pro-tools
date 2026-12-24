$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$root = $env:RUNNER_TEMP
$reports = (New-Item -Type Directory -Path "$root/results").FullName
$ambient = $env:PSModulePath
$cacheDefault = $env:PSModuleAnalysisCachePath
$phase = $env:PHASE
$source = $env:SOURCE
$fix = $env:FIX
$sdk = $env:SDK
$hostTests = 'PowerShellProTools.Host.Tests'
$areas = $phase.Split(',')
$files = @()
if ('D1' -in $areas) { $files += "$hostTests/RapidSenseServiceTest.cs" }
if ('D2' -in $areas -or 'D3' -in $areas) { $files += "$hostTests/Refactoring/ConvertToSplatTests.cs" }
if ('D3' -in $areas) {
    $files += 'HostInjection/Refactoring/ConvertToSplat.cs','HostInjection/Refactoring/ExtractFunction.cs',"$hostTests/Refactoring/ExtractFunctionTests.cs"
}

function Note([string]$message) {
    Write-Host $message
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $message"
}

# Test the identical proposed files on both dependency revisions. Neither the
# comparison machinery nor the SDK changes are part of the proposed fixes.
git merge-base --is-ancestor $env:BASE $fix
git merge-base --is-ancestor $fix HEAD
git diff --exit-code $fix HEAD -- . ':!.github/'
$actual = @(git diff --name-only $env:BASE $fix)
if (Compare-Object $files $actual -CaseSensitive) { throw "Unexpected files on $phase branch: $actual" }
git diff --exit-code $env:BASE $source -- @files
git diff --stat $env:BASE $fix
git worktree add --detach "$root/control" $source
git worktree add --detach "$root/candidate" $source
git -C "$root/candidate" restore "--source=$fix" --worktree -- @files
git -C "$root/candidate" diff --exit-code $fix -- @files
$delta = @(git -C "$root/candidate" diff --name-only HEAD)
if (Compare-Object $actual $delta -CaseSensitive) { throw "Unexpected candidate files: $delta" }
Note "$phase on SDK $sdk. Control $source. Candidate files from $fix."
dotnet --list-sdks

function Build-Tests {
    dotnet restore $project --locked-mode --verbosity quiet
    git diff --exit-code HEAD -- '*/packages.lock.json'
    foreach ($p in 'PowerShellProTools.Host','PowerShellProTools.Host.Tests') {
        $graph = (Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
        foreach ($name in 'Microsoft.PowerShell.SDK','System.Management.Automation','Microsoft.PowerShell.Commands.Utility') {
            if (!$graph["$name/$sdk"]) { throw "$p missing $name/$sdk" }
        }
    }
    dotnet build $project --no-restore -c Release --verbosity quiet
}

function Invoke-Check([string]$label, [string]$filter='', [string]$path=$ambient, [string]$cache="$reports/$label.cache") {
    $more = @()
    if ($filter) { $more = @('--filter',$filter) }
    if (Test-Path "$reports/$label.trx") { throw "Duplicate run $label" }
    $env:PSModuleAnalysisCachePath = $cache
    $env:PSModulePath = $path
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        $log = @(dotnet test $project --configuration Release --no-build --no-restore @more --results-directory $reports --logger "trx;LogFileName=$label.trx" --blame-hang-timeout 120s --verbosity quiet 2>&1)
        $code = $LASTEXITCODE
    } finally {
        $PSNativeCommandUseErrorActionPreference = $true
        $env:PSModulePath = $ambient
        $env:PSModuleAnalysisCachePath = $cacheDefault
    }
    if (!(Test-Path "$reports/$label.trx")) { $log | Select-Object -Last 20 | Out-Host; throw "No TRX for $label" }
    $run = ([xml](Get-Content "$reports/$label.trx" -Raw)).TestRun
    $tests = @($run.Results.UnitTestResult | Sort-Object testName)
    $failed = @($tests | Where-Object outcome -eq 'Failed')
    $passed = @($tests | Where-Object outcome -eq 'Passed')
    $skipped = @($tests | Where-Object outcome -eq 'NotExecuted')
    Note "$label on $sdk returned $code. $($passed.Count) passed, $($failed.Count) failed, $($skipped.Count) skipped."
    foreach ($f in $failed) {
        $msg = [string]$f.Output.ErrorInfo.Message
        Write-Host "$label failed $($f.testName) $($msg.Substring(0,[Math]::Min(450,$msg.Length)))"
    }
    if (!$tests.Count -or $tests.Count -ne @($tests.testName | Sort-Object -Unique).Count -or
        $tests.Count -ne $passed.Count + $failed.Count + $skipped.Count -or
        $code -ne [int]($failed.Count -gt 0) -or $run.ResultSummary.outcome -notin 'Completed','Failed','Passed') {
        $log | Select-Object -Last 18 | Out-Host; throw "Incomplete or inconsistent test run $label"
    }
    foreach ($test in $tests) {
        [pscustomobject]@{Name=$test.testName; Status=$test.outcome; Message=([string]$test.Output.ErrorInfo.Message).Replace($PWD.Path,'<checkout>')}
    }
}

$splat = @('ShouldConvertBasicCommandToSplat','ShouldConvertCommandWithCommandToSplat','ShouldConvertCommandWithBareStringToSplat','ShouldConvertColonArguments')
$bugs = @('ShouldLeaveUnknownArguments','ShouldExtractIndentedFunctionWithReadBeforeWriteParameters')
$results = @{}
foreach ($side in 'control','candidate') {
    Push-Location "$root/$side"
    try {
        Build-Tests
        $results[$side] = @(Invoke-Check "$side-full")
        git diff --exit-code HEAD -- '*/packages.lock.json'
    } finally { Pop-Location }
}
$original = $results.control
$proposed = $results.candidate
$skips = @($original | Where-Object Status -eq NotExecuted)
$broken = @($original | Where-Object Status -eq Failed)
$rapid = @($broken | Where-Object Name -like '*RapidSenseServiceTest.*')
$other = @($broken | Where-Object Name -notlike '*RapidSenseServiceTest.*' | ForEach-Object { $_.Name.Split('.')[-1] })
if ($original.Count -ne 44 -or $skips.Count -ne 1 -or $skips[0].Name -notlike '*.ShouldCompleteFile' -or
    $broken.Count -ne 21 -or $rapid.Count -ne 15 -or (Compare-Object ($splat + $bugs) $other) -or
    ($rapid.Message -notmatch 'Get-CompletionItem.*not recognized')) { throw 'Baseline differs from the documented 44 outcomes' }

$changed = @()
foreach ($old in $original) {
    $next = @($proposed | Where-Object Name -ceq $old.Name)
    if ($next.Count -ne 1) { throw "Missing original test $($old.Name)" }
    $short = $old.Name.Split('.')[-1]
    $target = ($old.Status -eq 'Failed') -and (
        ('D1' -in $areas -and $old.Name -like '*RapidSenseServiceTest.*') -or
        ('D2' -in $areas -and $short -in $splat) -or ('D3' -in $areas -and $short -in $bugs))
    if ($target) {
        if ($next[0].Status -ne 'Passed') { throw "Did not recover $short" }
        $changed += $short
        Write-Host "Recovered $short"
    } elseif ($old.Status -cne $next[0].Status -or $old.Message -cne $next[0].Message) {
        throw "Unrelated outcome or message changed for $short"
    }
}
$extra = @($proposed | Where-Object Name -notin $original.Name)
if ($extra.Count -ne [int]$env:EXTRA -or ($extra | Where-Object Status -ne 'Passed')) { throw "Unexpected new tests: $($extra.Name)" }
$extra | ForEach-Object { Write-Host "New passing case $($_.Name)" }
Note "Matched all 44 original test names. $($changed.Count) former failures now pass. $($extra.Count) added cases passed. The single existing file completion skip is unchanged."
# Replay the corrected tests against the old implementation. Only the test
# files change in this temporary checkout, after the full baseline was recorded.
Push-Location "$root/control"
try {
    $corrected = @($files | Where-Object { $_ -like 'PowerShellProTools.Host.Tests/Refactoring/*' })
    git restore --worktree "--source=$fix" -- @corrected
    git diff --exit-code HEAD -- HostInjection
    dotnet build $project -c Release --no-restore --verbosity quiet
    $redFilter = 'FullyQualifiedName~ShouldLeaveUnknownArguments|FullyQualifiedName~ShouldKeepPositionalArgumentsInOrderAndPreserveQuoting|FullyQualifiedName~ShouldExtractIndentedFunctionWithReadBeforeWriteParameters'
    $red = @(Invoke-Check 'new-tests-old-code' $redFilter)
    if ($red.Count -ne 3 -or ($red | Where-Object Status -ne Failed)) { throw 'The corrected cases did not expose the expected defects in old code' }
    Note 'The corrected positional and extraction tests reproduced the original defects with the old implementation.'
} finally {
    git restore --worktree --source=HEAD -- @corrected
    git diff --exit-code HEAD -- @files
    Pop-Location
}
Push-Location "$root/candidate"
try {
    # Prove the target cases also pass on their own, without test order dependencies.
    $targetNames = @($original | Where-Object { $_.Name.Split('.')[-1] -in $changed } | ForEach-Object { $_.Name }) + @($extra | ForEach-Object { $_.Name })
    $filter = ($targetNames | ForEach-Object { "FullyQualifiedName=$_" }) -join '|'
    $focused = @(Invoke-Check 'focused' $filter)
    if ((Compare-Object $targetNames $focused.Name) -or ($focused | Where-Object Status -ne Passed)) { throw 'Targeted run failed' }
    # Independently apply the returned edits and validate parsed and executed output.
    dotnet build $project -c Release --no-restore --verbosity quiet "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/Probes.targets" '-p:Probe=EditProbe'
    $probeFilter = if ('D3' -in $areas) { 'FullyQualifiedName~ForkOnly.EditProbe' } else { 'FullyQualifiedName~ForkOnly.EditProbe.ApplyTwoRealEditsAndParseAllFourResults' }
    $probe = @(Invoke-Check 'edits' $probeFilter)
    $expected = if ('D3' -in $areas) { 3 } else { 1 }
    if ($probe.Count -ne $expected -or ($probe | Where-Object Status -ne Passed)) { throw 'Invalid applied document or runtime outcome' }
    Note "Independent applied-edit tests passed: $($probe.Name -join ', ')"
    git diff --exit-code $fix -- @files
    git diff --exit-code HEAD -- '*/packages.lock.json'
    Note "No previously passing test regressed. All targeted cases passed on $sdk."
} finally { Pop-Location }
