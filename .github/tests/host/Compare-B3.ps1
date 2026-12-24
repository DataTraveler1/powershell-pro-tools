[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Suite','Discovery')][string]$Mode)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$test = 'PowerShellProTools.Host.Tests/PowerShellProTools.Host.Tests.csproj'
$ambient = $env:PSModulePath
$defaultCache = $env:PSModuleAnalysisCachePath
$results = @{}
$problems = [Collections.Generic.List[string]]::new()

function Add-Finding([string]$Description) {
    $problems.Add($Description)
    Write-Warning $Description
}

function Write-Result([string]$Description) {
    Write-Host $Description
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $Description"
}

function Confirm-LockedGraph([string]$Kind) {
    $sdk = $env:B3_EXPECTED_SDK
    $http = if ($Kind -eq 'control') { '6.0.0' } else { '6.0.1' }
    dotnet restore $test --locked-mode --verbosity quiet
    git diff --exit-code -- '*/packages.lock.json'
    foreach ($project in 'PowerShellProTools.Host','PowerShellProTools.Host.Tests') {
        $assets = Get-Content "$project/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable
        $graph = $assets.targets['net6.0']
        $versions = @('Microsoft.PowerShell.SDK', 'System.Management.Automation',
            'Microsoft.Management.Infrastructure.CimCmdlets', 'Microsoft.PowerShell.Commands.Diagnostics',
            'Microsoft.PowerShell.Commands.Management', 'Microsoft.PowerShell.Commands.Utility',
            'Microsoft.PowerShell.ConsoleHost', 'Microsoft.PowerShell.CoreCLR.Eventing',
            'Microsoft.PowerShell.Security', 'Microsoft.WSMan.Management', 'Microsoft.WSMan.Runtime')
        foreach ($package in $versions) {
            if (!$graph["$package/$sdk"]) { throw "Missing $package/$sdk in $project" }
        }
        if (!$graph["System.Net.Http.WinHttpHandler/$http"]) { throw "Unexpected WinHttpHandler in $project" }
        # The integrated tree also removes YamlDotNet from Cmdlets and raises the
        # Newtonsoft.Json floor in Common and HostInjection. The host already pinned 13.0.1.
        $lock = (Get-Content "$project/packages.lock.json" -Raw | ConvertFrom-Json -AsHashtable).dependencies['net6.0']
        $floor = if ($Kind -eq 'control') { '[9.0.1, )' } else { '[13.0.1, )' }
        foreach ($parent in 'common','PowerShellProTools.VSCode') {
            if ($lock[$parent].dependencies['Newtonsoft.Json'] -ne $floor) {
                throw "$project $parent has an unexpected Json.NET requirement"
            }
        }
        if (!$graph['Newtonsoft.Json/13.0.1']) { throw "Unexpected Json.NET resolution in $project" }
        $yaml = @($graph.Keys -match '^YamlDotNet/')
        $cmdlet = $lock['powershelltoolspro.cmdlets']
        if (!$cmdlet) { throw "Missing cmdlet project in $project" }
        if ($Kind -eq 'control') {
            if ($yaml.Count -ne 1 -or $yaml[0] -ne 'YamlDotNet/9.1.0' -or $cmdlet.dependencies.YamlDotNet -ne '[9.1.0, )') {
                throw "Unexpected baseline YamlDotNet in $project"
            }
        } elseif ($yaml.Count -or $cmdlet.dependencies.YamlDotNet -or $lock.YamlDotNet) {
            throw "YamlDotNet survived in $project"
        }
        Write-Host "$project Json.NET floor $floor, resolution 13.0.1, YamlDotNet entries $($yaml.Count)"
        Write-Host "$project verified 11 PowerShell packages at $sdk and WinHttpHandler at $http"
    }
}

function Invoke-B3Tests([string]$Label,[string]$Filter,[string]$ModulePath) {
    $env:PSModulePath = $ModulePath
    $extra = @()
    if ($Filter) { $extra = @('--filter',$Filter) }
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        dotnet test $test -c Release --no-build --no-restore @extra --results-directory $reportDir --logger "trx;LogFileName=$Label.trx" --blame-hang-timeout 100s --verbosity quiet | Out-Host
        $exit = $LASTEXITCODE
    } finally {
        $env:PSModulePath = $ambient
        $PSNativeCommandUseErrorActionPreference = $true
    }
    $trx = [xml](Get-Content "$reportDir/$Label.trx" -Raw)
    $rows = @($trx.TestRun.Results.UnitTestResult | Sort-Object testName)
    if (!$rows.Count -or $rows.Count -ne @($rows.testName | Sort-Object -Unique).Count) { throw "Invalid $Label discovery" }
    $failed = @($rows | Where-Object outcome -eq 'Failed')
    $passed = @($rows | Where-Object outcome -eq 'Passed')
    $skipped = @($rows | Where-Object outcome -eq 'NotExecuted')
    Write-Result "$kind $Label on $env:B3_EXPECTED_SDK — exit $exit, $($passed.Count) passed, $($failed.Count) failed, $($skipped.Count) skipped."
    if (($failed.Count -gt 0 -and $exit -ne 1) -or (!$failed.Count -and $exit -ne 0)) { throw "Unexpected $Label test runner exit $exit" }
    $records = @($rows | ForEach-Object {
        $msg = ([string]$_.Output.ErrorInfo.Message).Replace($PWD.Path,'<checkout>')
        [ordered]@{name=$_.testName; outcome=$_.outcome; message=$msg}
    })
    if ($Label -in 'original','imported') {
        $results["$kind-$Label"] = $records
        $records | ForEach-Object { Write-Host "$kind $Label $($_.name) $($_.outcome) $($_.message)" }
        $rapid = @($failed | Where-Object testName -like '*RapidSenseServiceTest.*')
        $other = @($failed | Where-Object testName -notlike '*RapidSenseServiceTest.*')
        $expected = @('ShouldConvertBasicCommandToSplat','ShouldConvertCommandWithCommandToSplat',
            'ShouldConvertCommandWithBareStringToSplat','ShouldLeaveUnknownArguments',
            'ShouldConvertColonArguments','ShouldExtractIndentedFunctionWithReadBeforeWriteParameters')
        if ($rows.Count -ne 44 -or $skipped.Count -ne 1 -or $skipped[0].testName -notlike '*.ShouldCompleteFile' -or
            $other.Count -ne 6 -or (Compare-Object $expected @($other | ForEach-Object { $_.testName.Split('.')[-1] }))) {
            Add-Finding "$kind $Label changed discovery or refactoring failures"
        }
        if ($Label -eq 'original') {
            if ($passed.Count -ne 22 -or $rapid.Count -ne 15 -or @($rapid | Where-Object { $_.Output.ErrorInfo.Message -notmatch "Get-CompletionItem.*not recognized" }).Count) {
                Add-Finding "$kind original did not reproduce the 15 missing command failures"
            }
        } elseif ($passed.Count -ne 37 -or $rapid.Count -or @($passed | Where-Object testName -like '*RapidSenseServiceTest.*').Count -ne 15) {
            Add-Finding "$kind imported fixture did not pass the 15 active completion tests"
        }
    } elseif ($rows.Count -ne 1 -or $skipped.Count -ne 0) {
        Add-Finding "$kind $Label did not execute exactly one probe"
    }
    return $exit
}

function Compare-Reports($Left,$Right,[string]$Description) {
    if (!$Left -or !$Right) { Add-Finding "Missing results for $Description"; return }
    $x = ConvertTo-Json -InputObject $Left -Compress -Depth 32
    $y = ConvertTo-Json -InputObject $Right -Compress -Depth 32
    if ($x -cne $y) { Add-Finding "Mismatch in $Description" }
    else { Write-Result "Matched $Description." }
}

function Test-HostSuite {
    dotnet build $test -c Release --no-restore --verbosity quiet
    $null = Invoke-B3Tests 'original' '' $ambient
    # Generate a temporary fixture copy. The only added code imports the assembly that
    # exports Get-CompletionItem. No source files in either product checkout are edited.
    $source = Get-Content 'PowerShellProTools.Host.Tests/RapidSenseServiceTest.cs' -Raw
    $anchor = '_runspace.Open();'
    if ([regex]::Matches($source,[regex]::Escape($anchor)).Count -ne 1) { throw 'Fixture changed' }
    $import = @'
_runspace.Open();
            using (var importer = PowerShell.Create())
            {
                importer.Runspace = _runspace;
                importer.AddCommand("Import-Module")
                    .AddParameter("Name", typeof(HostInjection.GetCompletionItemCommand).Assembly.Location)
                    .AddParameter("ErrorAction", ActionPreference.Stop).Invoke();
            }
'@
    $copy = "$reportDir/RapidSenseServiceTest.cs"
    Set-Content -LiteralPath $copy -Value $source.Replace($anchor,$import) -NoNewline
    dotnet build $test -c Release --no-restore --verbosity quiet $targets "-p:B3Fixture=$copy" '-p:B3Probe=RefactorProbe'
    $null = Invoke-B3Tests 'imported' 'FullyQualifiedName!~ForkOnly.' $bounded
    $originalOther = @($results["$kind-original"] | Where-Object { $_.name -notlike '*RapidSenseServiceTest.*' })
    $importedOther = @($results["$kind-imported"] | Where-Object { $_.name -notlike '*RapidSenseServiceTest.*' })
    Compare-Reports $originalOther $importedOther "$kind non-completion results before and after the fixture import"
    $env:B3_REF_REPORT = "$reportDir/edits.json"
    $status = Invoke-B3Tests 'edits' 'FullyQualifiedName~ForkOnly.RefactorProbe' $bounded
    if ($status) { Add-Finding "Edit validation failed on $kind" }
    $edits = Get-Content -LiteralPath $env:B3_REF_REPORT -Raw | ConvertFrom-Json -AsHashtable
    if ($edits.Count -ne 6 -or @($edits | Where-Object { $_.ExactMatch }).Count -lt 4) { Add-Finding "Unexpected edit coverage for $kind" }
    foreach ($row in $edits) {
        Write-Result "$kind $($row.Name) — $($row.Outcome), exact expected text $($row.ExactMatch), $($row.Diagnostics.Count) parse errors. $($row.Findings -join ', ')"
        Write-Host ($row | ConvertTo-Json -Depth 24 -Compress)
    }
    $results["$kind-edits"] = $edits
}

function Test-Discovery {
    dotnet build $test -c Release --no-restore --verbosity quiet $targets '-p:B3Probe=DiscoveryProbe'
    $provider = Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\Microsoft.IIS.PowerShell.Provider\v4.0_10.0.0.0__31bf3856ad364e35\Microsoft.IIS.PowerShell.Provider.dll'
    $cache = Join-Path $reportDir 'ModuleAnalysisCache'
    if (Test-Path -LiteralPath $cache) { throw "New $kind cache was expected to be empty" }
    foreach ($scope in 'ambient','fresh','repeat','bounded','provider') {
        $env:B3_DISCOVERY_REPORT = "$reportDir/$scope.json"
        # Fresh and repeat use the same normal search paths but never share an
        # analysis cache with another revision. Confirm actual disk writes in the log.
        $env:PSModuleAnalysisCachePath = if ($scope -in 'fresh','repeat') { $cache } else { $defaultCache }
        $env:B3_WAIT_FOR_CACHE = if ($scope -eq 'fresh') { $cache } else { '' }
        $before = if (Test-Path -LiteralPath $cache) { (Get-Item -LiteralPath $cache).Length } else { 0 }
        # The last process differs from the preceding one only by loading the runner's own
        # IIS 10 provider immediately before UpdateCache. No machine settings change.
        $env:B3_IIS_FILE = if ($scope -eq 'provider') { (Resolve-Path -LiteralPath $provider).Path } else { '' }
        $path = if ($scope -in 'ambient','fresh','repeat') { $ambient } else { $bounded }
        $status = Invoke-B3Tests $scope 'FullyQualifiedName~ForkOnly.DiscoveryProbe' $path
        $env:PSModuleAnalysisCachePath = $defaultCache
        $data = Get-Content -LiteralPath $env:B3_DISCOVERY_REPORT -Raw | ConvertFrom-Json -AsHashtable
        Write-Host ($data | ConvertTo-Json -Depth 12)
        if ($scope -in 'fresh','repeat') {
            $after = if (Test-Path -LiteralPath $cache) { (Get-Item -LiteralPath $cache).Length } else { 0 }
            Write-Result "$kind $scope separate analysis cache bytes $before to $after, IIS loaded $($data.providerFiles.Count), recovery required $($data.recovered)."
            if ($scope -eq 'fresh' -and $before -ne 0) { Add-Finding "$kind fresh cache not empty at start" }
            if ($scope -eq 'repeat' -and !$before) { Add-Finding "$kind second process did not start with an existing disk cache" }
        }
        Write-Result "$kind $scope — SMA $($data.smaVersion), $($data.assemblyCount) assemblies, cmdlet $($data.cmdlet), command $($data.command), parameter $($data.parameter), type $($data.type)."
        if (!$data.cmdlet -or !$data.command -or !$data.parameter -or !$data.smaVersion.StartsWith("$env:B3_EXPECTED_SDK.")) {
            Add-Finding "$kind $scope incorrect SDK, module or completion result"
        }
        if ($status -or !$data.success -or !$data.type -or !$data.typeCount) {
            Add-Finding "$kind $scope probe failed at $($data.stage)"
            continue
        }
        if ($data.recovered) {
            Write-Result "$kind $scope — default type completion FAILED. Excluding only Microsoft.IIS.Powershell.Provider restored type completion in that runspace."
            if ($scope -eq 'bounded' -or $data.initialError -notmatch 'PSSnapIn' -or $data.assemblyFailures.Count -ne 1 -or
                !$data.assemblyFailures[0].pssnapin -or $data.assemblyFailures[0].path -ne $provider -or $data.providerFiles[0] -ne $provider) {
                Add-Finding "$kind $scope failure differs from the isolated IIS 10 type error"
            }
        } elseif ($scope -eq 'provider' -or $data.assemblyFailures.Count -or $data.providerFiles.Count -or $data.initialError) {
            Add-Finding "$kind $scope unexpected provider or assembly discovery result"
        }
        $results["$kind-$scope"] = $data
    }
}

$targets = "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\B3.targets"
# Reverse the previous discovery run's order and use the same comparison in both directions.
$order = 'control','candidate'
foreach ($kind in $order) {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        $env:B3_EXPECTED_SDK = if ($kind -eq 'control') { '7.2.2' } else { '7.2.3' }
        $reportDir = (New-Item -ItemType Directory -Path "$env:RUNNER_TEMP/$kind-reports").FullName
        $bounded = "$PWD\PowerShellProTools.Host.Tests\bin\Release\net6.0\runtimes\win\lib\net6.0\Modules"
        Write-Host "$kind $(git rev-parse HEAD) dotnet $(dotnet --version)"
        Confirm-LockedGraph $kind
        if ($Mode -eq 'Suite') { Test-HostSuite } else { Test-Discovery }
    } catch {
        Add-Finding "$kind failed at $($_.InvocationInfo.PositionMessage) $($_.Exception.Message)"
    } finally {
        $env:PSModulePath = $ambient
        $env:PSModuleAnalysisCachePath = $defaultCache
        Pop-Location
    }
}
if ($Mode -eq 'Suite') {
    foreach ($label in 'original','imported','edits') {
        Compare-Reports $results["control-$label"] $results["candidate-$label"] "control and candidate $label records"
    }
    Write-Result 'The comparison checks the integrated host behavior and the actual edits. The original test failures remain visible in the TRX summaries.'
} else {
    foreach ($label in 'control-ambient','candidate-ambient','control-bounded','candidate-bounded','control-provider','candidate-provider',
                        'control-fresh','candidate-fresh','control-repeat','candidate-repeat') {
        if (!$results[$label]) { Add-Finding "Missing $label report" }
    }
    if (!$problems.Count) {
        foreach ($scope in 'fresh','repeat') {
            $old = $results["control-$scope"]
            $new = $results["candidate-$scope"]
            if ($old.recovered -ne $new.recovered -or $old.providerFiles.Count -ne $new.providerFiles.Count) {
                Add-Finding "Separate cache behavior differs between SDKs in $scope"
            } else {
                Write-Result "Same IIS loading and default type-completion outcome in $scope processes."
            }
        }
        foreach ($kind in 'control','candidate') {
            $dir = "$env:RUNNER_TEMP/$kind-reports"
            $clean = [string[]](Get-Content "$dir/bounded.json.types")
            $recovered = [string[]](Get-Content "$dir/provider.json.types")
            $lost = @([Linq.Enumerable]::Except($clean,$recovered,[StringComparer]::Ordinal))
            Write-Result "$kind SDK-only to IIS exclusion — $($lost.Count) missing completion names."
            if ($lost.Count) { $lost | Select-Object -First 10; Add-Finding "Recovery lost completions on $kind" }
        }
        foreach ($set in 'types','exports') {
            $old = [string[]](Get-Content "$env:RUNNER_TEMP/control-reports/bounded.json.$set")
            $new = [string[]](Get-Content "$env:RUNNER_TEMP/candidate-reports/bounded.json.$set")
            $removed = @([Linq.Enumerable]::Except($old,$new,[StringComparer]::Ordinal))
            $added = @([Linq.Enumerable]::Except($new,$old,[StringComparer]::Ordinal))
            Write-Result "SDK-only $set — $($old.Count) vs $($new.Count) entries, $($removed.Count) names removed, $($added.Count) added."
            $removed | Select-Object -First 25 | ForEach-Object { Write-Host "Removed $set $_" }
            $added | Select-Object -First 25 | ForEach-Object { Write-Host "Added $set $_" }
            if ($set -eq 'exports' -and $removed.Count) { Add-Finding 'Public SMA types removed' }
        }
    }
}
if ($problems.Count) { throw ($problems -join [Environment]::NewLine) }
