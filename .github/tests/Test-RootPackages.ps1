param([ValidateSet('control','candidate','compare')][string]$Label)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($Label -eq 'compare') {
    foreach ($item in 'packages', 'solution', 'vsix') {
        $a = Get-Content "$env:RUNNER_TEMP/control-$item.txt"
        $b = Get-Content "$env:RUNNER_TEMP/candidate-$item.txt"
        if (!$a -or !$b) { throw "No $item evidence to compare" }
        $delta = Compare-Object $a $b
        if ($delta) { $delta | Format-Table -AutoSize; throw "$item inventory mismatch" }
        Write-Host "Matched $($a.Count) $item records."
    }
    exit 0
}

$expected = @(([xml](Get-Content packages.config -Raw)).packages.package | ForEach-Object { "$($_.id).$($_.version)" })
$logging = 'log4net.2.0.17'
if (($logging -in $expected) -ne ($Label -eq 'control')) { throw 'Unexpected root declaration' }
nuget restore packages.config -PackagesDirectory .\packages -NonInteractive
$restored = @(Get-ChildItem packages -Directory | Select-Object -ExpandProperty Name)
if (Compare-Object $restored $expected) { throw 'Root package list mismatch' }
$files = foreach ($pkg in $restored) {
    $file = Get-Item "packages/$pkg/$pkg.nupkg"
    $hash = (Get-FileHash $file).Hash
    Write-Host "$pkg SHA256=$hash"
    if ($pkg -ne $logging) { "$pkg $hash" }
}
$files | Set-Content "$env:RUNNER_TEMP/$Label-packages.txt"

dotnet restore PowerShellTools.sln --verbosity quiet
nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
if ((Test-Path "packages/$logging") -ne ($Label -eq 'control')) { throw 'Solution restore unexpectedly changed logging package state' }
$solution = Get-ChildItem packages -Directory | Where-Object Name -ne $logging | Select-Object -ExpandProperty Name
$solution | Set-Content "$env:RUNNER_TEMP/$Label-solution.txt"
$xml = [xml](Get-Content .\Build\Common.Build.settings)
$version = $xml.Project.PropertyGroup[1].appveyor_build_version
.\PowerShellTools\prebuild.ps1 -Version $version
.\PowerShellTools.2022\prebuild.ps1 -Version $version
dotnet publish -f net472 -c Release .\IronmanPowerShellHost\IronmanPowerShellHost.csproj
$devenv = .\Build\vswhere.exe -latest -property productPath | Split-Path
msbuild PowerShellTools.sln -p:Configuration=Release -p:Platform="Any CPU" -p:DevEnvDir="$devenv" -verbosity:minimal
$files = @(Get-ChildItem bin/Release -Filter 'PowerShellTools.*.vsix' -File)
if ($files.Count -ne 2) { throw "Expected two Visual Studio packages, got $($files.Count)" }
$outputs = foreach ($vsix in $files) {
    $zip = [IO.Compression.ZipFile]::OpenRead($vsix.FullName)
    try {
        $logEntries = @($zip.Entries | Where-Object FullName -Match 'log4net|PowerGuiVsxLogConfig')
        Write-Host "$($vsix.Name) entries=$($zip.Entries.Count), logging entries=$($logEntries.Count)"
        if ($logEntries.Count) { throw 'Investigate logging content in VSIX' }
        foreach ($entry in $zip.Entries) {
            # OPC generates a random file name for package-level properties.
            $key = $entry.FullName -replace '^package/services/metadata/core-properties/[^/]+\.psmdcp$', 'package/services/metadata/core-properties/properties.psmdcp'
            "$($vsix.Name)/$key"
        }
    } finally { $zip.Dispose() }
}
$outputs | Set-Content "$env:RUNNER_TEMP/$Label-vsix.txt"
