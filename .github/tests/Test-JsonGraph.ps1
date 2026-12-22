$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$expected = [version]'13.0.1'
foreach ($file in @('Common/Common.csproj','HostInjection/PowerShellProTools.Common.csproj',
    'PowerShellToolsPro.Test/PowerShellToolsPro.Test.csproj','FormDesigner/packages.config')) {
    $xml = [xml](Get-Content $file -Raw)
    $ref = $xml.SelectSingleNode("//*[@Include='Newtonsoft.Json' or @id='Newtonsoft.Json']")
    if (!$ref -or [string]$ref.Version -ne '13.0.1') { throw "Unexpected Json.NET pin in $file" }
    Write-Host "Checked $file"
}
foreach ($file in 'PowerShellTools.HostService.UnitTest/app.config','PowershellTools.Common/app.config') {
    $config = [xml](Get-Content $file -Raw)
    $redirect = $config.SelectSingleNode("//*[local-name()='dependentAssembly' and *[@name='Newtonsoft.Json']]/*[local-name()='bindingRedirect']")
    if ($redirect.newVersion -ne '13.0.0.0' -or $redirect.oldVersion -ne '0.0.0.0-13.0.0.0') { throw "Check $file" }
}
$designer = [xml](Get-Content FormDesigner/FormDesigner.Common.csproj -Raw)
$ref = $designer.SelectSingleNode("//*[starts-with(@Include,'Newtonsoft.Json,')]")
$path = Join-Path FormDesigner $ref.HintPath
if ([Reflection.AssemblyName]::GetAssemblyName((Resolve-Path $path).Path).Version -ne [version]'13.0.0.0') { throw 'Designer assembly identity' }
Write-Host "Verified restored designer reference $path"
$projects = 'Common','HostInjection','PowerShellProTools.Host','PowerShellProTools.Host.Tests','PowerShellTools',
    'PowerShellTools.2022','PowerShellTools.Test','PowerShellToolsPro.Cmdlets','PowerShellToolsPro.MsBuild'
foreach ($p in $projects) {
    $assets = Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable
    $resolved = @($assets.libraries.Keys | Where-Object { $_ -like 'Newtonsoft.Json/*' })
    if ($resolved.Count -ne 1 -or [version]$resolved[0].Split('/')[1] -lt $expected) { throw "Unexpected version in $p $resolved" }
    $lock = (Get-Content "$p/packages.lock.json" -Raw | ConvertFrom-Json -AsHashtable).dependencies
    foreach ($graph in $lock.Values) {
        if ("Newtonsoft.Json/$($graph['Newtonsoft.Json'].resolved)" -ne $resolved[0]) { throw "Lock mismatch for $p" }
    }
    Write-Host "Verified $p resolves $resolved"
}
git diff --stat -- '*/packages.lock.json'
