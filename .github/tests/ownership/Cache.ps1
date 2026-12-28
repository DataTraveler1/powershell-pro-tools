$ErrorActionPreference = 'Stop'
$pack = "$env:RUNNER_TEMP/product/PowerShellToolsPro.Packager"
$assembly = [Reflection.Assembly]::LoadFrom("$pack/bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll")
$update = $assembly.GetType('PowerShellToolsPro.Packager.UpdateHostStage', $true)
$stage = $update.GetMethod('StageHost', [Reflection.BindingFlags]'NonPublic, Static')
$workspace = [IO.Directory]::CreateDirectory([IO.Path]::Combine($env:RUNNER_TEMP,'cache-probe'))
$target = [IO.Path]::Combine($workspace.FullName,'hosts','fixture')
$sentinel = [IO.Path]::Combine($workspace.FullName,'other.zip')
[IO.File]::WriteAllText($sentinel, 'original')
function Invoke-Stage([string]$Name, [string]$Message) {
    $data = [IO.MemoryStream]::new()
    try {
        $zip = [IO.Compression.ZipArchive]::new($data,'Create',$true)
        $item = $zip.CreateEntry($Name)
        $writer = [IO.StreamWriter]::new($item.Open())
        $writer.Write($Message)
        $writer.Dispose()
        $zip.Dispose()
        $data.Position = 0
        $stage.Invoke($null, [object[]]@($data, $target))
    } finally { $data.Dispose() }
}
$failed = $false
try { Invoke-Stage 'missing.txt' 'fixture' } catch { $failed = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
if (!$failed -or (Test-Path -LiteralPath $target) -or @(Get-ChildItem $workspace.FullName).Count -ne 1) { throw 'Incomplete staging survived' }
Invoke-Stage 'IronmanPowerShellHost.exe' 'plain text fixture'
$failed = $false
try { Invoke-Stage 'IronmanPowerShellHost.exe' 'other content' } catch { $failed = $_.Exception.GetBaseException() -is [IO.IOException] }
if (!$failed -or [IO.File]::ReadAllText($sentinel) -ne 'original' -or
    [IO.File]::ReadAllText("$target/IronmanPowerShellHost.exe") -ne 'plain text fixture' -or
    @(Get-ChildItem $workspace.FullName).Count -ne 2) { throw 'Invalid cache handling' }
$process = [PowerShellToolsPro.Packager.PackageProcess]::new()
$process.Config.Package.Host = 'IronmanPowerShellHost'
$selector = [PowerShellToolsPro.Packager.UpdateHostStage]::new()
if ($selector.ShouldExecute($process,$null)) { throw 'Ran on disabled packaging' }
$process.PackAsExecutable = $true
if (!$selector.ShouldExecute($process,$null)) { throw 'Skipped enabled packaging' }
Write-Host 'Offline staging passed missing output, retry, competing destination, bystander and stage selection'
