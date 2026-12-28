param([switch] $Protect)
$ErrorActionPreference='Stop'
$root = [IO.Directory]::CreateDirectory([IO.Path]::Combine($env:RUNNER_TEMP,'replacement-observation'))
$source = Get-Content "$env:RUNNER_TEMP/product/PowerShellToolsPro.Packager/Hosts/ModuleDirectory.cs" -Raw
if (!$source.Contains('File.Delete(path);')) { throw 'Missing file cleanup hook' }
$source = $source.Replace('File.Delete(path);', 'Requests.Add(path);')
$source = $source.Replace('private bool disposed;', 'private bool disposed; public static readonly List<string> Requests = new List<string>();')
$source = $source.Replace('internal sealed class ModuleDirectory','public sealed class ModuleDirectory').Replace('internal void Extract(Stream','public void Extract(Stream')
if ($source.Contains('File.Delete(')) { throw 'Unexpected file deletion' }
Add-Type -TypeDefinition $source
$data = [IO.MemoryStream]::new()
$zip = [IO.Compression.ZipArchive]::new($data,'Create',$true)
foreach ($name in 'module/original.txt','module/changed.txt') {
    $entry = $zip.CreateEntry($name)
    $writer = [IO.StreamWriter]::new($entry.Open())
    $writer.Write('original')
    $writer.Dispose()
}
$zip.Dispose()
$data.Position = 0
$stage = [PowerShellToolsPro.Packager.ConsoleHost.ModuleDirectory]::new()
try {
    $stage.Extract($data,$root.FullName)
    $changed = [IO.Path]::Combine($stage.Location, 'module','changed.txt')
    $initial = [IO.File]::GetLastWriteTimeUtc($changed)
    $sourcePath = Join-Path $root.FullName 'replacement.txt'
    [IO.File]::WriteAllText($sourcePath, 'modified')
    [IO.File]::SetLastWriteTimeUtc($sourcePath, $initial)
    [IO.File]::Move($sourcePath,$changed,$true)
    [IO.File]::WriteAllText([IO.Path]::Combine($stage.Location,'module','unrelated.txt'),'other')
} finally { $data.Dispose(); $stage.Dispose() }
$requests = @([PowerShellToolsPro.Packager.ConsoleHost.ModuleDirectory]::Requests | ForEach-Object { [IO.Path]::GetFileName($_) })
"Recorded cleanup requests: $($requests -join ', ')"
if ('original.txt' -notin $requests -or 'unrelated.txt' -in $requests -or
    $Protect.IsPresent -eq ('changed.txt' -in $requests)) { throw 'Unexpected staging requests' }
if ([IO.File]::ReadAllText($changed) -ne 'modified') { throw 'Unexpected fixture mutation' }
