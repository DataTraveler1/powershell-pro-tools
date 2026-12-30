$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:FIXTURE -ne (Join-Path $env:RUNNER_TEMP 'files08')) {throw 'Fixture scope'}
$packager = (Resolve-Path './PowerShellToolsPro.Packager').Path
$null = [Reflection.Assembly]::LoadFrom((Join-Path $packager 'bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll'))
$folder = $env:FIXTURE
$source = Join-Path $folder 'Probe.ps1'
$module = (New-Item -ItemType Directory -Path (Join-Path $folder 'EmbeddedSample')).FullName
$moduleText = "function Get-LocalSample { 'fixture' }"
[IO.File]::WriteAllText((Join-Path $module 'EmbeddedSample.psm1'),$moduleText)
[IO.File]::WriteAllText($source,"'synthetic sample'")
$stage = [PowerShellToolsPro.Packager.StageResult]::new($source,$true)
$entry = [PowerShellToolsPro.Packager.ModuleInfo]::new()
$entry.Name = 'EmbeddedSample'
$entry.ModuleBase = $module
$items = [Collections.Generic.List[PowerShellToolsPro.Packager.ModuleInfo]]::new()
$items.Add($entry)
$stage.Data['Modules'] = $items
$config = [PowerShellToolsPro.Packager.Config.PackageConfig]::new()
$config.DotNetVersion = 'net472'
$config.PackageType = 'Service'
$config.ServiceName = $config.ServiceDisplayName = 'Probe'
$compiler = [PowerShellToolsPro.Packager.Compiler]::new()
$compiler.add_BuildOutput({param($sender,$message) if ($message -match 'error [A-Z]+[0-9]+') {Write-Host $message}})
$path = $compiler.BuildSingleFileExecutable($stage,(Join-Path $folder 'build'),$config,$source)

# Only exercise the real embedded ModuleDirectory. Never call Main, construct
# a Service, register an event source or interact with the service manager.
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($path))
$type = $assembly.GetType('PowerShellToolsPro.Packager.ConsoleHost.ModuleDirectory',$true)
$resource = @($assembly.GetManifestResourceNames() | Where-Object {$_ -like '*.Modules.zip'})
if ($resource.Count -ne 1) {throw 'Embedded modules missing'}
$extraction = (New-Item -ItemType Directory -Path (Join-Path $folder 'extract')).FullName
$env:TEMP = $env:TMP = $extraction
if ([IO.Path]::GetTempPath().TrimEnd('\') -ne $extraction) {throw 'Location mismatch'}
$results = [Collections.Generic.List[object]]::new()
foreach ($case in 'unchanged','modified','locked','additional') {
    $instance = [Activator]::CreateInstance($type,$true)
    $instance.Extract($resource[0])
    $directory = $instance.Location
    if ((Split-Path $directory) -ne $extraction) {throw 'Unexpected extraction path'}
    $file = Join-Path $directory 'EmbeddedSample/EmbeddedSample.psm1'
    $extra = Join-Path $directory 'EmbeddedSample/extra.txt'
    if ([IO.File]::ReadAllText($file) -ne $moduleText) {throw 'Unexpected module content'}
    $held=$null
    try {
        switch ($case) {
            'modified' { [IO.File]::WriteAllText($file,'revision') }
            'locked' { $held = [IO.File]::Open($file,'Open','Read','None') }
            'additional' { [IO.File]::WriteAllText($extra,'separate item') }
        }
        $instance.Dispose()
    } finally { if ($held) { $held.Dispose() } }
    $first = [IO.File]::Exists($file)
    $instance.Dispose()
    $row = [ordered]@{
        case=$case; extracted=$true; directoryRemains=[IO.Directory]::Exists($directory)
        retainedAfterFirstDispose=$first; retainedAfterSecondDispose=[IO.File]::Exists($file)
        unrelatedRemains=([IO.File]::Exists($extra) -and [IO.File]::ReadAllText($extra) -eq 'separate item')
        revisedContent=([IO.File]::Exists($file) -and [IO.File]::ReadAllText($file) -eq 'revision')
    }
    $results.Add($row)
    Write-Host ($row | ConvertTo-Json -Compress)
}
# Replace only cleanup with recording doubles for a same-byte replacement.
# Both file and directory removal are recorded, never performed by this double.
$text = Get-Content -Raw -LiteralPath (Join-Path $packager 'Hosts/ModuleDirectory.cs')
$text = $text.Replace('namespace PowerShellToolsPro.Packager.ConsoleHost','namespace SampleRecording')
$text = $text.Replace('internal sealed class ModuleDirectory','public sealed class ModuleDirectory').Replace('internal void Extract(Stream','public void Extract(Stream')
$text = $text.Replace('private bool disposed;', 'private bool disposed; public readonly List<string> Requests = new List<string>();')
$text = $text.Replace('File.Delete(path);','Requests.Add(Path.GetFileName(path));').Replace('Directory.Delete(path);','')
if ($text.Contains('.Delete(') -or !$text.Contains('Requests.Add(')) {throw 'Unexpected cleanup implementation'}
Add-Type -TypeDefinition $text
$stream = $assembly.GetManifestResourceStream($resource[0])
$recording = [SampleRecording.ModuleDirectory]::new()
try { $recording.Extract($stream,$extraction) } finally { $stream.Dispose() }
$oldPath = Join-Path $recording.Location 'EmbeddedSample/EmbeddedSample.psm1'
$oldName = Join-Path $recording.Location 'kept-original.txt'
[IO.File]::Move($oldPath,$oldName)
[IO.File]::Copy($oldName,$oldPath)
$recording.Dispose()
$summary = [ordered]@{
    product=$env:PRODUCT; validation=$env:GITHUB_SHA; executable=(Get-FileHash -LiteralPath $path).Hash
    serviceStarted=$false; realHelper=$results; recordingDoubleRequests=$recording.Requests
    sameBytes= ((Get-FileHash -LiteralPath $oldPath).Hash -eq (Get-FileHash -LiteralPath $oldName).Hash)
}
$summary | ConvertTo-Json -Depth 6 | Tee-Object -FilePath $env:REPORT
if (!$summary.sameBytes -or $results[0].directoryRemains -or !$results[1].revisedContent -or
    !$results[2].retainedAfterFirstDispose -or !$results[3].unrelatedRemains) {throw 'Unexpected preservation results'}
