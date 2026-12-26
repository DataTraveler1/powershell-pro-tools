param($OutDir = $PSScriptRoot, $Configuration)

$ManifestPath = Join-Path $OutDir PowerShellProTools.psd1
$ModulePath = Join-Path $OutDir PowerShellProTools.psm1

[string]$VersionText = Get-Content -LiteralPath "$PSScriptRoot\..\poshtools.version.txt" -Raw -ErrorAction Stop
$Version = $VersionText.Trim() -as [version]
if ($null -eq $Version) {
	throw "Invalid module version in poshtools.version.txt."
}

Remove-Item $ManifestPath -ErrorAction SilentlyContinue
#$prerelease = "-beta1"

$powerShellGet = Import-Module PowerShellGet  -PassThru -ErrorAction Ignore -RequiredVersion 2.2.5

if ($powerShellGet.Version -lt ([Version]'1.6.0')) {
	Install-Module PowerShellGet -Scope CurrentUser -Force -AllowClobber -RequiredVersion 2.2.5
}

$Arguments = @{
	Author          = "Ironman Software, LLC"
	Copyright       = "Ironman Software, LLC"
	GUID            = '37287b9c-12a6-455a-a89f-a8881bd97747'
	RootModule      = "PowerShellProTools.psm1"
	NestedModules   = @("PowerShellToolsPro.Cmdlets.dll")
	Description     = "PowerShell script packaging and Windows Forms design."
	ReleaseNotes    = "https://docs.poshtools.com/powershell-pro-tools-module"
	CmdletsToExport = @("Merge-Script", "Show-WinFormDesigner", "ConvertTo-WinForm", "Show-PSScriptPad")
	ModuleVersion   = $Version
}

& $PSScriptRoot\..\Build\sign.ps1 -Path $ModulePath

New-ModuleManifest $ManifestPath @Arguments

# This hook runs before compilation. CreateHelp.ps1 reads the Markdown files directly.
& (Join-Path $PSScriptRoot "CreateHelp.ps1") -HelpPath (Join-Path $PSScriptRoot "Help") -OutputPath (Join-Path $PSScriptRoot "en-US")

