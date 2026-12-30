$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$root = $env:RUNNER_TEMP
$reports = (New-Item -Type Directory -Path "$root/host-reports").FullName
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

$data = @{}
$probes = @{}
foreach ($side in 'control','candidate') {
    Push-Location "$root/$side"
    try {
        $env:SDK = $sdk = if ($side -eq 'control') { '7.2.2' } else { '7.2.3' }
        Build-Tests
        $data[$side] = @(Invoke-Check "$side-suite")
        $data[$side] | ConvertTo-Json -Depth 4 | Set-Content "$reports/$side-host.json"
        dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/Combined.targets"
        $env:D4_SIDE = $side
        $env:D4_MODE = 'forced'
        $env:D4_REPORT = "$reports/$side-discovery.json"
        $env:D4_DLL = (Resolve-Path "$env:WINDIR/Microsoft.NET/assembly/GAC_MSIL/Microsoft.IIS.PowerShell.Provider/v4.0_10.0.0.0__31bf3856ad364e35/Microsoft.IIS.PowerShell.Provider.dll").Path
        $sdkPath = "$PWD/PowerShellProTools.Host.Tests/bin/Release/net6.0/runtimes/win/lib/net6.0/Modules"
        $probe = @(Invoke-Check "$side-iis" 'FullyQualifiedName=ForkOnly.CombinedProbe.Discover' $sdkPath)
        if ($probe.Count -ne 1 -or $probe[0].Status -ne 'Passed') { throw "Failed combined probe on $side" }
        $record = Get-Content -Raw $env:D4_REPORT | ConvertFrom-Json
        $probes[$side] = $record
        Note "$side first pass $($record.firstPass), $($record.usable.Count) usable IIS types, $($record.holes) missing."
        foreach ($field in 'qualifiedBefore','shortBefore','qualifiedAfter','shortAfter') {
            Write-Host "$side $field = $($record.$field)"
        }
    } finally { Pop-Location }
}
$before = $data.control
$after = $data.candidate
$added = @($after | Where-Object { $_.Name -notin $before.Name })
$removed = @($before | Where-Object { $_.Name -notin $after.Name })
$regressions = @($before | Where-Object Status -eq Passed | Where-Object { $_.Name -notin @($after | Where-Object Status -eq Passed).Name })
Note "Host test comparison found $($regressions.Count) regressions, $($added.Count) additions and $($removed.Count) removals."
if ($regressions.Count -or $removed.Count -or $before.Count -ne 44 -or $added.Count -ne 15 -or
    ($after | Where-Object Status -ne Passed) -or $after.Count -ne 59) { throw 'Host test comparison failed' }
if ($probes.control.firstPass -or !$probes.candidate.firstPass -or !$probes.candidate.filters) { throw 'IIS completion results differ from expected behavior' }
if (Compare-Object $probes.control.usable $probes.candidate.usable) { throw 'IIS types changed' }
foreach ($field in 'qualifiedBefore','shortBefore','qualifiedAfter') {
    if ($probes.control.$field -cne $probes.candidate.$field) { throw "Previously working member hover changed for $field" }
}
if ($probes.control.shortAfter -cne 'ReflectionTypeLoadException: PSSnapIn') { throw 'Missing upstream IIS reproduction' }
if ($probes.candidate.shortAfter -cne $probes.candidate.shortBefore -or
    $probes.candidate.shortAfter -cne $probes.candidate.qualifiedAfter -or
    !$probes.candidate.shortAfter.Contains('**Signature:**')) { throw 'Missing short member signature after loading IIS' }
Note 'Reproduced upstream IIS hover failure. Combined build kept the same short and qualified method signature after IIS discovery.'
