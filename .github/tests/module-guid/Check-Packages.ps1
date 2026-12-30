param([Parameter(Mandatory)][ValidateSet('visualstudio','standalone','vscode')][string]$Kind)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = "$PWD/PowerShellToolsPro.Cmdlets"
$file = 'PowerShellProTools.psd1'
function Assert-Manifest([string]$Path,[string]$Label) {
    $data = Import-PowerShellDataFile -LiteralPath $Path
    if ($data.GUID -cne $env:WANTED -or $data.ModuleVersion -cne $env:EXPECTED_VERSION -or
        $data.RootModule -cne 'PowerShellProTools.psm1' -or $data.NestedModules -notcontains 'PowerShellToolsPro.Cmdlets.dll' -or
        (Compare-Object @('Merge-Script','ConvertTo-WinForm','Show-PSScriptPad','Show-WinFormDesigner') @($data.CmdletsToExport))) {
        throw "Incorrect manifest at $Path. $($data.GUID) $($data.ModuleVersion)"
    }
    Write-Host "MANIFEST $Kind $Label $($data.ModuleVersion) $($data.GUID)"
}
Assert-Manifest "$project/$file" 'generated'
if ($Kind -eq 'visualstudio') {
    $vsixes = @(Get-ChildItem -File -Path 'bin/Release/PowerShellTools.*.vsix')
    if ($vsixes.Count -ne 2) { throw 'Expected two Visual Studio extensions' }
    foreach ($vsix in $vsixes) {
        $zip = [IO.Compression.ZipFile]::OpenRead($vsix.FullName)
        try {
            $entries = @($zip.Entries | Where-Object { $_.Name -ceq $file })
            if ($entries.Count -ne 1 -or !$entries[0].FullName.StartsWith('$MSBuild/')) { throw 'Unexpected VSIX module' }
            $path = "$env:RUNNER_TEMP/$($vsix.Name).psd1"
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $path)
            Assert-Manifest $path $vsix.Name
        } finally { $zip.Dispose() }
    }
    return
}
Assert-Manifest "$project/bin/Release/netstandard2.0/$file" 'compiled'
Assert-Manifest "$project/bin/Release/netstandard2.0/publish/$file" 'published'
if ($Kind -eq 'standalone') {
    $module = "$project/out"
} else {
    $ext = "$PWD/vscode/powershellprotools"
    Assert-Manifest "$ext/Modules/PowerShellProTools/$file" 'staged'
    $vsix = @(Get-ChildItem -File "$ext/kit/*.vsix")
    if ($vsix.Count -ne 1) { throw 'Expected a single VS Code package' }
    $unzip = "$env:RUNNER_TEMP/guid-unpacked"
    [IO.Compression.ZipFile]::ExtractToDirectory($vsix[0].FullName, $unzip)
    $module = "$unzip/extension/Modules/PowerShellProTools"
}
Assert-Manifest "$module/$file" 'packaged'
if (!(Test-Path -LiteralPath "$module/FormDesigner/WinFormDesigner.exe")) { throw 'Missing WinFormDesigner' }
$env:REPORTS = $env:RUNNER_TEMP
pwsh -NoProfile -NonInteractive -File "$PSScriptRoot/Test-Import.ps1" -ModuleRoot $module -Kind $Kind -Expected $env:EXPECTED_VERSION
if ($LASTEXITCODE) { throw 'Import by path failed' }
pwsh -NoProfile -NonInteractive -File "$PSScriptRoot/Test-Pin.ps1" -ModuleRoot $module -Kind $Kind
if ($LASTEXITCODE) { throw 'Import by identity failed' }
