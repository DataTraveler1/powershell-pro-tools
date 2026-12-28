$ErrorActionPreference = 'Stop'
$pack = "$env:RUNNER_TEMP/product/PowerShellToolsPro.Packager"
$temp = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N')))
$env:TEMP = $env:TMP = $temp.FullName
if ([IO.Path]::GetTempPath().TrimEnd('\') -ne $temp.FullName) { throw 'Unexpected temp path' }

function Assert-Observed($condition, $description) {
    if (!$condition) { throw "Unexpected observation: $description" }
    Write-Host "Observed: $description"
}

$templates = @(Get-ChildItem "$pack/Hosts/Console/*.cs","$pack/Hosts/Service/*.cs")
Assert-Observed ($templates.Count -eq 7) 'seven host templates'
foreach ($file in $templates) {
    $template = Get-Content -LiteralPath $file.FullName -Raw
    if ($template -match 'Directory.Delete|GetTempFileName|CleanupArgument' -or
        $template -notmatch 'modules.Extract' -or $template -notmatch 'modules.Dispose') {
        throw "Unexpected template ownership: $($file.Name)"
    }
}
$assembly = [Reflection.Assembly]::LoadFrom("$pack/bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll")
$fixture = New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP 'packaging-fixtures')
$module = New-Item -ItemType Directory -Path "$fixture/EmbeddedFixture"
$source = Join-Path $fixture 'Application.ps1'
$env:PPT_REPORT = $fixture.FullName
Set-Content -LiteralPath "$module/EmbeddedFixture.psm1" -Value 'function Get-Fixture { "embedded" }'
Set-Content -LiteralPath $source -Value @'
$ErrorActionPreference = 'Stop'
try {
[IO.File]::WriteAllText("$env:PPT_REPORT\$PID.started", $env:PSModulePath)
Import-Module EmbeddedFixture -ErrorAction Stop
$location = (Get-Module EmbeddedFixture).ModuleBase
if ($env:PPT_RETAIN) { [IO.File]::WriteAllText("$location\other.txt", 'preserve') }
if ($env:PPT_REPLACE) { [IO.File]::WriteAllText("$location\EmbeddedFixture.psm1", 'changed by the application') }
[IO.File]::WriteAllText("$env:PPT_REPORT\$PID.txt", (Get-Fixture) + '|' + $location)
} catch {
    [IO.File]::WriteAllText("$env:PPT_REPORT\$PID.error", $_.Exception.ToString())
    throw
}
'@
function New-FixtureHost([string]$Name, [switch]$Empty, [switch]$Service, [switch]$Core) {
    $dest = Join-Path $fixture $Name
    $compiler = [PowerShellToolsPro.Packager.Compiler]::new()
    $compiler.add_BuildOutput({ param($sender, $line) if ($line -match 'error |Failed to build') { Write-Host $line } })
    $stage = [PowerShellToolsPro.Packager.StageResult]::new($source, $true)
    $config = [PowerShellToolsPro.Packager.Config.PackageConfig]::new()
    $config.DotNetVersion = 'net472'
    if ($Service) { $config.PackageType = 'Service'; $config.ServiceName = 'Probe'; $config.ServiceDisplayName = 'Probe' }
    if ($Core) { $config.DotNetVersion = 'net11.0'; $config.PowerShellVersion = '7.7.1' }
    if (!$Empty) {
        $entry = [PowerShellToolsPro.Packager.ModuleInfo]::new()
        $entry.Name = 'EmbeddedFixture'
        $entry.ModuleBase = $module.FullName
        $list = [Collections.Generic.List[PowerShellToolsPro.Packager.ModuleInfo]]::new()
        $list.Add($entry)
        $stage.Data['Modules'] = $list
    }
    $exe = $compiler.BuildSingleFileExecutable($stage, $dest, $config, $source)
    Assert-Observed (Test-Path -LiteralPath $exe -PathType Leaf) "compiled $Name"
    return $exe
}
function Start-Fixture([string]$Executable) {
    $folder = Split-Path $Executable
    $id = [guid]::NewGuid().ToString('N')
    Start-Process -FilePath $Executable -WindowStyle Hidden -WorkingDirectory $folder -PassThru -RedirectStandardError "$folder/$id.err" -RedirectStandardOutput "$folder/$id.out"
}
function Read-Fixture($Process) {
    if (!$Process.WaitForExit(60000)) { $Process.Kill($true); throw 'Fixture deadline' }
    $record = Join-Path $fixture "$($Process.Id).txt"
    if ($Process.ExitCode -ne 0 -or !(Test-Path -LiteralPath $record)) {
        Get-ChildItem -LiteralPath $fixture -Recurse -File | Where-Object Extension -in '.err','.error','.out','.started','.txt' | ForEach-Object {
            Write-Host $_.Name
            Get-Content -LiteralPath $_.FullName -TotalCount 8 | Write-Host
        }
        Write-Host "Check marker: $record"
        throw "Fixture exit $($Process.ExitCode)"
    }
    $status,$location = (Get-Content -LiteralPath $record -Raw).Split('|')
    Write-Host "Resolved module directory $location"
    Assert-Observed ($status -eq 'embedded' -and $location.StartsWith($temp.FullName + '\',[StringComparison]::OrdinalIgnoreCase)) 'module loaded from isolated temp'
    return $location
}
$exe = New-FixtureHost 'framework'
$one = Start-Fixture $exe
$two = Start-Fixture $exe
$left = Read-Fixture $one
$right = Read-Fixture $two
Assert-Observed ($left -ne $right -and !(Test-Path (Split-Path $left)) -and !(Test-Path (Split-Path $right))) 'independent host cleanup'
$env:PPT_RETAIN = 'yes'
$third = Read-Fixture (Start-Fixture $exe)
$env:PPT_RETAIN = $null
Assert-Observed ((Get-Content -LiteralPath "$third/other.txt" -Raw) -eq 'preserve' -and !(Test-Path "$third/EmbeddedFixture.psm1")) 'unowned bystander preserved'
$env:PPT_REPLACE = 'yes'
$replacement = Read-Fixture (Start-Fixture $exe)
$env:PPT_REPLACE = $null
Assert-Observed ([IO.File]::ReadAllText("$replacement/EmbeddedFixture.psm1") -eq 'changed by the application') 'modified module survived application exit'
$empty = New-FixtureHost 'empty' -Empty
$program = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($empty))
$loader = $program.GetType('PowerShellToolsPro.Packager.ConsoleHost.ModuleDirectory', $true)
$instance = [Activator]::CreateInstance($loader, $true)
$before = @(Get-ChildItem -LiteralPath $temp.FullName).Count
$instance.Extract('absent')
$instance.Dispose()
Assert-Observed (!$instance.Location -and $before -eq @(Get-ChildItem -LiteralPath $temp.FullName).Count) 'absent modules create no file or directory'
$program = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
$loader = $program.GetType('PowerShellToolsPro.Packager.ConsoleHost.ModuleDirectory', $true)
$resource = $program.GetManifestResourceNames() | Where-Object { $_ -like '*.Modules.zip' }
$instance = [Activator]::CreateInstance($loader, $true)
$stopped = $false
try {
    $instance.Extract($resource)
    $stage = $instance.Location
    if (!(Test-Path "$stage/EmbeddedFixture/EmbeddedFixture.psm1")) { throw 'Missing module' }
    throw [OperationCanceledException]::new('fixture')
} catch [OperationCanceledException] { $stopped = $true }
finally { $instance.Dispose() }
Assert-Observed ($stopped -and !(Test-Path -LiteralPath $stage)) 'cancellation retains original error and clears staged files'
$null = New-FixtureHost 'service' -Service
$env:DOTNET_BUNDLE_EXTRACT_BASE_DIR = Join-Path $env:RUNNER_TEMP 'extract-native'
$coreExe = New-FixtureHost 'core' -Core
$child = Start-Fixture $coreExe
if (!$child.WaitForExit(60000)) { $child.Kill($true); throw 'Core host deadline' }
if ($child.ExitCode -eq 0) {
    $corePath = Read-Fixture $child
    Assert-Observed (!(Test-Path -LiteralPath "$corePath/EmbeddedFixture.psm1")) 'core fixture module removed'
} else {
    # A machine that rejects unsigned script modules should still clean the owned files.
    $diagnostic = Get-Content "$fixture/$($child.Id).error" -Raw
    $root = (Get-Content "$fixture/$($child.Id).started" -Raw).Split(';') | Where-Object { $_.StartsWith($temp.FullName+'\') }
    Assert-Observed ($diagnostic -match 'PSSecurityException.*EmbeddedFixture.psm1.*running scripts is disabled' -and
        $root -and !(Test-Path -LiteralPath $root)) 'policy denied script module and staging was cleaned'
}
Set-Content -LiteralPath $source -Value @'
$ErrorActionPreference = 'Stop'
$root = @($env:PSModulePath.Split(';') | Where-Object { $_.StartsWith($env:TEMP+'\',[StringComparison]::OrdinalIgnoreCase) })
if ($root.Count -ne 1) { throw "Expected one module stage, got $($root.Count)" }
$location = [IO.Path]::Combine($root[0], 'Microsoft.PowerShell.Utility')
$manifest = [IO.Path]::Combine($location, 'Microsoft.PowerShell.Utility.psd1')
if (![IO.File]::Exists($manifest)) { throw "Missing staged manifest $manifest" }
# For a binary module ModuleBase can be the .NET bundle's DLL directory.
$m = Import-Module $manifest -ErrorAction Stop -PassThru -Force
if ($m.Name -ne 'Microsoft.PowerShell.Utility') { throw "Unexpected module $($m.Name)" }
if ((ConvertTo-Json @{value=21}) -notmatch '21') { throw 'Missing function' }
[IO.File]::WriteAllText("$env:PPT_REPORT\$PID.txt", 'embedded|' + $location)
'@
$utility = New-FixtureHost 'utility' -Core -Empty
$location = Read-Fixture (Start-Fixture $utility)
Assert-Observed (!(Test-Path -LiteralPath $location)) 'staged utility manifest imported and cleanup completed'
