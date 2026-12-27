$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellToolsPro/PowerShellToolsPro.csproj'
$missing = @('FormDesigner\PSScriptPad.WinForm.csproj', 'Licensing\Licensing.csproj',
             'PowerShellToolsPro.CodeConversion\PowerShellToolsPro.CodeConversion.csproj')
$reports = @{}

function Report([string]$Message) {
    Write-Host $Message
    Add-Content $env:GITHUB_STEP_SUMMARY "- $Message"
}

function Compare-Records([string]$Scope, $Before, $After) {
    $diff = @(Compare-Object -ReferenceObject @($Before) -DifferenceObject @($After) -CaseSensitive)
    if ($diff) {
        $diff | Select-Object -First 12 | Format-List | Out-Host
        throw "Unexpected differences in $Scope"
    }
    Report "Matched $(@($Before).Count) $Scope records."
}

function Get-GraphRecords($Assets, [bool]$Control) {
    $entries = $Assets.libraries
    $log = @($entries.Keys -match '^log4net/')
    if (($Control -and ($log.Count -ne 1 -or $log[0] -ne 'log4net/3.3.0')) -or (!$Control -and $log.Count)) {
        throw 'Unexpected resolved log4net version'
    }
    foreach ($library in $entries.Keys) {
        if ($library -ne 'log4net/3.3.0') { "library $library " + ($entries[$library] | ConvertTo-Json -Depth 40 -Compress) }
    }
    foreach ($target in $Assets.targets.Keys) {
        $graph = $Assets.targets[$target]
        foreach ($key in $graph.Keys) {
            if ($key -eq 'log4net/3.3.0') { continue }
            if ($graph[$key].dependencies -and $graph[$key].dependencies.Contains('log4net')) {
                throw "Dependent package requires log4net: $key"
            }
            "target $target $key " + ($graph[$key] | ConvertTo-Json -Depth 40 -Compress)
        }
    }
    foreach ($framework in $Assets.project.frameworks.Keys) {
        $direct = $Assets.project.frameworks[$framework].dependencies
        if ($direct.Contains('log4net') -ne $Control) { throw "Unexpected direct dependency $framework" }
        foreach ($id in $direct.Keys) {
            if ($id -ne 'log4net') { "direct $framework $id " + ($direct[$id] | ConvertTo-Json -Depth 20 -Compress) }
        }
    }
}

function Read-LegacyProject([string]$Side) {
    $control = $Side -in 'control','upstream'
    $root = $PWD.Path
    $trace = "$env:RUNNER_TEMP/$Side-inputs.txt"
    $props = @('-nologo','-p:Configuration=Release','-p:Platform=AnyCPU',
        '-p:DeployExtension=false','-p:SignAssembly=false','-p:DelaySign=false',
        '-p:Deterministic=true',"-p:PathMap=$root=/_/source",
        "-p:CustomAfterMicrosoftCommonTargets=$PSScriptRoot\Trace-Legacy.targets",
        "-p:C3Trace=$trace")
    $xml = [xml](Get-Content -Raw $project)
    $refs = @($xml.Project.ItemGroup.ProjectReference | Where-Object Include)
    if ($refs.Count -ne 6) { throw 'Unexpected project references' }
    $absent = @($refs | ForEach-Object {
        $full = [IO.Path]::GetFullPath($_.Include, "$root\PowerShellToolsPro")
        if (!(Test-Path -LiteralPath $full)) { [IO.Path]::GetRelativePath($root,$full) }
    })
    Compare-Records "$Side known missing projects" $missing $absent
    Report "$Side missing projects unchanged — $($absent -join ', ')"
    msbuild $project @props -t:Restore -verbosity:quiet | Out-Host
    $assets = Get-Content PowerShellToolsPro/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
    $records = @(Get-GraphRecords $assets $control)
    Report "$Side NuGet restore resolved $($assets.libraries.Count) libraries. Direct log4net present = $control."

    # Keep registration enabled. Only the pre-223 controls should fail.
    $PSNativeCommandUseErrorActionPreference = $false
    $output = @(msbuild $project @props -t:Build -verbosity:minimal 2>&1 | ForEach-Object { [string]$_ })
    $code = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    $errors = @($output | Where-Object { $_ -match ': error (?:\w+|):' -or $_ -match ':\s+error\s*:' })
    $errors | Select-Object -First 12 | ForEach-Object { Write-Host $_ }
    if ($Side -eq 'candidate') {
        if ($code -or $errors.Count -or !(Test-Path bin/Release/PowerShellToolsPro.vsix) -or
            !(Test-Path PowerShellToolsPro/obj/Release/PowerShellToolsPro.pkgdef)) {
            $output | Select-Object -Last 25 | Out-Host
            throw "Expected a successful standalone build, got $code"
        }
        Report 'The integrated project produced its own registration and standalone VSIX.'
    } elseif ($code -ne 1 -or !($errors -match 'CreatePkgDef.*No Visual Studio registration attribute found') -or
        ($errors -notmatch 'Microsoft\.VsSDK\.targets.*: error\s*:') -or ($errors -match 'log4net')) {
        $output | Select-Object -Last 25 | Out-Host
        throw "Unexpected standalone build result $code"
    } else {
        Report "$Side standalone Build FAILED at CreatePkgDef with no Visual Studio registration attribute."
    }
    $errors = @($errors | ForEach-Object { $_ -replace [regex]::Escape($root),'<root>' })

    $inputs = @(Get-Content -LiteralPath $trace | Where-Object { $_ })
    # The only new compiler input in #223 is the existing generator source.
    $generator = "source|$root\PowerShellToolsPro\Templating\PowerShellGenerator.cs"
    if (@($inputs -eq $generator).Count -ne [int]($Side -eq 'candidate')) {
        throw "Unexpected generator input on $Side"
    }
    $inputs = @($inputs -ne $generator)
    $sources = @($inputs -match '^source\|')
    if ($sources.Count -lt 2 -or ($sources -notmatch '(AssemblyInfoCommon|AssemblyVersion|AssemblyAttributes|\.g)\.cs$')) {
        $sources | Out-Host
        throw 'Unexpected compile items in the legacy project'
    }
    $hashes = foreach ($item in $sources) {
        $path = $item.Substring(7)
        "$([IO.Path]::GetFileName($path)) $((Get-FileHash -LiteralPath $path).Hash)"
    }
    $sources | Out-Host
    $logs = @($inputs -match '[\\/]log4net\.(dll|xml|pdb)$')
    $logs | Out-Host
    if (!($inputs -match '^reference\|') -or $control -ne [bool]($logs -match '^reference\|.*log4net\.dll$')) {
        throw 'Unexpected log4net compiler reference'
    }
    # Assert the exact two framework references that disappear with log4net.
    # Prove their origin in the package before comparing everything else.
    $frameworkPattern = '^reference\|.*[\\/]\.NETFramework[\\/]v4\.7\.2[\\/]System\.(Configuration|Web)\.dll$'
    $framework = @($inputs -match $frameworkPattern)
    if ($control) {
        $libPath = ($logs -match '^reference\|.*log4net\.dll$')[0].Substring(10)
        $lib = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($libPath))
        $declared = @($assets.targets.Values | ForEach-Object { $_['log4net/3.3.0'].frameworkAssemblies })
        $dependencies = @($lib.GetReferencedAssemblies().Name)
        Write-Host "log4net NuGet framework assemblies: $declared. DLL references: $dependencies"
        $framework | Out-Host
        if ($framework.Count -ne 2) { throw 'Unexpected baseline framework delta' }
        foreach ($name in 'System.Configuration','System.Web') {
            if ($name -notin ($declared + $dependencies) -or !($framework -like "*\$name.dll")) {
                throw "Framework reference $name is not accounted for"
            }
        }
        Report 'log4net supplies references to System.Configuration and System.Web from .NET Framework 4.7.2.'
    } elseif ($framework.Count -or $logs.Count) { throw 'Unexpected residual package or framework reference' }
    $inputs = @($inputs | Where-Object {
        $_ -notmatch '[\\/]log4net\.(dll|xml|pdb)$' -and $_ -notmatch $frameworkPattern
    } |
        ForEach-Object { $_ -replace [regex]::Escape($root),'<root>' })

    $dll = (Resolve-Path 'PowerShellToolsPro/obj/Release/PowerShellToolsPro.dll').Path
    if ($Side -eq 'candidate') {
        # Generator checks the actual registered type, method IL, manifest and both packaged outputs.
        $reports[$Side] = @{ NuGet=$records; Inputs=$inputs; Sources=$hashes }
        return
    }
    $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
    $references = @($assembly.GetReferencedAssemblies())
    $resources = @($assembly.GetManifestResourceNames())
    if ($assembly.GetTypes().Length -or $references.Count -ne 1 -or $references[0].Name -ne 'mscorlib' -or
        $resources.Count -ne 1 -or $resources[0] -ne '_EmptyResource.resources') { throw 'Legacy output has functional code or unexpected references' }
    $data = $assembly.GetManifestResourceStream($resources[0])
    try { $resourceHash = (Get-FileHash -InputStream $data).Hash } finally { $data.Dispose() }
    $meta = @($assembly.FullName,$references[0].FullName,$resources[0],$resourceHash)
    $hash = (Get-FileHash -LiteralPath $dll).Hash
    Report "$Side intermediate DLL SHA256 $hash. Zero types, one mscorlib reference and one empty resource."
    if (Get-ChildItem -Path ./bin/Release -File -Filter PowerShellToolsPro*.vsix -ErrorAction SilentlyContinue) {
        throw 'Unexpected legacy package produced'
    }
    $reports[$Side] = @{ NuGet=$records; Errors=$errors; Inputs=$inputs; Sources=$hashes; Metadata=$meta; Hash=$hash }
}

$sides = 'control','previous','candidate','upstream'
foreach ($side in $sides) {
    Push-Location "$env:RUNNER_TEMP/$side"
    try { Read-LegacyProject $side }
    catch { Write-Warning "$side $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)" }
    finally { Pop-Location }
}
if ($reports.Count -ne $sides.Count) { throw 'Incomplete legacy evidence' }
# The pre-207 control and previous combined tree share the dependency upgrades.
# For the pristine upstream tree compare the assembly and the exact failure
# while retaining its original transitive dependency graph.
foreach ($scope in 'Sources','Metadata','Errors') {
    Compare-Records "upstream to 29 PRs $scope" $reports.upstream[$scope] $reports.previous[$scope]
}
Report "Upstream and all 29 PRs reproduced the same standalone registration error."
foreach ($scope in 'NuGet','Inputs','Sources','Metadata','Errors') {
    Compare-Records $scope $reports.control[$scope] $reports.previous[$scope]
}
if ($reports.control.Hash -ceq $reports.previous.Hash) {
    Report 'The deterministic intermediate DLLs were byte-for-byte identical.'
} else {
    throw 'Inspect differences in deterministic intermediate binaries'
}
foreach ($scope in 'NuGet','Inputs','Sources') {
    Compare-Records "29 to 30 PRs $scope excluding the new generator item" $reports.previous[$scope] $reports.candidate[$scope]
}
Report 'The 30-PR build preserved the removal of log4net and fixed the standalone registration error.'
foreach ($side in $sides) {
    git -C "$env:RUNNER_TEMP/$side" diff --exit-code HEAD -- PowerShellToolsPro PowerShellToolsPro.Shared
}
