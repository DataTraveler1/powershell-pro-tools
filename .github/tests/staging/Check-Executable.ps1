using namespace System.Management.Automation.Language
using namespace System.Reflection.PortableExecutable
using namespace System.Reflection.Metadata

param(
    [Parameter(Mandatory)][string]$ModuleRoot,
    [Parameter(Mandatory)][ValidateSet('original','candidate')][string]$Mode,
    [Parameter(Mandatory)][string]$Report
)

$ErrorActionPreference = 'Stop'
$cases = [Collections.Generic.List[object]]::new()
$summary = [ordered]@{ tree=$env:TREE; mode=$Mode; cases=$cases; failure=$null }

# Read the .NET Framework host's embedded script without loading or running it.
function Read-EmbeddedScript($File, $Record) {
    $stream = [IO.File]::OpenRead($File)
    try {
        $pe = [PEReader]::new($stream)
        try {
            $md = [PEReaderExtensions]::GetMetadataReader($pe)
            $Record.assembly = $md.GetString($md.GetAssemblyDefinition().Name)
            if ($Record.assembly -cne [IO.Path]::GetFileNameWithoutExtension($File)) { throw 'Unexpected assembly name' }
            $resources = @(foreach ($handle in $md.ManifestResources) {
                $item = $md.GetManifestResource($handle)
                if ($md.GetString($item.Name).EndsWith('.script.ps1')) { $item }
            })
            if ($resources.Count -ne 1) { throw "Found $($resources.Count) script resources in $File" }
            $Record.resource = $md.GetString($resources[0].Name)
            $rva = $pe.PEHeaders.CorHeader.ResourcesDirectory.RelativeVirtualAddress + [int]$resources[0].Offset
            $block = $pe.GetSectionData($rva)
            $length = [BitConverter]::ToInt32([byte[]]$block.GetContent(0,4),0)
            return [Text.Encoding]::UTF8.GetString([byte[]]$block.GetContent(4,$length)).TrimStart([char]0xfeff)
        } finally { $pe.Dispose() }
    } finally { $stream.Dispose() }
}

function Test-Executable([string]$Name) {
    $base = Join-Path $env:RUNNER_TEMP "exe-$Name-$([guid]::NewGuid())"
    $tmp = Join-Path $base 'temp'
    $out = Join-Path $base 'out'
    $null = New-Item -ItemType Directory -Path $tmp,$out -Force
    $record = [ordered]@{ case=$Name; folder=$base; passed=$false }
    $cases.Add($record)
    $oldTemp,$oldTmp = $env:TEMP,$env:TMP
    try {
        $env:TEMP = $env:TMP = $tmp
        if ([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -ne $tmp) { throw 'Temp isolation failed' }
        $leaf = "$Name.ps1"
        $protected = Join-Path $tmp $leaf
        $fixture = Join-Path $base 'Get-Fixture.ps1'
        $exe = Join-Path $out "$Name.exe"
        Set-Content -LiteralPath $fixture -Value 'function Get-Fixture { param([string]$Name) "staging-marker:$Name" }'
        $fixtureHash = (Get-FileHash -LiteralPath $fixture).Hash
        if ($Name -eq 'Plain') {
            # The original stage replaces this very input with its expanded contents.
            Set-Content -LiteralPath $protected -Value ". '$($fixture.Replace("'","''"))'","Get-Fixture -Name plain"
        } else {
            Set-Content -LiteralPath $protected -Value '# unrelated staging sentinel'
        }
        $record.before = (Get-FileHash -LiteralPath $protected).Hash
        if ($Name -eq 'Plain') {
            $config = @{
                Root=$protected; OutputPath=$out; Bundle=@{ Enabled=$true }
                Package=@{ Enabled=$true; RuntimeIdentifier='win-x64'; DotNetVersion='net472' }
            }
            $result = Merge-Script -Config $config -Verbose -ErrorAction Stop
            $record.returned = $result.OutputFileName
            if (!$result.Success -or $result.OutputFileName -cne $exe) { throw "Unexpected package result for $exe" }
        } else {
            $logic = Join-Path $out $leaf
            ConvertTo-WinForm -Path $fixture -OutputPath $logic -PackageAsExecutable -ErrorAction Stop -InformationAction Continue
            if (!(Test-Path -LiteralPath $logic) -or !(Test-Path -LiteralPath "$out/$Name.designer.ps1")) {
                throw 'Missing form source or designer'
            }
        }
        $record.after = (Get-FileHash -LiteralPath $protected).Hash
        $record.preserved = $record.before -eq $record.after
        $record.extra = @(Get-ChildItem -LiteralPath $tmp -Recurse -Force -File -Filter '*.ps1' |
            Where-Object FullName -ne $protected | ForEach-Object FullName)
        if ($record.preserved -ne ($Mode -eq 'candidate')) { throw "Unexpected protected file state for $protected" }
        if ($Mode -eq 'candidate' -and $record.extra.Count) { throw "Staged files left behind: $($record.extra)" }
        if ((Get-FileHash -LiteralPath $fixture).Hash -ne $fixtureHash) { throw 'Fixture changed' }
        $record.executables = @(Get-ChildItem -LiteralPath $out -File -Filter '*.exe' | ForEach-Object Name)
        if ($record.executables.Count -ne 1 -or $record.executables[0] -cne "$Name.exe") { throw "Expected exactly $exe" }
        $record.sha256 = (Get-FileHash -LiteralPath $exe).Hash
        $text = Read-EmbeddedScript $exe $record
        $errors = $null
        $ast = [Parser]::ParseInput($text,[ref]$null,[ref]$errors)
        if ($errors) { throw "Embedded script parse errors: $($errors.Message)" }
        $record.functions = @($ast.FindAll({param($x) $x -is [FunctionDefinitionAst]},$true) | ForEach-Object Name)
        if ($record.functions -notcontains 'Get-Fixture' -or !$text.Contains('staging-marker:') -or $text.Contains($fixture)) {
            throw 'Missing inlined function in executable'
        }
        if ($Name -eq 'Form' -and ($record.functions -notcontains 'InitializeComponent' -or
            !$text.Contains('$Form1.ShowDialog()') -or $text.Contains('Form.designer.ps1'))) {
            throw 'Missing inlined designer in form executable'
        }
        $record.passed = $true
        Write-Host ($record | ConvertTo-Json -Compress -Depth 5)
    } finally {
        $env:TEMP,$env:TMP = $oldTemp,$oldTmp
    }
}

try {
    $module = Import-Module (Join-Path $ModuleRoot 'PowerShellProTools.psd1') -PassThru -Force
    $summary.binary = $module.ExportedCmdlets['Merge-Script'].ImplementingType.Assembly.Location
    if ($summary.binary -ne (Resolve-Path -LiteralPath "$ModuleRoot/PowerShellToolsPro.Cmdlets.dll").Path) { throw 'Unexpected module' }
    Test-Executable Plain
    if ($env:TREE -eq 'all-37-fixed') { Test-Executable Form }
} catch {
    $summary.failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
    Write-Host ($summary | ConvertTo-Json -Depth 6)
    throw
} finally {
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Report -Encoding utf8
}
