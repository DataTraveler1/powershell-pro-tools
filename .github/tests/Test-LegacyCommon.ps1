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
foreach ($filename in 'log4net.dll','log4net.pdb') {
    if ((Test-Path "$outDir/$filename") -ne $expected) { throw "Unexpected copy state of $filename" }
}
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
    foreach ($file in Get-ChildItem $outDir -File | Where-Object Name -NotIn 'log4net.dll','log4net.pdb') { "File $($file.Name)" }
)
$metadata | Where-Object { $_ -notlike 'File *' } | ForEach-Object { Write-Host $_ }
$metadata | Add-Content $results
$resourceType = $assy.GetType('PowerShellTools.Common.Resources', $true)
[xml]$resx = Get-Content -Raw PowershellTools.Common/Resources.resx
$count = 0
foreach ($node in $resx.root.data) {
    $value = $resourceType.GetProperty($node.name, [Reflection.BindingFlags]'Static, NonPublic').GetValue($null)
    if (!$value -or $value -cne $node.value) { throw "Resource accessor mismatch for $($node.name)" }
    $count++
}
if ($count -ne 2) { throw 'Expected two resource accessors' }
Write-Host "Matched $count resource accessors to the RESX."
foreach ($lib in 'Serilog.dll','Serilog.Sinks.File.dll','Common.dll') {
    [void][Reflection.Assembly]::LoadFrom((Join-Path $outDir $lib))
}
$marker = "logging-fixture-$Label-$([guid]::NewGuid())"
$logger = [PowerShellTools.Common.Logging.LogManager]::GetLogger('test')
$logger.Info($marker)
[Serilog.Log]::CloseAndFlush()
$logs = Get-ChildItem (Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'PowerShell Tools for Visual Studio') -Filter 'log-*.txt'
if (!($logs | Select-String -SimpleMatch $marker -Quiet)) { throw 'Actual LogManager write missing' }
Write-Host 'Verified LogManager.Info using Serilog.'
foreach ($proj in 'FormDesigner','PowerShellTools.Templates.FormProject','PowerShellToolsPro.Templates.FormItem','PowerShellToolsPro.Templates.WpfItem') {
    nuget restore "$proj/packages.config" -PackagesDirectory .\packages -NonInteractive -Verbosity quiet
}
$ide = .\Build\vswhere.exe -latest -property productPath | Split-Path
$props += "-p:DevEnvDir=$ide"
.\PowerShellTools\prebuild.ps1
dotnet publish -f net472 -c Release .\IronmanPowerShellHost\IronmanPowerShellHost.csproj -verbosity:quiet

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
    $normalized = @($errors | ForEach-Object {
        "$_".Replace($pwd.Path, '<root>') -replace '_[a-z0-9]+_wpftmp\.csproj','_temp_wpftmp.csproj'
    } | Sort-Object -Unique)
    if ($code -ne 0 -and !$normalized.Count) { throw "No diagnostic for $consumer" }
    $normalized | ForEach-Object { "Error $consumer $_" } | Add-Content "$env:RUNNER_TEMP/$Label-dependents.txt"
    $first = $normalized | Select-Object -First 1
    $record = "$consumer exit=$code normalizedErrors=$($normalized.Count) $first"
    Write-Host ($record -replace 'error ','diagnostic ')
    if ($code) { Write-Warning "Dependent build unavailable: $consumer" }
    if ($errors -match 'log4net') { throw "Unexpected log4net error in $consumer" }
    $record | Add-Content "$env:RUNNER_TEMP/$Label-dependents.txt"
}
exit 0
