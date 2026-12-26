param([ValidateSet('control','candidate','upstream','compare')][string]$Label)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$results = "$env:RUNNER_TEMP/$Label-common.txt"
if ($Label -eq 'compare') {
    $a = @(Get-Content "$env:RUNNER_TEMP/control-common.txt")
    $b = @(Get-Content "$env:RUNNER_TEMP/candidate-common.txt")
    $upstream = @(Get-Content "$env:RUNNER_TEMP/upstream-common.txt")
    if (!$a.Count -or !$b.Count -or !$upstream.Count) { throw 'No common library evidence to compare' }
    # Json.NET changed in #196. Compare the full inventory against the staged
    # control and compare all non-dependency records against the original base.
    $dependency = '^(asset|File) '
    Compare-Object @($upstream -match $dependency) @($b -match $dependency) -CaseSensitive | Format-Table -AutoSize
    $actual = @($b -notmatch $dependency)
    $delta = Compare-Object @($upstream -notmatch $dependency) $actual -CaseSensitive
    if ($delta) { $delta | Format-Table -AutoSize -Wrap; throw 'Upstream common assembly or build inputs changed' }
    $delta = Compare-Object $a $b -CaseSensitive
    if ($delta) { $delta | Format-Table -AutoSize -Wrap; throw 'Inspect common library discrepancies' }
    $summary = "Matched $($a.Count) direct common library records against the pre-203 control and $($actual.Count) non-dependency records against upstream. The legacy consumer projects were outside this job."
    Write-Host $summary
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary
    return
}

$project = 'PowershellTools.Common/PowershellTools.Common.csproj'
$props = @('-nologo','-p:Configuration=Release','-p:Platform=AnyCPU','-p:DeployExtension=false')
$expected = $Label -ne 'candidate'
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
if (($expected -and ($logging.Count -ne 1 -or $logging[0] -ne 'log4net/3.3.0')) -or (!$expected -and $logging.Count)) {
    throw 'Unexpected resolved log4net'
}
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
