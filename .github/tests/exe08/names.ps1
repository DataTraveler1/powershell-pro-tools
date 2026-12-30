using namespace System.Reflection.PortableExecutable
using namespace System.Reflection.Metadata
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:BUNDLE -notin 'on','off') { throw 'Runner-only fixture' }
$root = (New-Item -ItemType Directory -Path (Join-Path $env:RUNNER_TEMP 'ordinary-files')).FullName
$module = Import-Module "$env:RUNNER_TEMP/module/PowerShellProTools.psd1" -Force -PassThru
if ($module.ExportedCmdlets['Merge-Script'].ImplementingType.Assembly.Location -ne "$env:RUNNER_TEMP\module\PowerShellToolsPro.Cmdlets.dll") {throw 'Unexpected cmdlet'}
$rows = [Collections.Generic.List[object]]::new()
$report = [ordered]@{product=$env:PRODUCT; validation=$env:GITHUB_SHA; mode=$env:MODE; bundle=$env:BUNDLE; sdk=(dotnet --version); observations=$rows}

# Use metadata only. No generated application or embedded script is executed.
function Read-EmbeddedMarker([string]$File) {
    $stream = [IO.File]::OpenRead($File)
    try {
        $pe = [PEReader]::new($stream)
        try {
            $metadata = [PEReaderExtensions]::GetMetadataReader($pe)
            $resources = @(foreach ($handle in $metadata.ManifestResources) {
                $item = $metadata.GetManifestResource($handle)
                if ($metadata.GetString($item.Name).EndsWith('.script.ps1')) { $item }
            })
            if ($resources.Count -ne 1) { throw "Expected one script in $File" }
            $rva = $pe.PEHeaders.CorHeader.ResourcesDirectory.RelativeVirtualAddress + [int]$resources[0].Offset
            $block = $pe.GetSectionData($rva)
            $length = [BitConverter]::ToInt32([byte[]]$block.GetContent(0,4),0)
            $scriptText = [Text.Encoding]::UTF8.GetString([byte[]]$block.GetContent(4,$length))
            if ($scriptText -notmatch 'fixture-[a-z-]+') {throw 'Missing fixture marker'}
            return $Matches[0]
        } finally { $pe.Dispose() }
    } finally { $stream.Dispose() }
}
function Invoke-NamedFixture([string]$Label,[string]$Stem,[string]$Folder,[switch]$Explicit,[string]$Extension='ps1',[string]$OutputName='') {
    $dir = Join-Path $root $Folder
    $out = (New-Item -ItemType Directory -Path (Join-Path $dir 'output') -Force).FullName
    $source = Join-Path $dir "$Stem.$Extension"
    $expected = Join-Path $out "$Stem.exe"
    $marker = "fixture-$Label"
    [IO.File]::WriteAllText($source,"Write-Output '$marker'")
    $inputHash = (Get-FileHash -LiteralPath $source).Hash
    $before = if ([IO.File]::Exists($expected)) { (Get-FileHash -LiteralPath $expected).Hash }
    $config = @{
        Root=$source; OutputPath=$out; Bundle=@{Enabled=($env:BUNDLE -eq 'on')}
        Package=@{ Enabled=$true; RuntimeIdentifier='win-x64'; DotNetVersion='net472' }
    }
    if ($Explicit) { $config.Package.OutputName=$Stem }
    if ($OutputName) { $config.Package.OutputName = $OutputName }
    if ($Label -eq 'redirected') {
        [IO.File]::WriteAllText((Join-Path $dir 'Directory.Build.props'),'<Project><PropertyGroup><AssemblyName>Alternate</AssemblyName></PropertyGroup></Project>')
    }
    $held=$null
    $result=$null
    $failure=$null
    $messages=@()
    try {
        if ($Label -eq 'locked') { $held = [IO.File]::Open($expected,'Open','Read','Read') }
        $messages = @(Merge-Script -Config $config -Verbose -ErrorAction Stop 4>&1)
        $result = $messages | Where-Object {$_ -isnot [Management.Automation.VerboseRecord]} | Select-Object -Last 1
    } catch { $failure = $_.Exception.Message.Replace($root,'<fixture>') }
    finally { if ($held) { $held.Dispose() } }
    $transcript = ($messages | Where-Object {$_ -is [Management.Automation.VerboseRecord]} | ForEach-Object Message) -join [Environment]::NewLine
    $projects = @([regex]::Matches($transcript,'[a-zA-Z0-9_.-]+\.csproj') | ForEach-Object Value | Sort-Object -Unique)
    $built = @([regex]::Matches($transcript,'[a-zA-Z0-9_.-]+\.exe\b') | ForEach-Object Value | Sort-Object -Unique)
    $exists = [IO.File]::Exists($expected)
    $after = if ($exists) { (Get-FileHash -LiteralPath $expected).Hash }
    $actual = if ($exists) { Read-EmbeddedMarker $expected }
    $row = [ordered]@{
        case=$Label; script=[IO.Path]::GetFileName($source); outputName=$config.Package.OutputName; lockAcquired=($null -ne $held)
        returnedSuccess=($true -eq $result.Success); returned=[IO.Path]::GetFileName([string]$result.OutputFileName)
        published=@(Get-ChildItem -LiteralPath $out -File -Filter '*.exe' | ForEach-Object Name)
        expected=[IO.Path]::GetFileName($expected); exists=$exists; before=$before; after=$after
        requestedMarker=$marker; actualMarker=$actual; current=($actual -eq $marker)
        inputPreserved=($inputHash -eq (Get-FileHash -LiteralPath $source).Hash)
        projectsInMessages=$projects; executableNamesInMessages=$built; error=$failure
    }
    $rows.Add($row)
    Write-Host ($row | ConvertTo-Json -Depth 5 -Compress)
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$env:RUNNER_TEMP/observed.json"
}
Invoke-NamedFixture 'ordinary' 'Report' 'ordinary'
Invoke-NamedFixture 'upper' 'ReportPS1' 'upper'
Invoke-NamedFixture 'absent' 'Reportps1' 'absent'
Invoke-NamedFixture 'previous' 'Reportps1' 'repeat' -Explicit
Invoke-NamedFixture 'implicit' 'Reportps1' 'repeat'
Invoke-NamedFixture 'explicit' 'Reportps1' 'repeat' -Explicit
Invoke-NamedFixture 'inner' 'Report.ps1.Revision' 'inner'
Invoke-NamedFixture 'extension' 'Mixed' 'extension' -Extension 'PS1'
Invoke-NamedFixture 'explicit-inner' 'Tool.exe.Copy' 'explicit-inner' -OutputName 'Tool.exe.Copy.exe'
Invoke-NamedFixture 'explicit-case' 'Utility' 'explicit-case' -OutputName 'Utility.EXE'
Invoke-NamedFixture 'locked' 'Reportps1' 'repeat' -Explicit
Invoke-NamedFixture 'redirected' 'Reportps1' 'repeat' -Explicit
Invoke-NamedFixture 'subdirectory' 'Report' 'subdirectory' -OutputName 'nested\Report.exe'
foreach ($row in $rows) {
    if (!$row.inputPreserved) { throw 'Changed source' }
    $required = $row.case -in 'ordinary','upper','previous','explicit'
    if ($env:MODE -eq 'candidate' -and $row.case -notin 'locked','redirected','subdirectory') { $required=$true }
    if ($required -and (!$row.current -or !$row.returnedSuccess -or $row.returned -cne $row.expected -or
        $row.published.Count -ne 1 -or $row.published[0] -cne $row.expected)) { throw "Positive control failed $($row.case)" }
    if ($row.case -in 'locked','redirected' -and (!$row.before -or $row.before -ne $row.after -or $row.actualMarker -ne 'fixture-explicit')) {
        throw "Prior package lost on $($row.case)"
    }
    if ($row.case -eq 'locked' -and (!$row.lockAcquired -or $row.returnedSuccess -or !$row.error)) {throw 'Lock control'}
    if ($env:MODE -eq 'candidate' -and $row.case -eq 'redirected' -and ($row.returnedSuccess -or $row.error -notmatch 'expected non-empty executable')) {
        throw 'Alternate output should have been refused'
    }
    if ($env:MODE -eq 'candidate' -and $row.case -eq 'subdirectory' -and ($row.returnedSuccess -or $row.error -notmatch 'without a directory' -or $row.published.Count)) {
        throw 'Expected a file name only'
    }
}
if ($rows[4].before -ne $rows[3].after -or $rows[4].after -ne $rows[5].before) {throw 'Inconsistent output chain'}
if ($env:MODE -eq 'control') {
    if (!$rows[2].returnedSuccess -or $rows[2].exists) { throw 'Missing-output control did not reproduce' }
    if (!$rows[4].returnedSuccess -or $rows[4].actualMarker -ne 'fixture-previous' -or $rows[4].before -ne $rows[4].after) { throw 'Stale-output control did not reproduce' }
    if (!$rows[11].returnedSuccess) { throw 'Alternate output control did not reproduce' }
}
