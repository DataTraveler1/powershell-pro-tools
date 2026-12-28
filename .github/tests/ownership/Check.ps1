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
$index = 0
foreach ($template in $templates) {
    $code = Get-Content -LiteralPath $template.FullName -Raw
    $method = [regex]::Match($code, '(?ms)^        private static void DeleteModuleDirectory.*?^        }').Value
    $staging = [regex]::Match($code, '(?ms)^ +var moduleZip = .*?AddValueToPathEnvVar\(modulePath\);\s+}').Value
    $write = [regex]::Match($code, '(?ms)^        public static bool WriteResourceToFile.*?^        }').Value
    if (!$method -or !$staging -or !$write) { throw 'Template shape changed' }
    $staging = $staging.Replace('var modulePath =', 'modulePath =')
    $type = "Observation$index"
    # Compile the methods against an in-memory directory double. No host or script is run.
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Threading;
public static class $type {
    static class Directory {
        public static int Calls;
        public static bool Exists(string _) { return true; }
        public static void Delete(string _, bool recurse) { if (recurse) Calls++; }
    }
    static void AddValueToPathEnvVar(string path) { throw new Exception("Unexpected resource"); }
    $method
    $write
    public static int Observe() {
        string modulePath;
        $staging
        DeleteModuleDirectory("fixture");
        return Directory.Calls;
    }
}
"@
    $before = @(Get-ChildItem -LiteralPath $temp.FullName -File).Count
    $calls = ($type -as [type])::Observe()
    $after = @(Get-ChildItem -LiteralPath $temp.FullName -File).Count
    Assert-Observed ($calls -eq 1 -and $after -eq ($before + 1)) "template $index, unscoped cleanup request and unused temp file"
    $index++
}

$assembly = [Reflection.Assembly]::LoadFrom("$pack/bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll")
$flags = [Reflection.BindingFlags]'NonPublic, Static'
$tool = $assembly.GetType('PowerShellToolsPro.Packager.Obfuscator', $true)
$makeConfig = $tool.GetMethod('MakeConfigurationFile', $flags)
$paths = foreach ($name in 'first','second') {
    $assemblyPath = [IO.Path]::Combine($temp.FullName, "$name/sample.exe")
    $config = $makeConfig.Invoke($null, [object[]]@($assemblyPath.PSObject.BaseObject))
    ([xml](Get-Content -LiteralPath $config -Raw)).Obfuscator.Var | Where-Object name -eq 'OutPath' | ForEach-Object value
}
Assert-Observed ($paths.Count -eq 2 -and $paths[0] -eq $paths[1]) 'same-name tool outputs share a directory'
$update = $assembly.GetType('PowerShellToolsPro.Packager.UpdateHostStage', $true)
$versionMissing = $false
try { $null = $update.GetMethod('GetVersion', $flags).Invoke($null, @()) }
catch { $versionMissing = $_.Exception.GetBaseException() -is [IO.FileNotFoundException] }
Assert-Observed $versionMissing 'alternate host resource lookup failed'
Assert-Observed ($assembly.GetManifestResourceNames() -ccontains 'PowerShellToolsPro.Packager.poshtools.version.txt') 'version resource present'

# Isolate the transfer routine from version lookup, the network and real caches.
$code = Get-Content -LiteralPath "$pack/UpdateHostStage.cs" -Raw
$transfer = [regex]::Match($code, '(?ms)^        private async Task DownloadHostAsync.*?^        }').Value
$transfer = $transfer.Replace('private async', 'public async').Replace('Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)', 'Path.GetTempPath()')
if (!$transfer -or $transfer.Contains('Environment.GetFolderPath')) { throw 'Unexpected transfer body' }
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.IO.Compression;
using System.Threading.Tasks;
public class Transfer {
    string GetVersion() { return "fixture"; }
    public string Error;
    void WriteErrorMessage(string message) { Error = message; }
    Task DownloadFileAsync(string url, string path) { throw new IOException("Controlled failure"); }
    static class File {
        public static int Calls;
        public static bool Exists(string _) { return true; }
        public static void Delete(string _) { Calls++; }
    }
    $transfer
    public int Requests() { return File.Calls; }
}
"@
$probe = [Transfer]::new()
$probe.DownloadHostAsync().GetAwaiter().GetResult()
Assert-Observed ($probe.Error -match 'Controlled failure' -and $probe.Requests() -eq 1) 'cleanup requested after failed transfer'
Assert-Observed (Test-Path -LiteralPath "$env:TEMP/IronmanPowerShellHost/fixture") 'incomplete cache directory survives failed transfer'

# Stop at the first directory creation. No actual publish, file deletion or installation.
$observations = [Collections.Generic.List[string]]::new()
function Import-Module { param($Name, $RequiredVersion, [switch]$PassThru, $ErrorAction) 'fixture' }
function Install-Module { throw 'Unexpected install' }
function dotnet { $global:LASTEXITCODE = 17 }
function Remove-Item { $observations.Add('remove') }
function New-Item { throw 'Reached directory creation' }
$original = Get-Location
try { & "$pack/../PowerShellToolsPro.Cmdlets/build.ps1" -OutputDirectory $temp.FullName }
catch { if ($_.Exception.Message -ne 'Reached directory creation') { throw } }
finally { if ((Get-Location).Path -ne $original.Path) { Pop-Location } }
$global:LASTEXITCODE = 0
Assert-Observed ($observations.Count -eq 1 -and $observations[0] -eq 'remove') 'output cleanup requested even after failed publish'
