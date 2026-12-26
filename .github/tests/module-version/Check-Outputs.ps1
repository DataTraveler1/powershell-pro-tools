param([Parameter(Mandatory)][ValidateSet('standalone','vsix')][string]$Kind)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = "$PWD/PowerShellToolsPro.Cmdlets"
$name = 'PowerShellProTools.psd1'
$paths = [ordered]@{
    Generated = "$project/$name"
    Compiled = "$project/bin/Release/netstandard2.0/$name"
    Published = "$project/bin/Release/netstandard2.0/publish/$name"
}
git diff --exit-code HEAD -- poshtools.version.txt PowerShellToolsPro.Cmdlets/post-build.ps1
if ($Kind -eq 'standalone') {
    $module = "$project/out"
} else {
    $extension = "$PWD/vscode/powershellprotools"
    $packages = @(Get-ChildItem -Path "$extension/kit/*.vsix" -File)
    if ($packages.Count -ne 1) { throw 'Expected one VSIX package' }
    $unzip = "$env:RUNNER_TEMP/extension-output"
    [IO.Compression.ZipFile]::ExtractToDirectory($packages[0].FullName, $unzip)
    $module = "$unzip/extension/Modules/PowerShellProTools"
    $paths.Staged = "$extension/Modules/PowerShellProTools/$name"
    Write-Host "Checking $($packages[0].Name) extracted at $unzip"
}
$paths.Packaged = "$module/$name"
$versions = [ordered]@{}
foreach ($stage in $paths.Keys) {
    $data = Import-PowerShellDataFile -LiteralPath $paths[$stage]
    $versions[$stage] = $data.ModuleVersion
    if ($data.RootModule -cne 'PowerShellProTools.psm1' -or $data.NestedModules -notcontains 'PowerShellToolsPro.Cmdlets.dll' -or
        (Compare-Object @('Merge-Script','Show-WinFormDesigner','ConvertTo-WinForm','Show-PSScriptPad') @($data.CmdletsToExport))) {
        throw "Unexpected module metadata in $stage"
    }
    Write-Host "$Kind $stage version $($versions[$stage])"
    if ($versions[$stage] -cne $env:EXPECTED_VERSION) { throw "Version mismatch in $stage" }
}
if (!(Test-Path -LiteralPath "$module/FormDesigner/WinFormDesigner.exe")) { throw "Missing packaged designer" }
# Read the designer path from the workflow in the actual product checkout.
$step = (Get-Content -LiteralPath '.github/workflows/ci.yml' -Raw) -split '    - name: Upload Windows Form Designer'
if ($step.Count -ne 2 -or $step[1] -notmatch '(?m)^ +path: +([^\r\n]+)') { throw 'Check the designer upload step' }
$upload = $Matches[1].Trim().Replace('\','/')
$matchesUpload = Test-Path -Path $upload -PathType Leaf
$built = 'WinFormDesigner/bin/Release/WinFormDesigner.exe'
if ($env:BUILD_KIND -eq 'candidate') {
    if ($upload -cne $built -or !$matchesUpload -or $step[1] -notmatch 'if-no-files-found: error') { throw 'Missing required designer artifact' }
} elseif ($upload -cne 'WinFormDesigner/bin/x64/Release/*.exe' -or $matchesUpload) { throw 'Unexpected upstream designer result' }
$designer = (Get-FileHash -LiteralPath $built).Hash
if ($designer -cne (Get-FileHash -LiteralPath "$module/FormDesigner/WinFormDesigner.exe").Hash) {
    throw "Designer binary mismatch in $Kind"
}
Write-Host "$Kind designer matches $built SHA256 $designer. CI path $upload matches files: $matchesUpload"
[ordered]@{ Kind=$Kind; Source=$built; SHA256=$designer; UploadPath=$upload; MatchesUpload=$matchesUpload } |
    ConvertTo-Json | Set-Content -LiteralPath "$env:REPORTS/$Kind-designer.json"
$fresh = Get-Content -LiteralPath "$env:REPORTS/hook-Continue.json" -Raw | ConvertFrom-Json
foreach ($stage in $paths.Keys) {
    $folder = Split-Path -Parent $paths[$stage]
    $helpHash = (Get-FileHash -LiteralPath "$folder/en-US/PowerShellToolsPro.Cmdlets.dll-Help.xml").Hash
    if ($helpHash -cne $fresh.HelpSHA256) { throw "Generated help mismatch at $Kind $stage" }
    Write-Host "$Kind $stage fresh help SHA256 $helpHash"
}
# Separate process so a prior build or import cannot provide a cached module.
pwsh -NoProfile -NonInteractive -File "$PSScriptRoot/Test-Import.ps1" -ModuleRoot $module -Expected $env:EXPECTED_VERSION -Kind $Kind
if ($LASTEXITCODE) { throw 'Import regression' }
$versions | ConvertTo-Json | Set-Content -LiteralPath "$env:REPORTS/$Kind-manifests.json"
"$Kind matched $env:EXPECTED_VERSION in the generated, compiled, published and packaged manifests and the imported module." >> $env:GITHUB_STEP_SUMMARY
