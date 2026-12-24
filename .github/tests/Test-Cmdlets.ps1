param([Parameter(Mandatory)][string]$ModuleRoot)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $ModuleRoot).Path
Write-Host "Testing $root on PowerShell $($PSVersionTable.PSVersion)"
if (Get-ChildItem -LiteralPath $root -File -Recurse -Filter 'YamlDotNet.dll') {
    throw 'The output contains YamlDotNet.dll'
}
$graphs = @('.\PowerShellToolsPro.Cmdlets\obj\project.assets.json')
$graphs += @(Get-ChildItem -LiteralPath $root -File -Recurse -Filter '*.deps.json' | ForEach-Object FullName)
if (Select-String -LiteralPath $graphs -SimpleMatch YamlDotNet -Quiet) {
    throw 'YamlDotNet remains in the dependency graph'
}
Write-Host 'No YamlDotNet dependency or DLL found'
$module = Import-Module (Join-Path $root 'PowerShellProTools.psd1') -Force -PassThru
foreach ($name in 'Merge-Script','Show-WinFormDesigner','ConvertTo-WinForm') {
    if (!$module.ExportedCmdlets.ContainsKey($name)) { throw "Missing cmdlet $name" }
}
Write-Host "Imported $($module.Name) $($module.Version) with $($module.ExportedCmdlets.Keys -join ', ')"
$helpFile = Join-Path $root 'en-US\PowerShellToolsPro.Cmdlets.dll-Help.xml'
[xml]$help = Get-Content -LiteralPath $helpFile -Raw
if (!$help.SelectSingleNode("//*[local-name()='name' and text()='Merge-Script']")) { throw 'Missing Merge-Script help entry' }
$info = Get-Help Merge-Script -Full
if ($info.Name -ne 'Merge-Script') { throw 'PowerShell help lookup failed' }
Write-Host "Merge-Script help loaded. $($info.Synopsis)"

$fixture = Join-Path $env:RUNNER_TEMP 'ppt-smoke'
$dest = Join-Path $fixture 'out'
$null = New-Item -Path $dest -ItemType Directory -Force
$inputPath = Join-Path $fixture 'ppt-fixture.ps1'
Set-Content -LiteralPath (Join-Path $fixture 'helper.ps1') -Value 'function Get-Fixture { "bundle-ok" }'
Set-Content -LiteralPath $inputPath -Value @('. .\helper.ps1','Get-Fixture')
$result = Merge-Script -Script $inputPath -OutputPath $dest -Bundle -Verbose
$bundle = Join-Path $dest 'ppt-fixture.ps1'
if (!$result.Success -or $result.OutputFileName -ne $bundle -or !(Test-Path -LiteralPath $bundle)) {
    throw 'Merge-Script did not produce the expected bundle'
}
$text = Get-Content -LiteralPath $bundle -Raw
if ($text -notmatch 'bundle-ok' -or $text -match 'helper\.ps1') { throw 'The helper was not inlined' }
if ((& $bundle) -ne 'bundle-ok') { throw 'Unexpected bundle output' }
if ([AppDomain]::CurrentDomain.GetAssemblies().GetName().Name -contains 'YamlDotNet') {
    throw 'The smoke test loaded YamlDotNet'
}
Write-Host 'The merged two-file script returned bundle-ok without loading YamlDotNet'
