using namespace System.Management.Automation.Language

param(
    [Parameter(Mandatory)][string]$ModulePath,
    [Parameter(Mandatory)][string]$ReportPath,
    [switch]$Baseline
)

$ErrorActionPreference = 'Stop'
$module = Import-Module -Name $ModulePath -Force -PassThru
$command = $module.ExportedCmdlets['ConvertTo-WinForm']
if (!$command) { throw 'Missing ConvertTo-WinForm' }
$binary = $command.ImplementingType.Assembly.Location
if ((Split-Path $binary) -ne (Split-Path (Resolve-Path -LiteralPath $ModulePath).Path)) {
    throw "Unexpected cmdlet assembly $binary"
}
$root = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString())
function Get-UserInput { param([string]$Name) $Name }
$definition = { function Get-UserInput { param([string]$Name) $Name } }

# Inspect only the AST. Never run generated code or open a designer.
function Read-References($File, $Issues, $Role) {
    if (![IO.File]::Exists($File)) { $Issues.Add("missing-$Role"); return }
    $errors = $null
    $ast = [Parser]::ParseFile($File, [ref]$null, [ref]$errors)
    if ($errors) { $Issues.Add("syntax-$Role") }
    $expected = if ($Role -eq 'logic') { '$Form1.ShowDialog()' } else { 'function InitializeComponent' }
    if (!$ast.Extent.Text.Contains($expected)) { $Issues.Add("content-$Role") }
    foreach ($dot in $ast.FindAll({param($a) $a -is [CommandAst] -and $a.InvocationOperator -eq [TokenKind]::Dot}, $true)) {
        $ref = $dot.CommandElements[0]
        if ($dot.Extent.Text -ceq '. $MyInvocation.InvocationName.Replace(''form.ps1'', ''form.designer.ps1'')') {
            # Simulate the legacy invocation with an absolute script path.
            $File.Replace('form.ps1', 'form.designer.ps1')
        } elseif ($dot.CommandElements.Count -eq 1 -and $ref -is [StringConstantExpressionAst]) {
            $ref.Value
        } elseif ($dot.CommandElements.Count -eq 1 -and $ref -is [ExpandableStringExpressionAst] -and
                  $ref.NestedExpressions.Count -eq 1 -and $ref.NestedExpressions[0].Extent.Text -eq '$PSScriptRoot' -and
                  $ref.Value.StartsWith('$PSScriptRoot\')) {
            Join-Path (Split-Path $File) $ref.Value.Substring('$PSScriptRoot\'.Length)
        } else { '<dynamic>' }
    }
}

function Test-Conversion {
    param([string]$Name, [string]$Set, [string]$OutputPath, [string]$Source = 'Get-UserInput.ps1', [switch]$Reject)
    $dir = Join-Path $root $Name
    $null = [IO.Directory]::CreateDirectory($dir)
    $inputFile = Join-Path $dir $Source
    $target = if ([string]::IsNullOrWhiteSpace($OutputPath)) { 'form.ps1' } else { $OutputPath }
    $logic = Join-Path $dir $target
    $designer = [IO.Path]::ChangeExtension($logic, 'designer.ps1')
    $null = [IO.Directory]::CreateDirectory((Split-Path $logic))
    $sentinel = Join-Path $dir 'unrelated.ps1'
    [IO.File]::WriteAllText($sentinel, '# keep')
    $parameters = @{}
    switch ($Set) {
        Path {
            [IO.File]::WriteAllText($inputFile, $definition.ToString())
            $parameters.Path = ".\$Source"
        }
        FunctionDefinition { $parameters.FunctionDefinition = $definition }
        Function { $parameters.Function = Get-Command Get-UserInput -CommandType Function }
        Cmdlet { $parameters.Cmdlet = Get-Command Get-Host -CommandType Cmdlet }
    }
    if ($PSBoundParameters.ContainsKey('OutputPath')) { $parameters.OutputPath = $OutputPath }
    if ($Reject -and $inputFile -ne $logic) { [IO.File]::WriteAllText($logic, '# keep') }
    $before = @{}
    foreach ($file in Get-ChildItem -LiteralPath $dir -File -Recurse) {
        $before[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName).Hash
    }

    $issues = [Collections.Generic.List[string]]::new()
    $errorText = $null
    Push-Location -LiteralPath $dir
    try {
        & $command @parameters
    } catch {
        $errorText = $_.Exception.Message
        if (!$Reject) { $issues.Add('cmdlet-error') }
    } finally { Pop-Location }

    foreach ($file in $before.Keys) {
        if (![IO.File]::Exists($file) -or (Get-FileHash -LiteralPath $file).Hash -ne $before[$file]) {
            $issues.Add('overwritten')
        }
    }
    $extra = @(Get-ChildItem -LiteralPath $dir -File -Recurse | Where-Object {
        !$before.ContainsKey($_.FullName) -and ($Reject -or $_.FullName -notin $logic,$designer)
    })
    if ($extra) { $issues.Add('unexpected-output') }
    if ($Reject) {
        if (!$errorText) { $issues.Add('not-rejected') }
        elseif (!$Baseline -and $errorText -notmatch 'OutputPath') { $issues.Add('wrong-error') }
    } else {
        $refs = @(Read-References $logic $issues logic)
        $designerRefs = @(Read-References $designer $issues designer)
        if ($designerRefs.Count -ne 1 -or $designerRefs[0] -cne 'InitializeComponent') {
            $issues.Add('unexpected-designer-reference')
        }
        if ($Set -eq 'Path' -and $refs[0] -cne $inputFile) { $issues.Add('source-reference') }
        $count = if ($Set -eq 'Path') { 2 } else { 1 }
        if ($refs.Count -ne $count -or $refs[-1] -cne $designer) { $issues.Add('designer-reference') }
    }
    Write-Host "$Name [$Set] $($issues -join ', ') $errorText"
    [pscustomobject]@{case=$Name; set=$Set; issues=$issues; error=$errorText}
}

$rows = @(
    Test-Conversion documented Path 'Get-UserInput.form.ps1'
    Test-Conversion uppercase Path 'Viewer.PS1'
    Test-Conversion parent Path 'folder.ps1\screen.ps1'
    Test-Conversion repeated Path 'report.ps1.v2.ps1'
    Test-Conversion apostrophe Path "Owner's View.ps1" "User's Input.ps1"
    Test-Conversion definition FunctionDefinition 'Custom screen.ps1'
    Test-Conversion function Function 'Function screen.Ps1'
    Test-Conversion cmdlet Cmdlet 'Cost $1 and `tick.ps1'
    Test-Conversion default FunctionDefinition
    Test-Conversion empty FunctionDefinition ''
    Test-Conversion whitespace FunctionDefinition '   '
    Test-Conversion logicCollision Path 'get-userinput.ps1' -Reject
    Test-Conversion designerCollision Path 'View.ps1' 'VIEW.Designer.ps1' -Reject
    Test-Conversion wrongSuffix Path 'notes.txt' -Reject
)
$bad = @($rows | Where-Object { $_.issues.Count })
[ordered]@{
    source = $env:SOURCE_SHA
    fix = $env:FIX_SHA
    workflow = $env:GITHUB_SHA
    powershell = $PSVersionTable.PSVersion.ToString()
    binarySHA256 = (Get-FileHash -LiteralPath $binary).Hash
    count = $rows.Count
    affected = $bad.Count
    cases = $rows
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ReportPath -Encoding utf8
if ($rows.Count -ne 14) { throw 'Expected fourteen cases' }
if ($Baseline) {
    $expected = @{
        documented='designer-reference'; uppercase='missing-designer'; parent='cmdlet-error'
        repeated='unexpected-output'; apostrophe='syntax-logic'; definition='designer-reference'
        function='missing-designer'; cmdlet='designer-reference'; whitespace='cmdlet-error'
        logicCollision='overwritten'; designerCollision='overwritten'; wrongSuffix='overwritten'
    }
    foreach ($row in $rows) {
        if ($expected.ContainsKey($row.case)) {
            if ($row.issues -notcontains $expected[$row.case]) { throw "Expected baseline issue in $($row.case)" }
        } elseif ($row.issues.Count) { throw "Expected working control in $($row.case)" }
    }
    if (($rows | Where-Object case -eq documented).error) { throw 'The documented command failed to run' }
} elseif ($bad.Count) {
    throw "$($bad.Count) conversion cases failed"
}
