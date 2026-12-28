using namespace System.Management.Automation.Language
param([Parameter(Mandatory)][string]$Manifest)
$ErrorActionPreference = 'Stop'
Import-Module $Manifest -Force
$help = (Get-Help ConvertTo-WinForm -Parameter OutputPath).description.Text -join ' '
Write-Host "Packaged OutputPath help $help"
if (!$help.Contains('form.ps1') -or !$help.Contains('.designer.ps1')) { throw 'Unexpected packaged cmdlet help' }
$folder = Join-Path $env:RUNNER_TEMP 'Forms and scripts'
$destination = Join-Path $folder 'bundle'
$relocated = Join-Path $folder 'new location'
$null = New-Item -ItemType Directory -Path $folder,$destination,$relocated
$inputFile = Join-Path $folder 'Get-Fixture.ps1'
$script = Join-Path $folder 'Custom view.PS1'
$designer = Join-Path $folder 'Custom view.designer.ps1'
Set-Content -LiteralPath $inputFile -Value 'function Get-Fixture { param([string]$Name) "fixture:$Name" }'
ConvertTo-WinForm -Path $inputFile -OutputPath $script -ErrorAction Stop
function Read-ScriptFile($file) {
    $errors = $null
    $ast = [Parser]::ParseFile($file, [ref]$null, [ref]$errors)
    if ($errors) { throw "Parse failure in $file" }
    $ast
}
$refs = @((Read-ScriptFile $script).FindAll({
    param($x)
    $x -is [CommandAst] -and $x.InvocationOperator -eq [TokenKind]::Dot
}, $true))
if ($refs.Count -ne 2 -or $refs[0].CommandElements[0].Value -cne $inputFile -or
    $refs[1].CommandElements[0].Value -cne '$PSScriptRoot\Custom view.designer.ps1') { throw 'Unexpected references' }

# Exercise only the two file references. Use an inert companion in a new location.
$probe = Join-Path $relocated 'Custom view.PS1'
Set-Content -LiteralPath $probe -Value @($refs[0].Extent.Text,$refs[1].Extent.Text,'Get-Fixture -Name test')
Set-Content -LiteralPath (Join-Path $relocated 'Custom view.designer.ps1') -Value '"relocated"'
if ((@(& $probe) -join '/') -cne 'relocated/fixture:test') { throw 'Relocated file references failed' }

# Bundle the original output pair, then parse it without running the form.
$result = Merge-Script -Script $script -OutputPath $destination -Bundle -ErrorAction Stop
if (!$result.Success -or !(Test-Path -LiteralPath $result.OutputFileName)) { throw 'Missing script bundle' }
$ast = Read-ScriptFile $result.OutputFileName
$names = @($ast.FindAll({param($x) $x -is [FunctionDefinitionAst]},$true).Name)
if ($names -notcontains 'Get-Fixture' -or $names -notcontains 'InitializeComponent' -or
    $ast.Extent.Text.Contains('Custom view.designer.ps1') -or $ast.Extent.Text.Contains($inputFile) -or
    !$ast.Extent.Text.Contains('$Form1.ShowDialog()')) { throw 'Expected the source and designer to be inlined' }
Write-Host 'Both relocated references resolved. Merge-Script inlined both source and designer in a parseable script.'
