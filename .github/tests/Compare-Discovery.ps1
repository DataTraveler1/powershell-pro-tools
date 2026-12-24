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
$file = 'HostInjection/GetCompletionItemCommand.cs'
$hostFixes = $env:APPLY_HOST_FIXES -eq 'yes'
$hostFiles = @(git diff --name-only $env:BASE $env:HOST_FIXES)

function Note([string]$message) {
    Write-Host $message
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $message"
}

git merge-base --is-ancestor $env:BASE $fix
git merge-base --is-ancestor $fix HEAD
git diff --exit-code $fix HEAD -- . ':!.github/'
if ((@(git diff --name-only $env:BASE $fix) -join ',') -cne $file) { throw 'Unexpected D4 diff' }
if ($hostFiles.Count -ne 5 -or $file -in $hostFiles -or ($hostFiles -notlike '*.cs')) { throw 'Unexpected host overlay' }
git diff --exit-code $env:BASE $source -- $file @hostFiles
Note "SDK $sdk. Base $source. Include #208 through #210 ($env:HOST_FIXES) on both sides: $hostFixes. D4 $fix on candidate only."
dotnet --list-sdks

# Deliberately ship only the leaf assembly into the test process. Its two
# independent types must survive the missing base type of the third class.
$fixture = "$root/fixture"
$null = New-Item -ItemType Directory -Path "$fixture/base","$fixture/leaf","$fixture/isolated"
@'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>net6.0</TargetFramework></PropertyGroup>
</Project>
'@ | Set-Content "$fixture/base/D4Missing.csproj"
'namespace D4Fixture { public class MissingBase { } }' | Set-Content "$fixture/base/Base.cs"
@'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>net6.0</TargetFramework></PropertyGroup>
  <ItemGroup><ProjectReference Include="../base/D4Missing.csproj" /></ItemGroup>
</Project>
'@ | Set-Content "$fixture/leaf/D4Partial.csproj"
@'
namespace D4Fixture
{
    public class Alpha { }
    public class Broken : MissingBase { }
    public class Beta { }
}
'@ | Set-Content "$fixture/leaf/Partial.cs"
dotnet build "$fixture/leaf/D4Partial.csproj" -c Release --verbosity quiet
Copy-Item "$fixture/leaf/bin/Release/net6.0/D4Partial.dll" "$fixture/isolated"
$partial = (Resolve-Path "$fixture/isolated/D4Partial.dll").Path
$iis = (Resolve-Path "$env:WINDIR\Microsoft.NET\assembly\GAC_MSIL\Microsoft.IIS.PowerShell.Provider\v4.0_10.0.0.0__31bf3856ad364e35\Microsoft.IIS.PowerShell.Provider.dll").Path

function Build-Tests {
    dotnet restore $project --locked-mode --verbosity quiet
    git diff --exit-code HEAD -- '*/packages.lock.json'
    foreach ($p in 'PowerShellProTools.Host','PowerShellProTools.Host.Tests') {
        $graph = (Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable).targets['net6.0']
        foreach ($name in 'Microsoft.PowerShell.SDK','System.Management.Automation','Microsoft.PowerShell.Commands.Utility') {
            if (!$graph["$name/$sdk"]) { throw "$p missing $name/$sdk" }
        }
    }
    # The unrelated cmdlet packaging target generates a new tracked PSD1 with
    # a random GUID. Keep all tracked inputs intact for the comparison.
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

$results = @{}
$observations = @{}
foreach ($side in 'control','candidate') {
    $work = "$root/$side"
    git worktree add --detach $work $source
    Push-Location $work
    try {
        $expected = @()
        if ($hostFixes) {
            git restore "--source=$env:HOST_FIXES" --worktree -- @hostFiles
            $expected += $hostFiles
        }
        if ($side -eq 'candidate') {
            git restore "--source=$fix" --worktree -- $file
            $expected += $file
        }
        function Confirm-Inputs {
            if ($hostFixes) { git diff --exit-code $env:HOST_FIXES -- @hostFiles }
            if ($side -eq 'candidate') { git diff --exit-code $fix -- $file }
            $delta = @(git diff --name-only HEAD)
            if (($delta -or $expected) -and (Compare-Object $expected $delta -CaseSensitive)) { throw "Unexpected $side files: $delta" }
            git diff --exit-code HEAD -- '*/packages.lock.json'
        }
        Confirm-Inputs
        Build-Tests
        $results[$side] = @(Invoke-Check "$side-full")
        Confirm-Inputs

        dotnet build $project -c Release --no-restore --verbosity quiet -p:SkipPowerShellProToolsPostBuild=true "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot/Probes.targets" '-p:Probe=DiscoveryProbe'
        $bounded = "$PWD/PowerShellProTools.Host.Tests/bin/Release/net6.0/runtimes/win/lib/net6.0/Modules"
        if (!(Test-Path $bounded)) { throw 'Missing SDK module directory' }
        $env:D4_SIDE = $side
        $cache = "$reports/$side-discovery-cache"
        foreach ($mode in 'cold','warm','sdk','forced','partial') {
            $label = "$side-$mode"
            $env:D4_MODE = $mode
            $env:D4_REPORT = "$reports/$label.json"
            $env:D4_DLL = switch ($mode) { 'forced' { $iis } 'partial' { $partial } default { '' } }
            $path = if ($mode -in 'cold','warm') { $ambient } else { $bounded }
            $cacheFile = if ($mode -in 'cold','warm') { $cache } else { "$reports/$label.cache" }
            if ($mode -ne 'warm' -and (Test-Path $cacheFile)) { throw "Cache already exists for $label" }
            if ($mode -eq 'warm') {
                if (!(Get-Item $cache).Length) { throw 'Missing module cache' }
                Note "$side warm discovery reuses a $((Get-Item $cache).Length)-byte module cache."
            }
            $rows = @(Invoke-Check $label 'FullyQualifiedName=ForkOnly.DiscoveryProbe.Discover' $path $cacheFile)
            if ($rows.Count -ne 1 -or $rows[0].Status -ne 'Passed') { throw "Discovery probe failed for $label" }
            $info = Get-Content $env:D4_REPORT -Raw | ConvertFrom-Json -AsHashtable
            $observations[$label] = $info
            Note "$label on $sdk. First pass $($info.firstPass), attempts $($info.attempts), missing $($info.missing), unavailable $($info.holes), loadable $($info.usable.Count), completions $($info.typeCount), exported PowerShell types $($info.exports), filter checks $($info.filters)."
            if ($info.side -ne $side -or $info.mode -ne $mode -or $info.sdk -ne $sdk -or !$info.exports -or !$info.typeCount) { throw 'Incomplete evidence' }
            if ($side -eq 'candidate' -and (!$info.firstPass -or $info.attempts -ne 1)) { throw "Unexpected retry for $label" }
            if ($mode -in 'cold','forced','partial') {
                if (!$info.provider -or !$info.holes -or !$info.usable.Count -or !$info.missing) { throw "Missing partial-load evidence for $label" }
                if ($side -eq 'control' -and ($info.firstPass -or $info.attempts -ne 2)) { throw "Baseline did not reproduce $label" }
            }
            if ($side -eq 'candidate' -and $mode -in 'forced','partial' -and !$info.filters) { throw 'Filters not verified' }
        }
        Confirm-Inputs
    } finally { Pop-Location }
}

$before = $results.control
$after = $results.candidate
$count = if ($hostFixes) { 47 } else { 44 }
$failed = if ($hostFixes) { 0 } else { 21 }
if ($before.Count -ne $count -or $after.Count -ne $count -or
    @($before | Where-Object Status -eq Failed).Count -ne $failed -or
    @(($before | Where-Object Status -eq NotExecuted).Name).Count -ne 1 -or
    ($before | Where-Object Status -eq NotExecuted).Name -notlike '*.ShouldCompleteFile') { throw 'Unexpected host suite baseline' }
if (Compare-Object $before $after -Property Name,Status,Message -CaseSensitive) { throw 'Host suite outcomes differ' }
foreach ($mode in 'cold','warm','sdk','forced','partial') {
    $old = $observations["control-$mode"]
    $new = $observations["candidate-$mode"]
    if ($old.exports -ne $new.exports -or $old.provider -ne $new.provider -or $old.holes -ne $new.holes -or
        ($old.usable -join '|') -cne ($new.usable -join '|')) { throw "Mismatched discovery conditions for $mode" }
}
Note "Matched all $count original test names, outcomes and failure messages. Candidate passed all five discovery modes without retry on $sdk."
