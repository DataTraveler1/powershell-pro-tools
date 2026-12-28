using namespace System.Management.Automation.Language
using namespace System.Reflection.PortableExecutable
using namespace System.Reflection.Metadata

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

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$mode = 'candidate'
$package = @(Get-ChildItem "$env:PACKAGE_ROOT/vscode/powershellprotools/kit/*.vsix" -File)
if ($package.Count -ne 1) { throw 'One VSIX expected' }
$shipped = Join-Path $env:RUNNER_TEMP 'shipped'
[IO.Compression.ZipFile]::ExtractToDirectory($package[0].FullName,$shipped)
$reports = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool-reports").FullName
$bundle = "$shipped/extension/out/extension.js"
$modules = "$shipped/extension/Modules"
$assembly = "$modules/PowerShellProTools.VSCode/PowerShellProTools.VSCode.dll"
$cmdlets = "$modules/PowerShellProTools/PowerShellProTools.psd1"
$metadata = [ordered]@{source=$env:PRODUCT; harness=$env:GITHUB_SHA; tree=$env:TREE; files=@{}}
foreach ($file in $package[0].FullName,$bundle,$assembly,$cmdlets) {
    $metadata.files[[IO.Path]::GetFileName($file)] = (Get-FileHash -LiteralPath $file).Hash
}
$metadata | ConvertTo-Json -Depth 4 | Set-Content "$reports/inputs.json"
Import-Module $assembly -Force
Import-Module $cmdlets -Force
if ([PowerShellToolsPro.PoshToolsServer].Assembly.Location -ne (Resolve-Path $assembly).Path) { throw 'Wrong server' }
if ((Get-Command Merge-Script).ImplementingType.Assembly.Location -ne (Resolve-Path "$modules/PowerShellProTools/PowerShellToolsPro.Cmdlets.dll").Path) { throw 'Wrong cmdlet' }
$env:TEMP = $env:TMP = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool-temp").FullName
# Test only the guarded products. Keep the first output file locked against writes.
# Even a broken preflight then cannot get past File.WriteAllText to call the packager.
if ($env:PRODUCT -notin @('f006ea44e6d080da6df9e62a814cf8263d0b66ff','3ca52c1e05b87138cdfaa7b6036c57fda9abf56d')) { throw 'Guard check requires a reviewed product revision' }
$service = [PowerShellProTools.Host.FormGeneratorService]::new()
if (!$service.GetType().GetMethod('RequireDotNetSdk',[Reflection.BindingFlags]'Static,NonPublic')) { throw 'Missing preflight' }
$check = (New-Item -ItemType Directory "$env:RUNNER_TEMP/no-sdk").FullName
$source = Join-Path $check 'Sample.ps1'
$script = Join-Path $check 'Sample.form.ps1'
$designer = Join-Path $check 'Sample.form.designer.ps1'
$exe = Join-Path $check 'Sample.form.exe'
$files = @($source,$script,$designer,$exe)
[IO.File]::WriteAllText($source,'function Get-Fixture { param([string]$Name) "guard:$Name" }')
foreach ($file in $script,$designer,$exe) { [IO.File]::WriteAllText($file,'keep this original') }
$before = @(Get-FileHash -LiteralPath $files | ForEach-Object Hash)
$originalPath = $env:PATH
$lock = [IO.File]::Open($script,'Open','Read','Read')
try {
    $env:PATH = $check
    if (Get-Command dotnet.exe -CommandType Application -ErrorAction SilentlyContinue) { throw 'Unexpected dotnet' }
    $diagnostic = $null
    try { $service.GenerateWinForm($source,$script,$true) }
    catch { $diagnostic = $_.Exception.ToString() }
    if ($diagnostic -notmatch 'Generate Tool requires a working .NET SDK on PATH') { throw "Unexpected diagnostic $diagnostic" }
    $ordinary = Join-Path $check 'ordinary.ps1'
    $service.GenerateWinForm($source,$ordinary,$false)
    if (!(Test-Path $ordinary) -or !(Test-Path "$check/ordinary.designer.ps1")) { throw 'Nonpackaging regression' }
} finally {
    $env:PATH = $originalPath
    $lock.Dispose()
}
$after = @(Get-FileHash -LiteralPath $files | ForEach-Object Hash)
if (($before -join ',') -cne ($after -join ',') -or (Test-Path "$env:TEMP/dotnet-install.ps1")) { throw 'Originals changed or installer present' }
[ordered]@{ source=$env:PRODUCT; missingSdkRejected=$true; ordinaryForm=$true; before=$before; after=$after } |
    ConvertTo-Json | Set-Content "$reports/missing-sdk.json"
Write-Host 'Missing SDK rejected before file writes. All four original hashes preserved. Form-only request succeeded.'
$targetDir = (New-Item -ItemType Directory "$env:RUNNER_TEMP/cmdlet").FullName
$target = Join-Path $targetDir 'Output.ps1'
[IO.File]::WriteAllText($target,'original')
$null = New-Item -ItemType Directory "$targetDir/Output.designer.ps1"
$failed = $false
try { ConvertTo-WinForm -Path $source -OutputPath $target -ErrorAction Stop } catch { $failed = $true; Write-Host $_ }
$preserved = [IO.File]::ReadAllText($target) -ceq 'original'
[ordered]@{failed=$failed; preserved=$preserved} | ConvertTo-Json | Set-Content "$reports/cmdlet.json"
if (!$failed -or $preserved -ne ($env:REPAIRED -eq 'yes')) { throw 'Unexpected cmdlet result' }
$pipe = 'tool' + [guid]::NewGuid().ToString('N')
[PowerShellToolsPro.PoshToolsServer]::StartAsync($pipe)
$logger = [IO.Pipes.NamedPipeClientStream]::new('.',($pipe + '_log'),[IO.Pipes.PipeDirection]::In)
try {
    $logger.Connect(20000)
    $drain = $logger.CopyToAsync([IO.Stream]::Null)
    foreach ($node in 'node',$env:NODE12) {
        $version = & $node --version
        $dir = (New-Item -ItemType Directory "$env:RUNNER_TEMP/tool checks $version").FullName
        & $node "$PSScriptRoot/command.cjs" $bundle $pipe $dir "$reports/$version.json" $mode
        $resources = foreach ($case in 'clean','stale','repeated') {
            $relative = if ($case -eq 'repeated') { 'folder.ps1 name/Sample.ps1.form.exe' } else { "$case/Sample.form.exe" }
            $exe = Join-Path $dir $relative
            $record = [ordered]@{ case=$case; hash=(Get-FileHash -LiteralPath $exe).Hash }
            $script = Read-EmbeddedScript $exe $record
            $parseErrors = $null
            $ast = [Parser]::ParseInput($script,[ref]$null,[ref]$parseErrors)
            $record.functions = @($ast.FindAll({param($n) $n -is [FunctionDefinitionAst]},$true)|ForEach-Object Name)
            if ($parseErrors -or !$script.Contains("generate-marker:$case") -or $script.Contains('Sample.form.designer.ps1') -or
                !$script.Contains('$Form1.ShowDialog()') -or $record.functions -notcontains 'Get-Fixture' -or
                $record.functions -notcontains 'InitializeComponent') { throw "Unexpected embedded script in $exe" }
            $record
        }
        $resources | ConvertTo-Json -Depth 5 | Set-Content "$reports/resources-$version.json"
        Write-Host "Verified the three newly generated scripts without running the executables on $version"
    }
} finally { $logger.Dispose() }
