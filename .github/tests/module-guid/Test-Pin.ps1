param([Parameter(Mandatory)][string]$ModuleRoot, [Parameter(Mandatory)][string]$Kind)
$ErrorActionPreference = 'Stop'
# Isolate module discovery from other products installed on the runner.
$search = Join-Path $env:RUNNER_TEMP "pin $Kind"
$null = New-Item -ItemType Directory -Path $search
$copy = Join-Path $search 'PowerShellProTools'
Copy-Item -LiteralPath $ModuleRoot -Destination $copy -Recurse
$env:PSModulePath = "$search;$PSHOME/Modules"
$spec = @{ ModuleName='PowerShellProTools'; RequiredVersion=$env:EXPECTED_VERSION; GUID=[guid]$env:GALLERY }
$rejected = $null
try {
    Import-Module -FullyQualifiedName $spec -Force -ErrorAction Stop
} catch { $rejected = $_.FullyQualifiedErrorId }
if (!$rejected -or (Get-Module PowerShellProTools)) { throw 'A different GUID unexpectedly matched' }
Write-Host "$Kind rejected historical GUID $env:GALLERY with the same requested version ($rejected)"
$spec.GUID = [guid]$env:WANTED
$module = Import-Module -FullyQualifiedName $spec -PassThru -Force
if ($module.Guid -ne $spec.GUID -or $module.ModuleBase -ine $copy -or
    $module.Version.ToString() -cne $env:EXPECTED_VERSION -or !$module.ExportedCmdlets.ContainsKey('Merge-Script')) {
    throw 'Incorrect module resolved'
}
Write-Host "$Kind imported by name, version $($module.Version) and GUID $($module.Guid) at $($module.ModuleBase)"
