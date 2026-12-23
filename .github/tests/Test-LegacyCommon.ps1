param([ValidateSet('control','candidate','compare')][string]$Label)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$results = "$env:RUNNER_TEMP/$Label-common.txt"
if ($Label -eq 'compare') {
    foreach ($item in 'common','dependents') {
        $a = Get-Content "$env:RUNNER_TEMP/control-$item.txt"
        $b = Get-Content "$env:RUNNER_TEMP/candidate-$item.txt"
        if (!$a -or !$b) { throw "No $item evidence to compare" }
        $delta = Compare-Object $a $b
        if ($delta) { $delta | Format-Table -AutoSize -Wrap; throw "Inspect $item discrepancies" }
        Write-Host "Matched $($a.Count) $item records."
    }
    exit 0
}

$project = 'PowershellTools.Common/PowershellTools.Common.csproj'
$props = @('-nologo','-p:Configuration=Release','-p:Platform=AnyCPU','-p:DeployExtension=false')
$expected = $Label -eq 'control'
msbuild $project @props -t:Restore -verbosity:minimal
$items = (msbuild $project @props '-getItem:Compile,Reference,EmbeddedResource,ProjectReference,PackageReference' | Out-String | ConvertFrom-Json).Items
if (('log4net' -in $items.PackageReference.Identity) -ne $expected) { throw 'Unexpected evaluated log4net reference' }
foreach ($kind in 'Compile','EmbeddedResource','ProjectReference','PackageReference','Reference') {
    foreach ($item in $items.$kind) {
        $name = "$kind $($item.Identity) $($item.Version)".Replace($pwd.Path,'<root>')
        Write-Host $name
        if ($item.Identity -ne 'log4net') { $name | Add-Content $results }
    }
}
$assets = Get-Content PowershellTools.Common/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
$names = $assets.libraries.Keys
$logging = @($names -match '^log4net/')
Write-Host "Resolved $($names.Count) assets. Logging: $logging"
if (('log4net/3.3.0' -in $logging) -ne $expected -or (!$expected -and $logging.Count)) { throw 'Unexpected resolved log4net' }
$names | Where-Object { $_ -notmatch '^log4net/' } | ForEach-Object { "asset $_" } | Add-Content $results
msbuild $project @props -t:Build -verbosity:minimal

$target = (msbuild $project @props '-getProperty:TargetPath' | Select-Object -Last 1).Trim()
if (!(Test-Path $target)) { throw "Missing $target" }
Write-Host "Inspecting $target"
$outDir = Split-Path $target
Get-ChildItem $outDir -File | Select-Object Name, Length | Format-Table -AutoSize
if (!(Test-Path "$outDir/Common.dll")) { throw 'Missing Common project output' }
if (!$expected -and (Test-Path "$outDir/log4net.dll")) { throw 'Logging DLL unexpectedly copied' }
$assy = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($target))
$refs = @($assy.GetReferencedAssemblies().FullName)
if ($refs -match '^log4net,') { throw "Assembly references log4net" }
$resources = @($assy.GetManifestResourceNames())
if (!$refs.Count -or !$resources.Count) { throw 'Expected assembly references and resources' }
$metadata = @(
    "Assembly $($assy.FullName)"
    foreach ($ref in $refs) { "Uses $ref" }
    foreach ($type in $assy.GetTypes()) { "Type $($type.FullName)" }
    foreach ($name in $resources) {
        $stream = $assy.GetManifestResourceStream($name)
        try { "Resource $name $((Get-FileHash -InputStream $stream).Hash)" } finally { $stream.Dispose() }
    }
    foreach ($file in Get-ChildItem $outDir -File | Where-Object Name -ne 'log4net.dll') { "File $($file.Name)" }
)
$metadata | Where-Object { $_ -notlike 'File *' } | ForEach-Object { Write-Host $_ }
$metadata | Add-Content $results

# Some dependent projects also have missing inputs. Preserve stage and diagnostic for each project.
$PSNativeCommandUseErrorActionPreference = $false
$dependents = @(git grep -li 'PowershellTools.Common\\PowerShellTools.Common.csproj' -- '*.csproj')
if ($dependents.Count -ne 6) { throw "Expected six dependents, found $($dependents.Count)" }
foreach ($consumer in $dependents) {
    $manifest = Join-Path (Split-Path $consumer) 'packages.config'
    if (Test-Path $manifest) {
        nuget restore $manifest -PackagesDirectory .\packages -NonInteractive -Verbosity quiet
        if ($LASTEXITCODE) { throw "NuGet restore failed for $consumer" }
    }
    $log = @(msbuild $consumer @props -restore -t:Build -verbosity:minimal 2>&1)
    $code = $LASTEXITCODE
    $errors = @($log | Where-Object { $_ -match 'error ' })
    $first = "$($errors | Select-Object -First 1)".Replace($pwd.Path, '<root>')
    $record = "$consumer exit=$code $first"
    Write-Host $record
    if ($code) { Write-Warning "Dependent build unavailable: $consumer" }
    if ($errors -match 'log4net') { throw "Unexpected log4net error in $consumer" }
    $record | Add-Content "$env:RUNNER_TEMP/$Label-dependents.txt"
}
exit 0
