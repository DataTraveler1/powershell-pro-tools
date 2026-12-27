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
git diff --stat -- '*/packages.lock.json'
$problems = @()
foreach ($p in $projects) {
    $assets = Get-Content "$p/obj/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable
    $resolved = @($assets.libraries.Keys | Where-Object { $_ -like 'Newtonsoft.Json/*' })
    if ($resolved.Count -ne 1 -or [version]$resolved[0].Split('/')[1] -lt $expected) { throw "Unexpected version in $p $resolved" }
    Write-Host "$p assets library $($resolved[0])"
    $committed = ((git show "HEAD:$p/packages.lock.json" | Out-String).TrimStart([char]0xFEFF) | ConvertFrom-Json -AsHashtable).dependencies
    $restored = (Get-Content "$p/packages.lock.json" -Raw | ConvertFrom-Json -AsHashtable).dependencies
    foreach ($tfm in $committed.Keys) {
        $pin = $committed[$tfm]['Newtonsoft.Json']
        Write-Host "  committed $tfm -> $($pin.resolved)"
        if (!$pin -or "Newtonsoft.Json/$($pin.resolved)" -ne $resolved[0] -or
            $restored[$tfm]['Newtonsoft.Json'].contentHash -cne $pin.contentHash) {
            $problems += "Committed version or hash mismatch for $p $tfm"
        }
    }
    foreach ($tfm in $restored.Keys) {
        $pin = $restored[$tfm]['Newtonsoft.Json']
        if (!$pin) {
            Write-Host "  supplemental section $tfm has no Json.NET entry"
            if ($committed.Contains($tfm)) { $problems += "Missing Json.NET for $p $tfm" }
            continue
        }
        Write-Host "  restored $tfm -> $($pin.resolved)"
        if ("Newtonsoft.Json/$($pin.resolved)" -ne $resolved[0]) { $problems += "Restored version mismatch for $p $tfm" }
    }
    foreach ($tfm in $assets.targets.Keys) {
        $refs = @($assets.targets[$tfm].Keys | Where-Object { $_ -like 'Newtonsoft.Json/*' })
        Write-Host "  target $tfm -> $refs"
        if ($refs.Count -ne 1 -or $refs[0] -ne $resolved[0]) { $problems += "Asset target mismatch for $p $tfm" }
    }
}
if ($problems.Count) { throw ($problems -join ', ') }
Write-Host 'All nine projects agree on their committed and restored Json.NET versions and hashes.'
