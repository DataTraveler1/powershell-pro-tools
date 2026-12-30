$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$root = $env:RUNNER_TEMP
$reports = (New-Item -Type Directory -Path "$root/hover-reports").FullName
$ambient = $env:PSModulePath
$cacheDefault = $env:PSModuleAnalysisCachePath
function Note([string]$message) {
    Write-Host $message
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $message"
}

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

function Confirm-Probe([string]$label, [string]$filter) {
    $probe = @(Invoke-Check $label "FullyQualifiedName=ForkOnly.$filter" $sdkPath)
    if ($probe.Count -ne 1 -or $probe[0].Status -ne 'Passed') { throw "Failed $label" }
}

$data = @{}
$members = @{}
$discovery = @{}
$integrated = $env:PAIR -eq 'integrated'
$env:SDK = $sdk = if ($integrated) { '7.2.3' } else { '7.2.2' }
$priorFixes = if ($integrated) { 'candidate' } else { 'control' }
$env:D4_DLL = (Resolve-Path "$env:WINDIR/Microsoft.NET/assembly/GAC_MSIL/Microsoft.IIS.PowerShell.Provider/v4.0_10.0.0.0__31bf3856ad364e35/Microsoft.IIS.PowerShell.Provider.dll").Path
foreach ($side in 'control','candidate') {
    Push-Location "$root/$side"
    try {
        Build-Tests
        $data[$side] = @(Invoke-Check "$side-suite")
        $data[$side] | ConvertTo-Json -Depth 4 | Set-Content "$reports/$side-host.json"
        dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/MemberProbes.targets"
        $sdkPath = "$PWD/PowerShellProTools.Host.Tests/bin/Release/net6.0/runtimes/win/lib/net6.0/Modules"

        # Run each probe in a fresh testhost so IIS and the variable cache cannot leak between probes.
        $env:D4_SIDE = $side
        $env:D4_REPORT = "$reports/$side-member.json"
        Confirm-Probe "$side-member" 'MemberHoverProbe.Check'
        $m = $members[$side] = Get-Content -Raw $env:D4_REPORT | ConvertFrom-Json
        $exceptions = @($m.cases | Where-Object error)
        $expected = if ($side -eq 'control') { 6 } else { 0 }
        if ($m.cases.Count -ne 18 -or $exceptions.Count -ne $expected) { throw 'Unexpected member outcomes' }
        Note "$side had $($exceptions.Count) exceptions from $($m.cases.Count) member checks. IIS had $($m.usable.Count) usable types and $($m.holes) missing."
        foreach ($field in 'shortBefore','shortAfter','qualifiedAfter','unresolvedBefore','unresolvedAfter','providerMember') {
            Write-Host "$side $field = $($m.$field)"
        }

        # The expectations for RapidSense (#211) and token filtering (#214) depend on the pair.
        $env:D4_SIDE = $priorFixes
        $env:D4_MODE = 'forced'
        $env:D4_REPORT = "$reports/$side-discovery.json"
        Confirm-Probe "$side-iis" 'CombinedProbe.Discover'
        $r = $discovery[$side] = Get-Content -Raw $env:D4_REPORT | ConvertFrom-Json
        if ($r.firstPass -ne $integrated -or $r.filters -ne $integrated) { throw 'Unexpected RapidSense behavior' }
        foreach ($field in 'qualifiedBefore','shortBefore','qualifiedAfter','shortAfter') {
            if ($r.$field -cne $m.$field) { throw "Unexpected hover after RapidSense on $field" }
        }
        Note "$side RapidSense first pass $($r.firstPass). Short name after discovery returned $($r.shortAfter)"

        $env:D7_SIDE = $priorFixes
        $env:D7_CASES = "$reports/$side-hover.json"
        Confirm-Probe "$side-hover" 'HoverProbe.Collect'
    } finally { Pop-Location }
}

$before = $data.control
$after = $data.candidate
if ($integrated) {
    $deadline = @($after | Where-Object Name -like 'PowerShellToolsPro.Test.EditorCommandDeadlineTests.*')
    if ($deadline.Count -ne 15 -or ($deadline | Where-Object Status -ne Passed)) { throw 'Missing or failing deadline test' }
    Note "All 15 new deadline tests passed."
    $after = @($after | Where-Object Name -notlike 'PowerShellToolsPro.Test.EditorCommandDeadlineTests.*')
}
$expectedTests = if ($integrated) { 47 } else { 44 }
if ($before.Count -ne $expectedTests -or $after.Count -ne $expectedTests -or
    (Compare-Object $before $after -Property Name,Status -CaseSensitive)) { throw 'Changed host tests or outcomes' }
if ($integrated -and ($after | Where-Object Status -ne Passed)) { throw 'Integrated suite failed' }
$changedFailures = @(Compare-Object $before $after -Property Name,Message -CaseSensitive)
if ($changedFailures.Count) { Write-Warning 'Host failure messages differ. Check host JSON for details.' }
Note "All $expectedTests host test names and outcomes match. $($changedFailures.Count) differences in normalized messages."
if (Compare-Object $members.control.usable $members.candidate.usable) { throw 'IIS types changed' }
if (Compare-Object $discovery.control.usable $discovery.candidate.usable) { throw 'RapidSense IIS types changed' }
foreach ($item in $members.control.cases) {
    $peer = @($members.candidate.cases | Where-Object { $_.id -ceq $item.id -and $_.phase -ceq $item.phase })
    if ($peer.Count -ne 1 -or $peer[0].error -or (!$item.error -and $item.markdown -cne $peer[0].markdown)) {
        throw "Member regression for $($item.id) $($item.phase)"
    }
}
if ((Get-Content -Raw "$reports/control-hover.json") -cne (Get-Content -Raw "$reports/candidate-hover.json")) {
    throw 'Unrelated hover changed'
}
Note 'All 22 existing hover results match exactly. All previously working member hovers kept the same Markdown.'
