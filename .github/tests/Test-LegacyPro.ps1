param([ValidateSet('control','candidate','compare')][string]$Label)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$results = "$env:RUNNER_TEMP/$Label-pro.txt"
if ($Label -eq 'compare') {
    $left = Get-Content "$env:RUNNER_TEMP/control-pro.txt"
    $right = Get-Content "$env:RUNNER_TEMP/candidate-pro.txt"
    if (!$left -or !$right) { throw 'Missing project evaluation' }
    $delta = Compare-Object $left $right
    if ($delta) { $delta | Format-Table -AutoSize; throw 'Inspect differences' }
    Write-Host "Matched $($left.Count) evaluation records (excluding log4net)."
    if ($right -match '^missing |^blocked ') { Write-Warning 'Missing inputs or failed build: partial evidence only.' }
    exit 0
}
$project = 'PowerShellToolsPro/PowerShellToolsPro.csproj'
$props = @('-nologo','-p:Configuration=Release','-p:Platform=AnyCPU','-p:DeployExtension=false','-p:SignAssembly=false','-p:DelaySign=false')
$expected = $Label -eq 'control'
$declaration = ([xml](Get-Content -Raw $project)).Project.ItemGroup.PackageReference | Where-Object Include -eq 'log4net'
if (($declaration.Version -eq '3.3.0') -ne $expected) { throw 'Unexpected declaration' }
[xml]$shared = Get-Content -Raw PowerShellToolsPro.Shared/PowerShellToolsPro.Shared.projitems
$shared.Project.ItemGroup.ChildNodes | ForEach-Object { Write-Host "Shared item $($_.Name) $($_.Include)" }
$missing = @()
foreach ($ref in ([xml](Get-Content -Raw $project)).Project.ItemGroup.ProjectReference) {
    if ($ref.Include -and !(Test-Path -LiteralPath "PowerShellToolsPro/$($ref.Include)")) {
        $missing += $ref.Include
        Write-Warning "Missing project $($ref.Include)"
        "missing $($ref.Include)" | Add-Content $results
    }
}
$failed = $false
function Invoke-LegacyBuild([string]$phase,[string[]]$options) {
    Write-Host "Start $phase"
    $output = @(msbuild $project @props @options -verbosity:minimal 2>&1)
    $code = $LASTEXITCODE
    $output | Where-Object { $_ -match 'error |not found|does not exist|log4net' } | Select-Object -First 20 | ForEach-Object { Write-Host $_ }
    Write-Host "$phase exit=$code"
    if ($code) {
        $script:failed = $true
        $first = $output | Where-Object { $_ -match 'error ' } | Select-Object -First 1
        $first = "$first".Replace($pwd.Path, '<root>')
        "blocked $phase $code $first" | Add-Content $results
    } else {
        "passed $phase" | Add-Content $results
    }
}
Invoke-LegacyBuild 'restore' @('-t:Restore')
Invoke-LegacyBuild 'build' @('-t:Build')
$inspect = '-getItem:ProjectReference,PackageReference,Compile,Reference,EmbeddedResource'
$eval = msbuild $project @props $inspect
if ($LASTEXITCODE) {
    # A standalone MSBuild may not set the VS 2022 VSSDK path. Use the installed SDK for a supplemental probe.
    $install = .\Build\vswhere.exe -latest -property installationPath
    $sdk = Get-ChildItem "$install/MSBuild/Microsoft/VisualStudio" -Filter 'Microsoft.VsSDK.targets' -Recurse | Select-Object -First 1
    if (!$sdk) { throw 'Cannot find VS SDK targets' }
    Write-Host "Supplemental probe with $($sdk.FullName)"
    $props += "-p:VsSDKInstall=$($sdk.DirectoryName)"
    $eval = msbuild $project @props $inspect
    if ($LASTEXITCODE) { $eval; throw 'MSBuild evaluation failed' }
    Invoke-LegacyBuild 'restore-with-sdk-path' @('-t:Restore')
    Invoke-LegacyBuild 'build-with-sdk-path' @('-t:Build')
}
$items = ($eval -join [Environment]::NewLine | ConvertFrom-Json).Items
foreach ($kind in 'ProjectReference','PackageReference','Compile','Reference','EmbeddedResource') {
    foreach ($item in $items.$kind) {
        $name = "$kind $($item.Identity) $($item.Version)".Replace($pwd.Path, '<root>')
        Write-Host $name
        if ($item.Identity -ne 'log4net') { $name | Add-Content $results }
    }
}
if (('log4net' -in $items.PackageReference.Identity) -ne $expected) { throw 'Unexpected evaluated log4net reference' }
$assetsPath = 'PowerShellToolsPro/obj/project.assets.json'
if (!(Test-Path $assetsPath)) { Invoke-LegacyBuild 'project-only-restore' @('-t:Restore','-p:RestoreRecursive=false') }
if (Test-Path $assetsPath) {
    $assets = Get-Content $assetsPath -Raw | ConvertFrom-Json -AsHashtable
    $names = $assets.libraries.Keys
    $logging = @($names -match '^log4net/')
    Write-Host "Resolved $($names.Count) assets. Logging: $logging"
    if (('log4net/3.3.0' -in $logging) -ne $expected -or (!$expected -and $logging.Count)) { throw 'Unexpected resolved log4net' }
    $names | Where-Object { $_ -notmatch '^log4net/' } | ForEach-Object { "asset $_" } | Add-Content $results
} else {
    'blocked assets' | Add-Content $results
    $failed = $true
}
# The VSSDK can fail after compilation. Check the actual output from this attempt without altering the build.
$binaries = @(Get-ChildItem -Path PowerShellToolsPro/obj -Recurse -File -Filter 'PowerShellToolsPro.dll' | Where-Object { $_.Directory.Name -eq 'Release' })
if ($binaries.Count -ne 1) { throw "Expected one intermediate assembly, got $($binaries.Count)" }
$binary = $binaries[0]
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($binary.FullName))
$refs = @($assembly.GetReferencedAssemblies().FullName)
if ($refs -match '^log4net,') { throw 'Unexpected assembly reference to log4net' }
$types = @($assembly.GetTypes())
$resources = @($assembly.GetManifestResourceNames())
$info = @(
    "Intermediate $($assembly.FullName), $($binary.Length) bytes"
    "Metadata references=$($refs.Count) types=$($types.Count) resources=$($resources.Count)"
    foreach ($ref in $refs) { "Reference $ref" }
    foreach ($type in $types) { "Type $($type.FullName)" }
    foreach ($resource in $resources) { "Resource $resource" }
)
$info | ForEach-Object { Write-Host $_ }
$info | Add-Content $results
if ($missing.Count -or $failed) { throw 'Standalone legacy Pro validation incomplete. See the missing inputs and failing stages above.' }
