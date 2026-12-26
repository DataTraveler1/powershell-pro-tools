param([Parameter(Mandatory)][ValidateSet('Continue','Stop')][string]$Mode)

$ErrorActionPreference = 'Stop'
$root = "$env:RUNNER_TEMP/prebuild $Mode"
$target = "$root/PowerShellToolsPro.Cmdlets"
$source = "$PWD/PowerShellToolsPro.Cmdlets"
$helpName = 'PowerShellToolsPro.Cmdlets.dll-Help.xml'
$help = "$target/en-US/$helpName"
$hook = "$target/post-build.ps1"

# The repository includes generated XML. Copy just the inputs so it cannot satisfy this test.
$null = New-Item -ItemType Directory -Path "$target/en-US","$root/Build"
Copy-Item -LiteralPath ./Build/sign.ps1 -Destination "$root/Build"
Copy-Item -LiteralPath ./poshtools.version.txt -Destination $root
foreach ($file in 'post-build.ps1','CreateHelp.ps1','PowerShellProTools.psm1','PowerShellProTools.psd1','Help') {
    Copy-Item -LiteralPath "$source/$file" -Destination $target -Recurse
}
if ((Test-Path $help) -or (Test-Path "$target/PowerShellToolsPro.Cmdlets.dll") -or
    (Get-Module PowerShellProTools)) { throw 'Contaminated pre-build fixture' }

$stopped = $false
$problems = @()
try {
    $ErrorActionPreference = $Mode
    $output = @(& $hook 2>&1)
    $problems = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
} catch {
    $stopped = $true
    $problems = @($_)
} finally {
    $ErrorActionPreference = 'Stop'
}
foreach ($problem in $problems) {
    Write-Host "Captured $($problem.FullyQualifiedErrorId) at $($problem.InvocationInfo.ScriptName) line $($problem.InvocationInfo.ScriptLineNumber)"
    Write-Host $problem.Exception.Message
    if ($problem.Exception.Message -notmatch 'PowerShellToolsPro\.Cmdlets\.dll' -or
        $problem.InvocationInfo.Line -notmatch 'Import-Module \$ManifestPath') { throw $problem }
}
$control = $env:SIDE -eq 'before'
if ($problems.Count -ne [int]$control -or $stopped -ne ($control -and $Mode -eq 'Stop')) {
    throw "Unexpected pre-build outcome for $env:PAIR $env:SIDE $Mode"
}
$manifest = Import-PowerShellDataFile -LiteralPath "$target/PowerShellProTools.psd1"
if ($manifest.ModuleVersion -cne $env:EXPECTED_VERSION -or
    $manifest.NestedModules -notcontains 'PowerShellToolsPro.Cmdlets.dll') { throw 'Manifest changed' }
if (Get-Module PowerShellProTools) { throw 'Imported the source module' }
$hash = $null
$names = @()
if ($stopped) {
    if (Test-Path $help) { throw 'Expected failure before help generation' }
} else {
    [xml]$xml = Get-Content -LiteralPath $help -Raw
    $names = @($xml.SelectNodes("//*[local-name()='details']/*[local-name()='name']") | ForEach-Object InnerText)
    if ($names.Count -ne 4 -or (Compare-Object $names @('ConvertTo-WinForm','Expand-Object','Merge-Script','Show-WinFormDesigner'))) {
        throw "Unexpected generated commands $names"
    }
    $hash = (Get-FileHash -LiteralPath $help).Hash
    if ($Mode -eq 'Stop') {
        $normal = Get-Content "$env:REPORTS/hook-Continue.json" -Raw | ConvertFrom-Json
        if ($normal.HelpSHA256 -cne $hash) { throw 'Error preference affected generated help' }
    }
}
$record = [ordered]@{
    Revision = (git rev-parse HEAD)
    Preference = $Mode
    EarlyImportErrors = $problems.Count
    Stopped = $stopped
    Version = $manifest.ModuleVersion
    Commands = $names
    HelpSHA256 = $hash
    TrackedSHA256 = (Get-FileHash -LiteralPath "$source/en-US/$helpName").Hash
}
$json = $record | ConvertTo-Json -Depth 4 -Compress
Write-Host "HOOK $json"
$json | Set-Content -LiteralPath "$env:REPORTS/hook-$Mode.json"
"$Mode preference, $($problems.Count) premature import errors, $($names.Count) help topics generated." >> $env:GITHUB_STEP_SUMMARY
