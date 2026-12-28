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
    switch ($Kind) {
        'typed'   { $config[$section][$Key] = [string[]]$config[$section][$Key] }
        'empty'   { $config[$section][$Key] = @() }
        'single'  { $config[$section][$Key] = @('Alpha One') }
        'mixed'   { $config[$section][$Key] = @('Alpha One',42) }
        'scalar'  { $config[$section][$Key] = 'Alpha One' }
        'missing' { $config[$section].Remove($Key) }
        'null'    { $config[$section][$Key] = $null }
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
    $value = $config[$section][$Key]
    $type = if ($null -ne $value) { $value.GetType() }
    if (($Kind -eq 'typed' -and $type -ne [string[]]) -or
        ($Kind -eq 'scalar' -and $type -ne [string]) -or
        ($Kind -in 'hashtable','psd1','single','empty','mixed' -and $type -ne [object[]])) {
        throw "Unexpected input type $type for $name"
    }

    $shouldFail = $Kind -in 'scalar','mixed' -or ($Baseline -and $Kind -in 'hashtable','psd1','single','empty')
    try {
        $result = Merge-Script @parameters -ErrorAction Stop
    } catch {
        $message = $_.Exception.Message
        if (!$shouldFail -or !$message.Contains("Failed to read '$Key'") -or
            !$message.Contains('System.String[]') -or !$message.Contains("but was '$($type.FullName)'")) { throw }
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
    foreach ($kind in 'hashtable','psd1','typed','empty','single','mixed','scalar','missing','null') {
        Test-ArrayEntry -Key $key -Kind $kind
    }
}
