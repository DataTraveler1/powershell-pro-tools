# Supplemental only. The real legacy project does not compile its own generator.
# Add that existing source through a runner-side import. Keep the original project
# references, VSSDK registration, target framework and VSIX manifest intact.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellToolsPro/PowerShellToolsPro.csproj'
$source = 'PowerShellToolsPro/Templating/PowerShellGenerator.cs'
$class = 'PowerShellToolsPro.Templating.PowerShellGenerator'
$guid = '52B316AA-1997-4c81-9969-83604C09EEB4'
$options = @('-nologo','-m:1','-verbosity:minimal','-p:Configuration=Release','-p:Platform=AnyCPU',
    '-p:DeployExtension=false','-p:SignAssembly=false','-p:DelaySign=false')

function Read-GeneratorMetadata([string]$File) {
    $stream = [IO.File]::OpenRead($File)
    $pe = [System.Reflection.PortableExecutable.PEReader]::new($stream)
    try {
        $reader = [System.Reflection.Metadata.PEReaderExtensions]::GetMetadataReader($pe)
        foreach ($handle in $reader.TypeDefinitions) {
            $t = $reader.GetTypeDefinition($handle)
            $name = $reader.GetString($t.Name)
            if ($name -eq '<Module>') { continue }
            $fullName = $reader.GetString($t.Namespace) + '.' + $name
            "type $fullName"
            if ($fullName -ne $class) { continue }
            foreach ($method in $t.GetMethods()) {
                $m = $reader.GetMethodDefinition($method)
                $body = [System.Reflection.Metadata.PEReaderExtensions]::GetMethodBody($pe,$m.RelativeVirtualAddress)
                "method $($reader.GetString($m.Name)) $([Convert]::ToHexString($body.GetILBytes()))"
            }
        }
        foreach ($handle in $reader.AssemblyReferences) {
            $r = $reader.GetAssemblyReference($handle)
            "assembly $($reader.GetString($r.Name)) $($r.Version)"
        }
    } finally { $pe.Dispose(); $stream.Dispose() }
}

$vswhere = Join-Path $env:RUNNER_TEMP 'control/Build/vswhere.exe'
$install = & $vswhere -latest -products '*' -property installationPath
if (!$install) { throw 'No Visual Studio installation found' }
$ide = Join-Path $install 'Common7/IDE'
$hosts = @(Get-ChildItem -LiteralPath $ide -Recurse -Filter 'Microsoft.VisualStudio.TextTemplating.VSHost*.dll' -File |
    Where-Object { $_.Name -notlike '*.resources.dll' } |
    Sort-Object @{Expression={ $_.Name -eq 'Microsoft.VisualStudio.TextTemplating.VSHost.15.0.dll' }; Descending=$true}, FullName)
$hostDll = $null
foreach ($file in $hosts) {
    Write-Host "Checking installed SDK assembly $($file.FullName)"
    if ('type Microsoft.VisualStudio.TextTemplating.VSHost.BaseCodeGeneratorWithSite' -in (Read-GeneratorMetadata $file.FullName)) {
        $hostDll = $file
        break
    }
}
$reference = if ($hostDll) {
    $id = [Reflection.AssemblyName]::GetAssemblyName($hostDll.FullName)
    Write-Host "Using $($id.FullName) from $($hostDll.FullName)"
    '<Reference Include="{0}"><HintPath>{1}</HintPath><Private>true</Private></Reference>' -f $id.Name, [Security.SecurityElement]::Escape($hostDll.FullName)
} else {
    Write-Host 'No installed VSHost assembly exposes the generator base. Use the Microsoft VSHost 15.0 package on both sides of this probe only.'
    '<PackageReference Include="Microsoft.VisualStudio.TextTemplating.VSHost.15.0" Version="16.10.31321.278" />'
}
$import = Join-Path $env:RUNNER_TEMP 'C3-Generator.targets'
@'
<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <ItemGroup Condition="'$(MSBuildProjectName)' == 'PowerShellToolsPro'">
    <Compile Include="Templating\PowerShellGenerator.cs" />
    __REFERENCE__
  </ItemGroup>
</Project>
'@ -replace '__REFERENCE__', $reference | Set-Content -LiteralPath $import -Encoding utf8
$options += "-p:CustomAfterMicrosoftCommonTargets=$import"

function Test-SupplementalGenerator([string]$Label) {
    Push-Location (Join-Path $env:RUNNER_TEMP $Label)
    try {
        Write-Host "Supplemental generator only, $Label $(git rev-parse HEAD)"
        $sourceHash = (Get-FileHash $source).Hash
        if (Select-String -Path $project -Pattern 'PowerShellGenerator\.cs') { throw 'The generator is already included' }
        $PSNativeCommandUseErrorActionPreference = $false
        foreach ($phase in 'Restore','Build') {
            $log = @(msbuild $project @options "-t:$phase" 2>&1)
            $code = $LASTEXITCODE
            Write-Host "$Label $phase exit $code"
            $log | Where-Object { $_ -match 'error |MSB9008|VSHost|PowerShellGenerator\.cs|PowerShellToolsPro ->' } |
                Select-Object -First 24 | ForEach-Object { Write-Host $_ }
            if ($code -and $phase -eq 'Restore') { throw 'Supplemental restore failed' }
        }
        $PSNativeCommandUseErrorActionPreference = $true
        git diff --exit-code HEAD -- $source $project PowerShellToolsPro.Shared
        $assets = Get-Content PowerShellToolsPro/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
        $logging = @($assets.libraries.Keys -match '^log4net/')
        Write-Host "$Label $($assets.libraries.Count) assets, log4net $logging"
        if (($Label -eq 'control' -and ($logging -join '') -ne 'log4net/3.3.0') -or
            ($Label -eq 'candidate' -and $logging.Count)) { throw 'Unexpected logging graph' }
        $binary = Get-Item -LiteralPath PowerShellToolsPro/obj/Release/PowerShellToolsPro.dll
        $metadata = @(Read-GeneratorMetadata $binary.FullName | Sort-Object)
        $metadata | ForEach-Object { Write-Host "$Label $_" }
        if ("type $class" -notin $metadata -or !($metadata -match '^method GenerateCode ') -or
            !($metadata -match '^method GetDefaultExtension ') -or ($metadata -match '^assembly log4net ')) {
            throw 'Unexpected generator, method or assembly-reference metadata'
        }

        $roots = @('PowerShellToolsPro/obj/Release','bin/Release') | Where-Object { Test-Path $_ }
        $pkg = Get-ChildItem -Path $roots -Recurse -File -Filter 'PowerShellToolsPro.pkgdef' | Select-Object -First 1
        if (!$pkg) { throw 'VSSDK did not emit generator registration' }
        $reg = (Get-Content -LiteralPath $pkg.FullName -Raw).Replace($PWD.Path,'<checkout>')
        foreach ($token in $guid, $class, 'FAE04EC1-301F-11D3-BF4B-00C04F79EFBC','164B10B9-B200-11D0-8C61-00A0C91E29D5') {
            if ($reg -notmatch [regex]::Escape($token)) { throw "Missing registration $token" }
        }
        Write-Host "$Label registered $class and C#/VB generators in $($pkg.FullName)"
        if ($code) { throw 'Supplemental MSBuild did not finish packaging' }
        $vsix = Get-ChildItem -Path $roots -Recurse -File -Filter 'PowerShellToolsPro.vsix' | Select-Object -First 1
        if (!$vsix) { throw 'No supplemental VSIX found' }
        $zip = [IO.Compression.ZipFile]::OpenRead($vsix.FullName)
        try {
            $entries = @($zip.Entries.FullName)
            Write-Host "$Label $($entries.Count) entries, logging files $($entries -match 'log4net')"
            foreach ($ext in 'dll','pkgdef') {
                $entry = $zip.Entries | Where-Object { $_.Name -eq "PowerShellToolsPro.$ext" } | Select-Object -First 1
                if (!$entry) { throw "Missing packaged $ext" }
                $payload = $entry.Open()
                try {
                    $fileHash = (Get-FileHash -InputStream $payload).Hash
                    $built = if ($ext -eq 'dll') { $binary.FullName } else { $pkg.FullName }
                    if ($fileHash -ne (Get-FileHash -LiteralPath $built).Hash) { throw "Wrong packaged $ext" }
                } finally { $payload.Dispose() }
            }
            if ($Label -eq 'candidate' -and ($entries -match '(^|/)log4net\.')) { throw 'Unexpected packaged log4net' }
        } finally { $zip.Dispose() }
        return [ordered]@{ Source = $sourceHash; Metadata = $metadata; Registration = $reg } | ConvertTo-Json -Compress -Depth 4
    } finally { Pop-Location }
}

$outputs = @{}
foreach ($kind in 'control','candidate') {
    try { $outputs[$kind] = Test-SupplementalGenerator $kind }
    catch { Write-Warning "$kind supplemental failure $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
}
if ($outputs.Count -ne 2 -or !$outputs.control -or !$outputs.candidate) { throw 'Incomplete generator probe' }
if ($outputs.control -cne $outputs.candidate) { throw 'Generator inputs, metadata, IL or registration differ' }
Write-Host 'Supplemental generator source, assembly references, method IL, registration and package checks passed. The unchanged project still omits its generator.'
