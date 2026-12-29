param([Parameter(Mandatory)][string]$ModuleRoot, [Parameter(Mandatory)][string]$Expected, [Parameter(Mandatory)][string]$Kind)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $ModuleRoot).Path
Write-Host "Testing $root on PowerShell $($PSVersionTable.PSVersion)"
$module = Import-Module (Join-Path $root 'PowerShellProTools.psd1') -Force -PassThru
if ($env:BUILD_KIND -eq 'candidate' -and $module.Guid -ne [guid]$env:WANTED) { throw "Unexpected GUID for $Kind" }
if ($module.Name -cne 'PowerShellProTools' -or $module.Version.ToString() -cne $Expected -or
    $module.ModuleBase -ine $root -or (Get-Module -Name PowerShellProTools).Version.ToString() -cne $Expected) {
    throw "Unexpected import of $($module.Name) $($module.Version) at $($module.ModuleBase)"
}
foreach ($name in 'Merge-Script','Show-WinFormDesigner','ConvertTo-WinForm') {
    if (!$module.ExportedCmdlets.ContainsKey($name)) { throw "Missing cmdlet $name" }
}
Write-Host "Imported $($module.Name) $($module.Version) with $($module.ExportedCmdlets.Keys -join ', ')"
$helpFile = Join-Path $root 'en-US\PowerShellToolsPro.Cmdlets.dll-Help.xml'
[xml]$help = Get-Content -LiteralPath $helpFile -Raw
if (!$help.SelectSingleNode("//*[local-name()='name' and text()='Merge-Script']")) { throw 'Missing Merge-Script help entry' }
$info = Get-Help Merge-Script -Full
if ($info.Name -ne 'Merge-Script' -or $info.Synopsis.Trim() -cne 'Packages, bundles, or obfuscates PowerShell scripts.') {
    throw 'PowerShell help lookup failed'
}
Write-Host "Merge-Script help loaded. $($info.Synopsis)"

$fixture = Join-Path $env:RUNNER_TEMP "ppt-smoke-$Kind"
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
Write-Host 'The merged two-file script returned bundle-ok'

$report = [ordered]@{
    Revision = (git rev-parse HEAD)
    Case = $Kind
    Guid = $module.Guid.ToString()
    Version = $module.Version.ToString()
    Name = $module.Name
    Cmdlets = @($module.ExportedCmdlets.Keys | Sort-Object)
    Help = $info.Name
    HelpSHA256 = (Get-FileHash -LiteralPath $helpFile).Hash
    BundleSHA256 = (Get-FileHash -LiteralPath $bundle).Hash
    PowerShell = $PSVersionTable.PSVersion.ToString()
}
$word = $report | ConvertTo-Json -Depth 5 -Compress
Write-Host "IMPORT $word"
$word | Set-Content -LiteralPath "$env:REPORTS/$Kind-import.json"
