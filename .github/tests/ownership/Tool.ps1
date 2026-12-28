$ErrorActionPreference = 'Stop'
$pack = "$env:RUNNER_TEMP/product/PowerShellToolsPro.Packager"
$assembly = [Reflection.Assembly]::LoadFrom("$pack/bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll")
$workspace = $assembly.GetType('PowerShellToolsPro.Packager.Obfuscator+Workspace',$true)
$temp = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N')))
$env:TEMP = $env:TMP = $temp.FullName
if ([IO.Path]::GetTempPath().TrimEnd('\') -ne $temp.FullName) { throw 'Unexpected temp path' }
$sentinel = [IO.Path]::Combine($temp.FullName, 'sample.exe')
[IO.File]::WriteAllText($sentinel,'unrelated')
$a = [Activator]::CreateInstance($workspace, [object[]]@([IO.Path]::Combine($temp.FullName,'one','sample.exe')))
$b = [Activator]::CreateInstance($workspace, [object[]]@([IO.Path]::Combine($temp.FullName,'two','sample.exe')))
if ($a.Root -eq $b.Root -or $a.OutputPath -eq $b.OutputPath -or $a.ToolPath -eq $b.ToolPath) { throw 'Overlapping tool workspaces' }
foreach ($item in $a,$b) {
    if (!$item.Root.StartsWith($temp.FullName+'\')) { throw 'Invalid root' }
    $xml = [xml](Get-Content -LiteralPath $item.ConfigPath -Raw)
    $path = $xml.Obfuscator.Var | Where-Object name -eq 'OutPath' | ForEach-Object value
    if ($path -ne [IO.Path]::GetDirectoryName($item.OutputPath)) { throw 'Incorrect configured target' }
    [IO.File]::WriteAllText($item.OutputPath, 'fixture')
}
$other = [IO.Path]::Combine($a.Root,'unrelated.txt')
[IO.File]::WriteAllText($other,'bystander')
$a.Dispose()
if ((Test-Path $a.OutputPath) -or !(Test-Path $b.OutputPath) -or [IO.File]::ReadAllText($other) -ne 'bystander') { throw 'Mixed cleanup' }
$b.Dispose()
if ((Test-Path $b.Root) -or [IO.File]::ReadAllText($sentinel) -ne 'unrelated') { throw 'Orphan or lost bystander' }
Write-Host 'Concurrent workspace allocations using same names, config paths and cleanup passed without running external tooling'
