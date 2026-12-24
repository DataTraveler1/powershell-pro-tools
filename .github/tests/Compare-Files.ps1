$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$root = $env:RUNNER_TEMP
$reports = (New-Item -Type Directory -Path "$root/results").FullName
$ambient = $env:PSModulePath
$cacheDefault = $env:PSModuleAnalysisCachePath
$source = $env:SOURCE
$fix = $env:FIX
$sdk = $env:SDK
$files = @('HostInjection/RapidSenseService.cs','PowerShellProTools.Host.Tests/RapidSenseServiceTest.cs')
$integrated = $env:APPLY_HOST_FIXES -eq 'yes'
$hostFiles = @(git diff --name-only $env:BASE $env:HOST_FIXES)
$typeFile = 'HostInjection/GetCompletionItemCommand.cs'
function Note([string]$message) {
    Write-Host $message
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $message"
}

git merge-base --is-ancestor $env:BASE $fix
git merge-base --is-ancestor $fix HEAD
git diff --exit-code $fix HEAD -- . ':!.github/'
$actual = @(git diff --name-only $env:BASE $fix)
if (Compare-Object $files $actual -CaseSensitive) { throw 'Unexpected D5 files' }
git diff --exit-code $env:BASE $source -- @files @hostFiles $typeFile
$patch = "$root/files.patch"
git diff --binary "--output=$patch" $env:BASE $fix
Note "SDK $sdk. Base $source. Include #208 through #211 on both sides: $integrated. D5 $fix on candidate only."

function Build-Tests {
    dotnet restore $project --locked-mode --verbosity quiet
    git diff --exit-code HEAD -- '*/packages.lock.json'
    foreach ($p in 'PowerShellProTools.Host','PowerShellProTools.Host.Tests') {
        $graph = (Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
        foreach ($name in 'Microsoft.PowerShell.SDK','System.Management.Automation','Microsoft.PowerShell.Commands.Utility') {
            if (!$graph["$name/$sdk"]) { throw "$p missing $name/$sdk" }
        }
    }
    dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true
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

$suites = @{}
$probes = @{}
foreach ($side in 'control','candidate') {
    $work = "$root/$side"
    git worktree add --detach $work $source
    Push-Location $work
    try {
        if ($integrated) {
            if ($hostFiles.Count -ne 5 -or (git diff --name-only $env:BASE $env:TYPE_FIX) -cne $typeFile) { throw 'Wrong host commits' }
            git restore "--source=$env:HOST_FIXES" --worktree -- @hostFiles
            git restore "--source=$env:TYPE_FIX" --worktree -- $typeFile
            git diff --exit-code $env:HOST_FIXES -- @hostFiles
            git diff --exit-code $env:TYPE_FIX -- $typeFile
        }
        # The D1 fixture and D5 file test have separate hunks in the same file.
        if ($side -eq 'candidate') {
            git apply --whitespace=nowarn $patch
            git diff --exit-code $fix -- $files[0]
            if (!$integrated) { git diff --exit-code $fix -- @files }
        }
        git add -u
        Build-Tests
        $suites[$side] = @(Invoke-Check "$side-full")
        git diff --exit-code
        git diff --exit-code HEAD -- '*/packages.lock.json'
        dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/Probes.targets" '-p:Probe=FileCompletionProbe'
        $probes[$side] = @(Invoke-Check "$side-files" 'FullyQualifiedName~ForkOnly.FileCompletionProbe')
        git diff --exit-code
        git diff --exit-code HEAD -- '*/packages.lock.json'
    } finally { Pop-Location }
}

$count = if ($integrated) { 47 } else { 44 }
$failed = if ($integrated) { 0 } else { 21 }
$before = $suites.control
$after = $suites.candidate
if ($before.Count -ne $count -or $after.Count -ne $count -or
    @($before | Where-Object Status -eq Failed).Count -ne $failed -or
    @($before | Where-Object Status -eq NotExecuted).Count -ne 1 -or
    @($after | Where-Object Status -eq NotExecuted).Count -ne 0) { throw 'Unexpected suite outcomes' }
$case = 'PowerShellToolsPro.Test.RapidSenseServiceTest.ShouldCompleteFile'
if (($before | Where-Object Name -eq $case).Status -ne 'NotExecuted' -or
    ($after | Where-Object Name -eq $case).Status -ne 'Passed') { throw 'File completion test did not recover' }
if (Compare-Object @($before | Where-Object Name -ne $case) @($after | Where-Object Name -ne $case) -Property Name,Status,Message -CaseSensitive) {
    throw 'Unrelated host suite results changed'
}
$old = $probes.control
$new = $probes.candidate
if ($old.Count -ne 6 -or $new.Count -ne 6 -or (Compare-Object $old.Name $new.Name) -or
    ($new | Where-Object Status -ne 'Passed')) { throw 'Expected six passing file probes' }
foreach ($test in $old) {
    $expected = if ($test.Name -like '*.ExistingFilter') { 'Passed' } else { 'Failed' }
    if ($test.Status -ne $expected) { throw "Unexpected control outcome for $($test.Name)" }
}
Note "ShouldCompleteFile passed, all other $($count-1) outcomes matched. Real path probes improved from 1/6 to 6/6 on SDK $sdk."
