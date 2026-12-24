$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Set-Location "$env:RUNNER_TEMP/$env:BUILD_KIND"
$vsixes = @(Get-ChildItem bin/Release/PowerShellTools.*.vsix)
if ($vsixes.Count -ne 2) { throw 'Both Visual Studio extensions expected' }
$inventory = foreach ($file in $vsixes) {
    $vsix = [IO.Compression.ZipFile]::OpenRead($file.FullName)
    try {
        $entries = $vsix.Entries | Where-Object { $_.Name -in 'PowerShellToolsPro.MsBuild.dll','Microsoft.Build.Tasks.Core.dll','PowerShellToolsPro.Packager.dll' }
        Write-Host "$($file.Name) includes $($entries.FullName)"
        "$($file.Name): $($($entries.FullName | Sort-Object) -join ', ')"
    } finally { $vsix.Dispose() }
}
$inventory | Sort-Object | Set-Content "$env:RUNNER_TEMP/$env:BUILD_KIND-vsix.txt"
$assembly = (Resolve-Path bin/Release/PowerShellToolsPro.MsBuild.dll).Path
$compiled = (Resolve-Path PowerShellToolsPro.MsBuild/bin/Release/netstandard2.0/PowerShellToolsPro.MsBuild.dll).Path
if ((Get-FileHash $assembly).Hash -ne (Get-FileHash $compiled).Hash) { throw 'Solution uses different task assembly' }
$refs = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($assembly)).GetReferencedAssemblies()
Write-Host "Tasks references $($refs.FullName)"
if ($refs.Name -contains 'Microsoft.Build.Tasks.Core' -or $refs.Name -notcontains 'Microsoft.Build.Utilities.Core') { throw 'Unexpected compiled task dependencies' }
$work = (New-Item fixture -ItemType Directory).FullName
Set-Content "$work/entry.ps1" '. "$PSScriptRoot\leaf.ps1"', 'Write-Output "entry-marker"'
Set-Content "$work/leaf.ps1" 'Write-Output "leaf-marker"'
New-Item "$work/out" -ItemType Directory | Out-Null
msbuild "$PSScriptRoot/Tasks.proj" "-p:TaskAssembly=$assembly" "-p:Fixture=$work" -verbosity:normal
if ((Get-Content "$work/marker.txt" -Raw) -cne 'task-marker') { throw 'Command marker missing' }
$bundle = Get-Content "$work/out/entry.ps1" -Raw
Write-Host "Bundle output $bundle"
if ($bundle -notmatch 'leaf-marker' -or $bundle -notmatch 'entry-marker' -or $bundle -match 'leaf.ps1') { throw 'Missing or incomplete bundle' }
Write-Host "Command marker verified, bundle SHA256 $((Get-FileHash "$work/out/entry.ps1").Hash)"
