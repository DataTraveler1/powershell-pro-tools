$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$baseline = $env:TREE -eq 'integrated'
$mode = if ($baseline) { 'original' } else { 'candidate' }
$control = @()
if ($baseline) { $control = @('-Baseline') }
$env:SOURCE_SHA = $env:PRODUCT
if (!$baseline) { $env:FIX_SHA = 'cdbde0f12e19b6c4bdc55b15b3a3902987cfaeef' }
$tests = (Resolve-Path .github/tests).Path
$results = "$env:RUNNER_TEMP/inventory"
$source = $env:PACKAGE_ROOT
$extension = "$source/vscode/powershellprotools"
$package = @(Get-ChildItem -Path "$extension/kit/*.vsix" -File)
if ($package.Count -ne 1) { throw 'Expected one VSIX' }
$shipped = Join-Path $env:RUNNER_TEMP shipped
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,$shipped)
$modules = "$shipped/extension/Modules"
$cmdlets = "$modules/PowerShellProTools"
$manifest = "$cmdlets/PowerShellProTools.psd1"
$hostDll = "$modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll"
foreach ($file in $manifest,"$cmdlets/PowerShellToolsPro.Cmdlets.dll",$hostDll) {
    $hash = (Get-FileHash -LiteralPath $file).Hash
    if ($hash -cne (Get-FileHash -LiteralPath $file.Replace("$shipped/extension",$extension)).Hash) {
        throw "Unmatched file $file"
    }
    Write-Host "Verified $file SHA256 $hash"
}

# Always import the packaged module in a separate process.
Set-Location $source
pwsh -NoProfile -NonInteractive -File "$tests/build33/Test-Cmdlets.ps1" -ModuleRoot $cmdlets
pwsh -NoProfile -NonInteractive -File "$tests/array119/Test-ArrayConfig.ps1" -ModuleRoot $cmdlets @control
pwsh -NoProfile -NonInteractive -File "$tests/convert-winforms/Test-Output.ps1" -ModulePath $manifest -ReportPath "$results/forms-$env:TREE.json" @control
if (!$baseline) { pwsh -NoProfile -NonInteractive -File "$tests/followups/Check-FormBundle.ps1" -Manifest $manifest }
pwsh -NoProfile -NonInteractive -File "$tests/custom-tree91/Test-Host.ps1" -Assembly $hostDll -Mode $mode -OutputPath "$results/host-$env:TREE.json"

Set-Location $extension
$before = (Get-FileHash ./out/extension.js).Hash
npm test
if ($before -cne (Get-FileHash ./out/extension.js).Hash) { throw 'Tests changed the shipping bundle' }
git diff --exit-code HEAD -- package.json src/test
& $env:NODE12 out/test/index.js
& "$tests/module-cache/Run.ps1" candidate
node "$tests/custom-tree91/test-client.cjs" $mode
foreach ($runtime in 'node',$env:NODE12) {
    & $runtime "$tests/followups/test-provider.cjs" "$shipped/extension/out/extension.js" "$results/rows-$env:TREE.json" $mode
}

# Only the two description expressions in the shipped JS should differ.
$js = [IO.File]::ReadAllText("$shipped/extension/out/extension.js")
$start = $js.IndexOf('// src/treeView/customTreeView.ts')
if ($start -lt 0) { throw 'Missing custom tree source block' }
$end = $js.IndexOf("// src/", $start + 4)
if ($end -lt 0) { $end = $js.Length }
$block = $js.Substring($start,$end-$start)
$property = if ($baseline) { 'Tooltip' } else { 'Description' }
$expression = [regex]::new('this\.description = ((?:this\.)?treeItem\.)' + $property + ';')
if ($expression.Matches($block).Count -ne 2) {
    $block -split '\r?\n' | Select-String -Pattern 'description|tooltip' | Out-Host
    throw 'Expected two custom item description assignments'
}
$normalized = $js.Substring(0,$start) + $expression.Replace($block,'this.description = $1Tooltip;') + $js.Substring($end)
$digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($normalized)))
if ($baseline -and $digest -cne $before) { throw 'Unexpected change in control bundle' }
Write-Host "Two item descriptions read $property. Normalized bundle SHA256 $digest"
$reportPath = "$results/$env:TREE.json"
$report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json -AsHashtable
$report.Normalized = $digest
$report | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $reportPath -Encoding utf8
