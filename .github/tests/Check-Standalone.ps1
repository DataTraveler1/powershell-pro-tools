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

$reports = (New-Item "$env:RUNNER_TEMP/reports" -ItemType Directory).FullName
$results = @{}
$manifestFile = 'PowerShellToolsPro/Manifest/source.extension.vsixmanifest'
$sourceHash = (Get-FileHash $source).Hash
$labels = 'control','source-only','candidate'
foreach ($label in $labels) {
    Set-Location "$env:RUNNER_TEMP/$label"
    $needsLog = $env:PAIR -eq 'upstream'
    $original = $label -eq 'control'
    $fixed = $label -eq 'candidate'
    $obj = 'PowerShellToolsPro/obj/Release'
    $dll = "$obj/PowerShellToolsPro.dll"
    $pkg = "$obj/PowerShellToolsPro.pkgdef"
    $vsix = 'bin/Release/PowerShellToolsPro.vsix'
    if ((Test-Path PowerShellToolsPro/obj) -or (Test-Path $vsix) -or (Get-FileHash $source).Hash -cne $sourceHash) {
        throw 'Unexpected starting files'
    }
    $tracked = @(git diff --name-only HEAD)
    if ($label -eq 'source-only') {
        if ($tracked.Count -ne 1 -or $tracked[0] -cne $project) { throw 'Wrong intermediate revision' }
    } elseif ($tracked.Count) { throw "Expected clean $label" }
    $projectHash = (Get-FileHash $project).Hash
    $manifestHash = (Get-FileHash $manifestFile).Hash
    $xml = [xml](Get-Content $project -Raw)
    $manifest = [xml](Get-Content $manifestFile -Raw)
    $items = @($xml.Project.ItemGroup.Compile | Where-Object Include -eq 'Templating\PowerShellGenerator.cs')
    if ($items.Count -ne [int](!$original) -or $xml.Project.PropertyGroup[0].GeneratePkgDefFile -ne 'true' -or
        $xml.Project.PropertyGroup[0].CreateVsixContainer -ne 'True') { throw 'Unexpected registration inputs' }
    $absent = @($xml.Project.ItemGroup.ProjectReference | Where-Object Include | ForEach-Object {
        $full = [IO.Path]::GetFullPath($_.Include, "$($PWD.Path)\PowerShellToolsPro")
        if (!(Test-Path $full)) { [IO.Path]::GetRelativePath($PWD.Path,$full) }
    })
    Write-Host "$label unchanged missing references: $absent"
    if (Compare-Object @('FormDesigner\PSScriptPad.WinForm.csproj','Licensing\Licensing.csproj','PowerShellToolsPro.CodeConversion\PowerShellToolsPro.CodeConversion.csproj') $absent) {
        throw 'Review missing project references'
    }
    Write-Host "$label HEAD $(git rev-parse HEAD) project $projectHash manifest $manifestHash"
    msbuild $project @options -t:Restore
    $assets = Get-Content PowerShellToolsPro/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
    $libs = @($assets.libraries.Keys | Sort-Object)
    if ('Microsoft.VisualStudio.TextTemplating.VSHost.15.0/15.0.26228' -notin $libs -or
        $needsLog -ne ('log4net/3.3.0' -in $libs)) { throw "Unexpected VSHost or log4net on $label" }
    $libs | Set-Content "$reports/$label-libraries.txt"
    Write-Host "$label restored $($libs.Count) libraries, VSHost 15.0.26228, log4net $needsLog"
    $PSNativeCommandUseErrorActionPreference = $false
    $log = @(msbuild $project @options -t:Build 2>&1 | ForEach-Object { [string]$_ })
    $exit = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    $errors = @($log | Where-Object { $_ -match ':\s*error\b' })
    $errors | ForEach-Object { Write-Host "$label diagnostic $_" }
    $log | Where-Object { $_ -match 'PowerShellToolsPro ->|MSB9008|PowerShellGenerator\.cs' } | Select-Object -Last 8 | Write-Host
    Write-Host "$label Build exit $exit"
    if ((Get-FileHash $project).Hash -cne $projectHash -or (Get-FileHash $manifestFile).Hash -cne $manifestHash -or
        (Get-FileHash $source).Hash -cne $sourceHash) { throw 'Build altered registration inputs' }
    $metadata = @(Read-GeneratorMetadata (Resolve-Path $dll).Path | Sort-Object)
    $metadata | Set-Content "$reports/$label-metadata.txt"
    $metadata | ForEach-Object { Write-Host "$label $_" }
    if ($original) {
        if ($exit -ne 1 -or !($errors -match 'CreatePkgDef.*No Visual Studio registration attribute found') -or
            ($errors -notmatch 'Microsoft\.VsSDK\.targets.*: error\s*:') -or ($metadata -match '^type ') -or (Test-Path $vsix)) {
            throw 'Expected original CreatePkgDef failure and zero types'
        }
        Write-Host 'Original project reproduced CreatePkgDef with zero types and no VSIX'
        continue
    }
    if ("type $class" -notin $metadata -or @($metadata -match '^type ').Count -ne 1 -or
        @($metadata -match '^method ').Count -ne 4 -or !($metadata -match '^method GenerateCode ') -or
        !($metadata -match '^method GetDefaultExtension ') -or ($metadata -match '^assembly log4net ')) {
        throw 'Unexpected generator metadata'
    }
    $reg = Get-Content $pkg -Raw
    $reg | Set-Content "$reports/$label-registration.txt"
    Write-Host $reg
    foreach ($token in $class, 'FAE04EC1-301F-11D3-BF4B-00C04F79EFBC','164B10B9-B200-11D0-8C61-00A0C91E29D5',
        'C# PowerShell Generator','VB.NET PowerShell Generator','"CodeBase"="$PackageFolder$\PowerShellToolsPro.dll"',
        ('[$RootKey$\CLSID\{' + $guid + '}]')) {
        if ($reg -notmatch [regex]::Escape($token)) { throw "Missing registration $token" }
    }
    $clsid = '"CLSID"="{' + $guid + '}"'
    if ([regex]::Matches($reg,[regex]::Escape($clsid),'IgnoreCase').Count -ne 2 -or
        [regex]::Matches($reg,'"GeneratesDesignTimeSource"=dword:00000001').Count -ne 2) {
        throw 'Both languages must register the same class for design-time generation'
    }
    $results[$label] = @{ Metadata=$metadata; Registration=$reg }
    if (!$fixed) {
        if ($exit -ne 1 -or !$errors.Count -or ($errors -notmatch 'VSSDK1311:.*ProductArchitecture')) {
            throw 'Expected the original manifest to fail at architecture validation'
        }
        Write-Host 'Adding the source alone enabled registration but reproduced VSSDK1311'
        continue
    }
    if ($exit -or $errors.Count -or !(Test-Path $vsix)) {
        $log | Select-Object -Last 25 | Write-Host
        throw 'Real project did not complete VSIX packaging'
    }
    if ($reg -cne $results['source-only'].Registration -or
        (Compare-Object $results['source-only'].Metadata $metadata -CaseSensitive)) { throw 'Manifest edit affected the generator' }

    $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $vsix).Path)
    try {
        $paths = @($zip.Entries.FullName | Sort-Object)
        $paths | Set-Content "$reports/entries.txt"
        Write-Host "$label $($paths.Count) VSIX entries, log4net $($paths -match 'log4net')"
        if ($needsLog -ne [bool]($paths -match '(^|/)log4net\.dll$') -or
            (!$needsLog -and ($paths -match '(^|/)log4net\.'))) { throw 'Unexpected package dependency' }
        $reader = [IO.StreamReader]::new($zip.GetEntry('extension.vsixmanifest').Open())
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $text | Set-Content "$reports/manifest.xml"
        $packed = ([xml]$text).PackageManifest
        $identity = $packed.Metadata.Identity
        $target = $packed.Installation.InstallationTarget
        Write-Host "$($identity.Id) version $($identity.Version), target $($target.Version) arch $($target.ProductArchitecture)"
        Write-Host "Icon $($packed.Metadata.Icon) present: $($packed.Metadata.Icon -in $paths)"
        if ($identity.Id -cne $manifest.PackageManifest.Metadata.Identity.Id -or
            $identity.Version -ne (Get-Content poshtools.version.txt -Raw).Trim() -or
            $target.Version -ne '[14.0,17.0)' -or ($target.ProductArchitecture -and $target.ProductArchitecture -ne 'x86')) {
            throw 'Unexpected packaged identity or installation target'
        }
        foreach ($ext in 'dll','pkgdef') {
            $type = if ($ext -eq 'dll') { 'Microsoft.VisualStudio.MefComponent' } else { 'Microsoft.VisualStudio.VsPackage' }
            $output = if ($ext -eq 'dll') { $dll } else { $pkg }
            $assets = @($packed.Assets.Asset | Where-Object Type -eq $type)
            $entries = @($zip.Entries | Where-Object Name -eq "PowerShellToolsPro.$ext")
            Write-Host "$type path $($assets.Path) packaged $($entries.FullName)"
            if ($entries.Count -ne 1 -or $assets.Count -ne 1 -or $assets[0].Path.Replace('\','/') -ne $entries[0].FullName) {
                throw "Unresolved VSIX asset $type"
            }
            $stream = $entries[0].Open()
            try { $hash = (Get-FileHash -InputStream $stream).Hash } finally { $stream.Dispose() }
            if ($hash -cne (Get-FileHash $output).Hash) { throw "Packaged $ext differs from build output" }
            Write-Host "Verified $type SHA256 $hash"
        }
    } finally { $zip.Dispose() }
    git diff --exit-code HEAD -- PowerShellToolsPro PowerShellToolsPro.Shared
}
foreach ($label in 'source-only','candidate') {
    if (Compare-Object (Get-Content "$reports/control-libraries.txt") (Get-Content "$reports/$label-libraries.txt")) {
        throw "Restored libraries changed for $label"
    }
}
'Both failure stages reproduced. The fixed project registered C# and VB, produced the VSIX and packaged the exact DLL and pkgdef without changing restored dependencies.' | Tee-Object -FilePath $env:GITHUB_STEP_SUMMARY -Append
