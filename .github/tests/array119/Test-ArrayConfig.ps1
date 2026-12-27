param(
    [Parameter(Mandatory)][string]$ModuleRoot,
    [switch]$Baseline
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $ModuleRoot).Path
Import-Module (Join-Path $root 'PowerShellProTools.psd1') -Force
$dll = (Get-Command Merge-Script -CommandType Cmdlet).ImplementingType.Assembly.Location
if ($dll -ne (Join-Path $root 'PowerShellToolsPro.Cmdlets.dll')) { throw "Wrong Merge-Script assembly: $dll" }
Write-Host "PowerShell $($PSVersionTable.PSVersion), baseline=$Baseline, cmdlet=$dll"
$fixture = Join-Path $env:RUNNER_TEMP "array-config-$([guid]::NewGuid())"
$null = New-Item -ItemType Directory -Path $fixture
$scriptFile = Join-Path $fixture 'main.ps1'
Set-Content -LiteralPath $scriptFile -Value @('. .\helper.ps1','Get-ArrayResult')
Set-Content -LiteralPath (Join-Path $fixture 'helper.ps1') -Value 'function Get-ArrayResult { "array-ok" }'

function Test-ArrayEntry([string]$Key, [string]$Kind) {
    $section = if ($Key -eq 'Resources') { 'Package' } else { 'Bundle' }
    $name = "$section.$Key $Kind"
    $destination = Join-Path $fixture $name
    $null = New-Item -ItemType Directory -Path $destination
    $expected = Join-Path $destination 'main.ps1'
    $config = @{ Root = $scriptFile; OutputPath = $destination; Package = @{}; Bundle = @{ Enabled = $true } }
    $config[$section][$Key] = @('Alpha One','Beta')
    if ($Kind -eq 'typed') {
        $config[$section][$Key] = [string[]]$config[$section][$Key]
    }
    $parameters = @{ Config = $config }
    if ($Kind -eq 'psd1') {
        $file = Join-Path $fixture "$name.psd1"
        $assignment = "$Key = @('Alpha One','Beta')"
        $package = if ($section -eq 'Package') { $assignment } else { '' }
        $bundle = if ($section -eq 'Bundle') { $assignment } else { '' }
        @"
@{
    Root = '$scriptFile'
    OutputPath = '$destination'
    Package = @{ $package }
    Bundle = @{ Enabled = `$true; $bundle }
}
"@ | Set-Content -LiteralPath $file
        $config = Import-PowerShellDataFile -LiteralPath $file
        $parameters = @{ ConfigFile = $file }
    }
    $type = $config[$section][$Key].GetType()
    if (($Kind -eq 'typed' -and $type -ne [string[]]) -or ($Kind -ne 'typed' -and $type -ne [object[]])) {
        throw "Unexpected input type $type for $name"
    }

    $shouldFail = $Baseline -and $Kind -ne 'typed'
    try {
        $result = Merge-Script @parameters -ErrorAction Stop
    } catch {
        $message = $_.Exception.Message
        if (!$shouldFail -or !$message.Contains("Failed to read '$Key'") -or
            !$message.Contains('System.String[]') -or !$message.Contains('System.Object[]')) { throw }
        if (Test-Path -LiteralPath $expected) { throw "Unexpected output for $name" }
        Write-Host "Reproduced $name - $message"
        return
    }
    if ($shouldFail) { throw "Expected array rejection for $name" }
    if (!$result.Success -or $result.OutputFileName -ne $expected) { throw "Missing bundle for $name" }
    $text = Get-Content -LiteralPath $expected -Raw
    if ($text -match 'helper\.ps1' -or $text -notmatch 'array-ok' -or (& $expected) -ne 'array-ok') {
        throw "Incorrect two-file bundle for $name"
    }
    Write-Host "Bundled $name ($type) and returned array-ok"
}

foreach ($key in 'Resources','IgnoredModules') {
    foreach ($kind in 'hashtable','psd1','typed') {
        Test-ArrayEntry -Key $key -Kind $kind
    }
}
