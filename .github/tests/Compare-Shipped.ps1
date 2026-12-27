# Exercise the shipped solution on clean trees, independently of the standalone legacy build.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$probe = Join-Path $env:RUNNER_TEMP 'Observe-C3.targets'
@'
<Project>
  <Target Name="ObserveC3Inputs" BeforeTargets="CoreCompile">
    <WriteLinesToFile File="$(C3TraceDir)\$(MSBuildProjectName).txt"
      Lines="project|$(MSBuildProjectFullPath);@(ProjectReference->'edge|%(FullPath)');@(Compile->'source|%(FullPath)');@(ReferencePath->'ref|%(FullPath)')"
      Overwrite="false" />
  </Target>
</Project>
'@ | Set-Content -LiteralPath $probe

function Read-EntryText($Entry) {
    $reader = [IO.StreamReader]::new($Entry.Open())
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Get-ExtensionEvidence($File, $PackageGuid) {
    $archive = [IO.Compression.ZipFile]::OpenRead($File.FullName)
    try {
        $entries = $archive.Entries
        $forbidden = @($entries | Where-Object FullName -Match 'log4net|PowerGuiVsxLogConfig|(^|/)PowerShellToolsPro\.(dll|pdb|pkgdef|vsix)$')
        if ($forbidden) { throw "Unexpected legacy content in $File : $($forbidden.FullName)" }
        [xml]$manifest = Read-EntryText ($archive.GetEntry('extension.vsixmanifest'))
        $identity = $manifest.PackageManifest.Metadata.Identity
        $id = $identity.Id
        if ($id -notin 'PowerShellTools.VS2017','PowerShellTools.VS2022') { throw "Unexpected VSIX identity $id" }
        $pkgPaths = @($manifest.PackageManifest.Assets.Asset | Where-Object Type -eq 'Microsoft.VisualStudio.VsPackage' |
            ForEach-Object { $_.Path.Replace('\','/') })
        $registrations = foreach ($entry in $entries | Where-Object FullName -Match '\.pkgdef$') {
            $body = Read-EntryText $entry
            if ($body -match "(?im)^\[\S+\\Packages\\\{$PackageGuid\}\]\s*$" -and
                $body -match '(?i)"Class"\s*=\s*"PowerShellToolsPro\.ProToolsPackage"') {
                if ($entry.FullName -notin $pkgPaths) { throw "$id does not declare $($entry.FullName) as a package asset" }
                $entry.FullName
            }
        }
        if (@($registrations).Count -ne 1) { throw "$id missing a unique registration for ProToolsPackage $PackageGuid" }
        $primary = @($entries | Where-Object Name -eq "$($File.BaseName).dll")
        if ($primary.Count -ne 1) { throw "$id missing its primary assembly" }
        $stream = $primary[0].Open()
        $memory = [IO.MemoryStream]::new()
        try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
        $memory.Position = 0
        $pe = [Reflection.PortableExecutable.PEReader]::new($memory)
        try {
            $metadata = [Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
            $assembly = $metadata.GetAssemblyDefinition()
            $name = $metadata.GetString($assembly.Name)
            $types = foreach ($handle in $metadata.TypeDefinitions) {
                $type = $metadata.GetTypeDefinition($handle)
                if ($metadata.GetString($type.Name) -eq 'ProToolsPackage') { $metadata.GetString($type.Namespace) }
            }
            $refs = foreach ($handle in $metadata.AssemblyReferences) {
                $metadata.GetString($metadata.GetAssemblyReference($handle).Name)
            }
            if ($name -ne $File.BaseName -or 'PowerShellToolsPro' -notin @($types) -or
                'log4net' -in $refs -or 'PowerShellToolsPro' -in $refs) { throw "$id unexpected assembly or references" }
            Write-Host "$id $($identity.Version) has $name, $registrations, ProToolsPackage $PackageGuid and $($entries.Count) entries"
            "identity|$id|$($identity.Version)|$name|$($assembly.Version)|$registrations|$PackageGuid"
            foreach ($ref in $refs) { "reference|$id|$ref" }
        } finally { $pe.Dispose(); $memory.Dispose() }
        foreach ($entry in $entries) {
            # OPC assigns a random name to the properties entry.
            $key = $entry.FullName -replace '^package/services/metadata/core-properties/[^/]+\.psmdcp$', 'package/services/metadata/core-properties/properties.psmdcp'
            "entry|$id|$key"
        }
    } finally { $archive.Dispose() }
}

$evidence = @{}
foreach ($kind in 'control','candidate') {
    Push-Location "$env:RUNNER_TEMP/$kind"
    try {
        Write-Host "$kind at $(git rev-parse HEAD)"
        $legacy = 'PowerShellToolsPro/PowerShellToolsPro.csproj'
        [xml]$project = Get-Content $legacy -Raw
        $logging = @($project.Project.ItemGroup.PackageReference | Where-Object Include -eq 'log4net')
        $expectedCount = if ($env:PAIR -eq 'upstream') { 1 } else { 0 }
        if ($logging.Count -ne $expectedCount -or ($logging.Count -and $logging[0].Version -ne '3.3.0')) {
            throw 'The standalone registration patch must preserve the log4net choice on each base'
        }
        if ((Get-Content PowerShellTools.sln -Raw) -match 'PowerShellToolsPro\.csproj|25DBA8EE-B7F1-4711-A8E9-1627B720CC52') {
            throw 'C3 is listed in the active solution'
        }
        if (Test-Path PowerShellToolsPro/obj) { throw 'Standalone outputs already present in solution checkout' }
        $guid = [regex]::Match((Get-Content PowerShellTools.Shared/ProToolsPackage.cs -Raw), 'PackageGuidString\s*=\s*"([\da-fA-F-]{36})"').Groups[1].Value
        if ($guid -ne 'e6d9f061-7054-42d0-b665-1e4c966129f3') { throw "Check active package GUID $guid" }
        $trace = (New-Item -ItemType Directory -Path "$env:RUNNER_TEMP/trace-$kind").FullName
        if ($env:PAIR -eq 'integrated') {
            dotnet restore PowerShellTools.sln --locked-mode --verbosity quiet
            git diff --exit-code HEAD -- '*/packages.lock.json'
        } else {
            dotnet restore PowerShellTools.sln --verbosity quiet
        }
        nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
        $version = ([xml](Get-Content Build/Common.Build.settings -Raw)).Project.PropertyGroup[1].appveyor_build_version
        .\PowerShellTools\prebuild.ps1 -Version $version
        .\PowerShellTools.2022\prebuild.ps1 -Version $version
        dotnet publish -f net472 -c Release .\IronmanPowerShellHost\IronmanPowerShellHost.csproj -v quiet
        $devenv = .\Build\vswhere.exe -latest -property productPath | Split-Path
        msbuild PowerShellTools.sln -p:Configuration=Release -p:Platform="Any CPU" -p:DevEnvDir="$devenv" "-p:CustomAfterMicrosoftCommonTargets=$probe" "-p:C3TraceDir=$trace" -verbosity:minimal
        if (Test-Path PowerShellToolsPro/obj) { throw 'Solution restore or build produced legacy intermediates' }
        $graph = foreach ($file in Get-ChildItem $trace -File -Filter '*.txt') {
            $lines = Get-Content $file.FullName
            if ($lines -match '[\\/]PowerShellToolsPro[\\/]|[\\/]PowerShellToolsPro\.dll$|[\\/]log4net\.dll$') {
                throw "Found C3 or log4net inputs in $($file.Name)"
            }
            foreach ($line in $lines -match '^(project|edge)\|') {
                # WPF creates a new random suffix for its temporary markup project.
                $row = "$($file.BaseName)|$line" -replace [regex]::Escape($PWD.Path), '<checkout>'
                $row -replace '_[a-z0-9]+_wpftmp', '_generated_wpftmp'
            }
        }
        foreach ($name in 'PowerShellTools','PowerShellTools.2022') {
            $inputs = Get-Content "$trace/$name.txt"
            if (!($inputs -match '^source\|.*[\\/]PowerShellTools\.Shared[\\/]ProToolsPackage\.cs$')) {
                throw "Missing active ProToolsPackage source in $name"
            }
        }
        $projects = @($graph -match '\|project\|' | Sort-Object -Unique)
        if ($projects.Count -lt 2) { throw 'Missing compiler input trace' }
        $projects | ForEach-Object { Write-Host "$kind $_" }
        $files = @(Get-ChildItem bin/Release -Filter 'PowerShellTools.*.vsix' -File)
        if ($files.Count -ne 2) { throw "Expected both active VSIX packages, got $($files.Count)" }
        $records = @(foreach ($file in $files) { Get-ExtensionEvidence $file $guid })
        foreach ($id in 'PowerShellTools.VS2017','PowerShellTools.VS2022') {
            if (!($records -like "identity|$id|*")) { throw "Missing $id" }
        }
        $evidence[$kind] = @($graph | Sort-Object -Unique) + $records
        Write-Host "$kind traced $($projects.Count) projects. No legacy project outputs, C3 references or log4net inputs found."
    } finally { Pop-Location }
}
$delta = Compare-Object $evidence.control $evidence.candidate -CaseSensitive
if ($delta) { $delta | Select-Object -First 25 | Format-Table; throw 'Shipped build evidence differs' }
Write-Host "Matched project and reference graph, registrations, identities, assembly reference names and $(@($evidence.control -match '^entry\|').Count) normalized VSIX paths."
