$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$root = $env:RUNNER_TEMP
$reports = (New-Item -Type Directory -Path "$root/results").FullName
$ambient = $env:PSModulePath
$cacheDefault = $env:PSModuleAnalysisCachePath
$sdk = $env:SDK
$heads = [ordered]@{
    PR194 = '262d082bcaa6ced52ce5611974c708ec8709e75b'
    PR195 = '364f27225a13af1fb6dba25051d1749a1a5a3b44'
    PR196 = '57e77e371f9fa781e86f7254ff2ba73787b61ea0'
    PR197 = '62db5478328bf112f120e1e59a7322893b389f3a'
    PR198 = 'd7cbd5ba8a7f65b1acc938941533a25ea24842ac'
    PR199 = '44bd1dc8d87eb5db9115979d7f49b7f7c7a03c3c'
    PR200 = 'f2211d7347e086b07f06836b790ea87b4490b057'
    PR201 = '8abaf9166fc3fb3cb32f71e9ee4680a358fe791e'
    PR202 = '5cb318102e2646222918c0ecf49cb3b39ffcce8f'
    PR203 = '912e0e65b3251c593fc82091e6c8c8af874efdc0'
    PR204 = 'a46dbdca5b712dfc8ba502d3ef1000daaecfa10c'
    PR205 = '25dda94ed0bd3526e22cf0391c6aa795f65c23f0'
    PR206 = '16d8c7e7ae2e1a8bf6efc0556edef573cd2c4c01'
    PR207 = '781bd3938efa8666ff6526c10956613ae3fffe57'
    PR208 = 'c1d806071246cbf0007d0eacf3c74914018f7983'
    PR209 = '3aa89632ab852f9b25d0a26a980592166f1756a2'
    PR210 = '3396ea2249413dc4d215e00a31c3536bc2327cfc'
    PR211 = '49afef067d8a0c86e49dc0d8c0c808cfcaad41e7'
    PR212 = '1ae7850f231b4c2f60c6ae71a612f3a607c30c32'
    PR213 = 'c0def033337eed47d013a0404804f9a64fb9e446'
    PR214 = 'd0592ce1d7beafa53ee5a4213d8c9fe1f34c56f1'
    PR215 = '03fbd19c0cd3c39cb5c5e8fdc45662db27fa42ec'
    PR216 = '6876485c8b6616f7fbc8c85b17eb008283a82721'
    PR217 = 'd995b314db32424a738cd01d5566a56c1e8bf71e'
    PR218 = '217330c5c8aea49fab527637d01fe67619b499ed'
    PR219 = 'e43392eb2f59af522343a02f57d038338f184002'
    PR220 = 'c5ead93097d8b6767e3e31857163294ef76484ba'
    PR221 = '3e724b6e61577d8f0cd094353aee5456db328858'
    PR222 = '62de5c5f1fd6a655484aa344e7277c0afa03130c'
    PR223 = 'a467bc240b4891455f233bb1269bd81a90603320'
    PR224 = '09c759c83221a56aaf1eddd6f201504d6f03adc5'
    PR225 = 'cd860d1f7be628f223a952b94433f844d5ec856b'
    PR226 = 'a7877d165d145e832951101784ead718ecbbd1fc'
    PR227 = 'b6f0594c2046c2b3b822db7c66b4abe117f97512'
    PR228 = 'cdbde0f12e19b6c4bdc55b15b3a3902987cfaeef'
    PR229 = '17de5660851400ff6a4b7d8bfa2fb40cec60724d'
    PR230 = 'a5a6dce524bd899956afcfb3a90a4f7841ca8f43'
    PR231 = '5ca3bcd64bee91f10592fabeae32414e6788e694'
}
git merge-base --is-ancestor $env:BASE $env:PRODUCT
git merge-base --is-ancestor $env:PRODUCT HEAD
git diff --exit-code $env:PRODUCT HEAD -- . ':!.github/'
git diff --exit-code $env:BASE $env:PRODUCT -- .github/ ':!.github/workflows/ci.yml' ':!.github/workflows/publish.yml'
if ($heads.Count -ne 38 -or (Compare-Object @($heads.Values) @(git rev-list --no-merges "$env:BASE..cb184179371ea9d60dafd63c28871a69f32aae9a"))) { throw 'Expected 38 submitted heads' }
foreach ($entry in $heads.GetEnumerator()) {
    git merge-base --is-ancestor $entry.Value $env:PRODUCT
    Write-Host "Included $($entry.Key) at $($entry.Value)"
}
# Verify the individual merges from #216 through #231.
$all22 = '61b15f30c8fcfc05c70b0b315a6fbb6959aa3071'
$all23 = 'c59ba60afd2cbe39b14173d4e14b1bb00ee8c559'
$all24 = '06faa4e7ed9c1a28db04b0624c719a8566f5790e'
$all25 = '14646238e61c25300eff9d7cea3917c40b3a00aa'
$all26 = 'c75046ac608eb0c8c5bd529e9711c09d62b024c9'
$all27 = '5c4c9ac6df64b46ec6b35eb2433dc0303972525e'
$all28 = 'f21170f036f0f699f2aeebcba764c651c53efef2'
$all29 = 'e524fbd8990af907679b61947e0d7fb4c364cedb'
if ((git show -s --format=%P $all23) -cne "$all22 $($heads.PR216)") { throw 'Wrong hover merge parents' }
if ((git show -s --format=%P $all24) -cne "$all23 $($heads.PR217)") { throw 'Wrong version merge parents' }
if ((git show -s --format=%P $all25) -cne "$all24 $($heads.PR218)") { throw 'Wrong integration parents' }
if ((git show -s --format=%P $all26) -cne "$all25 $($heads.PR219)") { throw 'Unexpected 26-PR merge parents' }
git diff --exit-code $all25 $all26 -- . ':!.github/workflows/ci.yml'
git diff --exit-code $heads.PR219 $all26 -- .github/workflows/ci.yml
if ((git show -s --format=%P $all27) -cne "$all26 $($heads.PR220)") { throw 'Unexpected 27-PR merge parents' }
git diff --exit-code $all26 $all27 -- . ':!.github/workflows/publish.yml'
git diff --exit-code $heads.PR220 $all27 -- .github/workflows/publish.yml
if ((git show -s --format=%P $all28) -cne "$all27 $($heads.PR221)") { throw 'Unexpected 28-PR merge parents' }
git diff --exit-code $all27 $all28 -- . ':!PowerShellToolsPro.Cmdlets/post-build.ps1'
$guidPatch = git diff $env:BASE $heads.PR221 -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
$guidMerged = git diff $all27 $all28 -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
if (!$guidPatch -or $guidPatch -cne $guidMerged) { throw 'GUID patch differs from #221' }
if ((git show -s --format=%P $heads.PR222) -cne $env:BASE) { throw 'Unexpected #222 parent' }
if ((git show -s --format=%P $all29) -cne "$all28 $($heads.PR222)") { throw 'Unexpected 29-PR merge parents' }
$testLock = 'PowerShellTools.Test/packages.lock.json'
git diff --exit-code $all28 $all29 -- . ":!$testLock"
$lockPatch = git diff $env:BASE $heads.PR222 -- $testLock | git patch-id --stable
$lockMerged = git diff $all28 $all29 -- $testLock | git patch-id --stable
if (!$lockPatch -or $lockPatch -cne $lockMerged) { throw 'Lockfile patch differs from #222' }
$all30 = '70897be105a758ef7c600736816ffa92b7cf4d4b'
if ((git show -s --format=%P $($heads.PR223)) -cne $env:BASE) { throw 'Unexpected #223 parent' }
if ((git show -s --format=%P $all30) -cne "$all29 $($heads.PR223)") { throw 'Unexpected 30-PR merge parents' }
git diff --exit-code $all29 $all30 -- . ':!PowerShellToolsPro/PowerShellToolsPro.csproj' ':!PowerShellToolsPro/Manifest/source.extension.vsixmanifest'
$proPatch = git diff $env:BASE $($heads.PR223) | git patch-id --stable
$proMerged = git diff $all29 $all30 | git patch-id --stable
if (!$proPatch -or $proPatch -cne $proMerged) { throw 'Registration patch differs from #223' }
& "$env:GITHUB_WORKSPACE/.github/tests/build33/Assert-FramesetMerge.ps1" -Base $env:BASE -Before $all30 -After $env:PRODUCT
git diff --exit-code $env:PRODUCT HEAD -- .github/workflows/ci.yml .github/workflows/publish.yml
git diff --exit-code $all22 $all23 -- . ':!HostInjection/HoverService.cs'
$hook = 'PowerShellToolsPro.Cmdlets/post-build.ps1'
git diff --exit-code $all23 $all24 -- . ":!$hook"
git diff --exit-code $heads.PR217 $all24 -- $hook
git diff --exit-code $all24 $all25 -- . ":!$hook"
$importPatch = git diff $env:BASE $heads.PR218 -- $hook | git patch-id --stable
$importMerged = git diff $all24 $all25 -- $hook | git patch-id --stable
if (!$importPatch -or $importPatch -cne $importMerged) { throw 'Pre-build import patch differs from #218' }
git diff --exit-code $heads.PR215 cb184179371ea9d60dafd63c28871a69f32aae9a -- PowerShellToolsPro.Packager/Compiler.cs
git diff --exit-code dd156597c6f0948bd7f32271ca1a8e4ba6f4d13e 3ca52c1e05b87138cdfaa7b6036c57fda9abf56d -- PowerShellToolsPro.Packager/Compiler.cs
$files = @(git diff --name-only $env:BASE $env:PRODUCT)
$beforePin = @(git diff --name-only $env:BASE 58d69f7203e5f48de0b06413a0a2b3d1ce5fbee5)
$added = @('HostInjection/Models/Session.cs','vscode/powershellprotools/src/commands/sessionPins.ts','vscode/powershellprotools/src/types.ts','PowerShellProTools.Host.Tests/EditorCommandDeadlineTests.cs','HostInjection/Models/Job.cs','vscode/powershellprotools/src/commands/jobs.ts')
if ($beforePin.Count -ne 106 -or (Compare-Object ($beforePin + $added) $files -CaseSensitive)) { throw 'Unexpected session ownership delta' }
if ($files.Count -ne 112) { throw "Expected 112 product files, got $($files.Count)" }
[ordered]@{ base=$env:BASE; product=$env:PRODUCT; heads=$heads; files=$files } |
    ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$reports/product.json"
Write-Host "Verified the 38 PR heads plus the guarded changes across 112 product files at $env:PRODUCT"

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

Build-Tests
$full = @(Invoke-Check 'host')
if ($full.Count -ne 62 -or ($full | Where-Object Status -ne Passed) -or
    $full.Name -notcontains 'PowerShellToolsPro.Test.RapidSenseServiceTest.ShouldCompleteFile') { throw 'Expected all 62 tests, including file completion' }

dotnet build $project --no-restore -c Release --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/EditorProbes.targets"
$env:D7_SIDE = 'candidate'
$env:D7_CASES = "$reports/hover.json"
$hover = @(Invoke-Check 'hover' 'FullyQualifiedName=ForkOnly.HoverProbe.Collect')
if ($hover.Count -ne 1 -or $hover[0].Status -ne 'Passed' -or (Get-Content $env:D7_CASES -Raw | ConvertFrom-Json).Count -ne 22) { throw 'Missing hover cases' }
$files = @(Invoke-Check 'files' 'FullyQualifiedName~ForkOnly.FileCompletionProbe')
if ($files.Count -ne 6 -or ($files | Where-Object Status -ne Passed)) { throw 'File probe regression' }
$env:D4_SIDE = 'candidate'
$env:D4_MODE = 'forced'
$env:D4_REPORT = "$reports/iis.json"
$env:D4_DLL = (Resolve-Path "$env:WINDIR\Microsoft.NET\assembly\GAC_MSIL\Microsoft.IIS.PowerShell.Provider\v4.0_10.0.0.0__31bf3856ad364e35\Microsoft.IIS.PowerShell.Provider.dll").Path
$sdkPath = "$PWD/PowerShellProTools.Host.Tests/bin/Release/net6.0/runtimes/win/lib/net6.0/Modules"
$iis = @(Invoke-Check 'forced-iis' 'FullyQualifiedName=ForkOnly.DiscoveryProbe.Discover' $sdkPath)
$report = Get-Content $env:D4_REPORT -Raw | ConvertFrom-Json
if ($iis.Count -ne 1 -or $iis[0].Status -ne 'Passed' -or !$report.firstPass -or !$report.filters -or $report.missing -ne 'PSSnapIn') { throw 'IIS regression' }
Note "IIS on first pass with $($report.usable.Count) loadable types, $($report.holes) missing. All 62 host tests and 6 path checks passed."
git diff --exit-code HEAD -- '*/packages.lock.json' HostInjection PowerShellProTools.Host.Tests
