$ErrorActionPreference = 'Stop'
$results = Join-Path $env:RUNNER_TEMP 'sdk11-results'
$variant = $env:VARIANT
$root = Join-Path $env:RUNNER_TEMP "sdk11-fixtures-$variant"
$null = New-Item -ItemType Directory -Path $root,$results
if ($PSVersionTable.PSVersion.ToString() -ne '7.7.1' -or ![Environment]::Is64BitProcess) { throw 'Expected PowerShell 7.7.1 x64' }
$module = Import-Module "$env:RUNNER_TEMP/module/PowerShellProTools.psd1" -Force -PassThru
if (!$module.ExportedCmdlets.ContainsKey('Merge-Script')) { throw 'Missing Merge-Script' }

# The generated projects inherit the pinned SDK from RUNNER_TEMP/global.json.
$sdk = [version]'11.0.101'
Set-Location -LiteralPath $root
[Environment]::CurrentDirectory = $root
if ((dotnet --version) -ne $sdk.ToString()) { throw 'Unexpected packaging SDK' }
Write-Host "Host PowerShell $($PSVersionTable.PSVersion), packaging SDK $sdk, Windows $([Environment]::OSVersion.Version)"
$source = Join-Path $root 'Probe.ps1'
Copy-Item "$PSScriptRoot/Observe-Publish.targets" "$root/Directory.Build.targets"
Copy-Item "$PSScriptRoot/Observe-Load.ps1" $source
$moduleBase = Join-Path $PSHOME Modules
Copy-Item -LiteralPath "$env:RUNNER_TEMP/source.json" -Destination $results
@{path=[Environment]::ProcessPath;version=$PSVersionTable.PSVersion.ToString();moduleSource='packaging host';host=$PSHOME;moduleBase=$moduleBase;product=$env:CHECKOUT;validation=$env:GITHUB_SHA} | ConvertTo-Json | Set-Content "$results/environment.json"

function Get-AssemblyProvenance {
    param($Case, $ExtractionRoot)
    $capture = Join-Path $results $Case.Case
    $observed = Get-Content -LiteralPath "$capture/loaded.txt"
    $explicit = Get-Content -LiteralPath "$capture/explicit.txt"
    $files = Get-ChildItem -LiteralPath $ExtractionRoot -File -Recurse
    foreach ($name in 'System.Net.Http.WinHttpHandler','System.Security.Cryptography.Pkcs','System.Security.Cryptography.Xml') {
        $sources = @($Case.Published | Where-Object { ($_ -split '\|')[0] -eq "$name.dll" } | Sort-Object -Unique)
        $copies = @($files | Where-Object Name -eq "$name.dll")
        $natural = @($observed | Where-Object { $_.StartsWith("assembly|$name|") })
        $requested = @($explicit | Where-Object { $_.StartsWith("bound|$name|") })
        if ($sources.Count -ne 1 -or $copies.Count -ne 1 -or $requested.Count -ne 1) {
            throw "Incomplete origin for $name in $($Case.Case), inspect publish, extraction and explicit binding records"
        }
        $origin = ($sources[0] -split '\|')[1]
        $bound = $requested[0] -split '\|'
        $copy = $copies[0]
        $hash = (Get-FileHash -LiteralPath $origin).Hash
        $extracted = (Get-FileHash -LiteralPath $copy.FullName).Hash
        $loaded = (Get-FileHash -LiteralPath $bound[4]).Hash
        [pscustomobject]@{
            Case = $Case.Case
            Target = $Case.Package.PowerShellVersion
            Runtime = $Case.Runtime
            Assembly = $name
            Resolved = @($Case.Restored | Where-Object { $_.StartsWith("$name/") }) -join ','
            PublishSource = $origin
            PublishSHA256 = $hash
            ExtractedSHA256 = $extracted
            OriginalLoads = $natural.Count
            ExplicitPath = $bound[4]
            ExplicitSHA256 = $loaded
            AssemblyVersion = $bound[2]
            FileVersion = $bound[3]
            Matched = ($hash -eq $extracted -and $hash -eq $loaded -and $copy.FullName -eq $bound[4])
        }
    }
}

function Test-PackageCase {
    param([string]$Name, [string]$Framework, [string]$PowerShellVersion,
          [switch]$PortableRid, [switch]$Lightweight)
    $dest = Join-Path $root $Name
    $package = @{Enabled=$true; DotNetVersion=$Framework; PowerShellVersion=$PowerShellVersion}
    if ($PortableRid) { $package.RuntimeIdentifier = 'win-x64' }
    if ($Lightweight) { $package.Lightweight = $true }
    $env:PPT_CAPTURE = Join-Path $results $Name
    $env:PPT_EXPLICIT = Join-Path $env:PPT_CAPTURE 'explicit.txt'
    $env:PPT_LOADS = Join-Path $env:PPT_CAPTURE 'loaded.txt'
    $env:DOTNET_BUNDLE_EXTRACT_BASE_DIR = Join-Path $dest 'extracted'
    $null=New-Item -ItemType Directory -Path $env:PPT_CAPTURE
    $warningsFromStage = [Collections.Generic.List[string]]::new()
    $process=[PowerShellToolsPro.Packager.PackageProcess]::new()
    $process.Config.Package.Enabled = $true
    $process.Config.Package.DotNetVersion=$Framework
    $process.Config.Package.PowerShellVersion=$PowerShellVersion
    $stage=[PowerShellToolsPro.Packager.ValidateStage]::new()
    $stage.add_OnWarningMessage({param($sender,$message) $warningsFromStage.Add($message)})
    $null=$stage.Execute($process,$null)
    $warningsFromStage | Set-Content "$env:PPT_CAPTURE/validation.txt"
    $config = @{Root=$source; OutputPath=$dest; Package=$package}
    Write-Host "Testing $Name with $($package | ConvertTo-Json -Compress)"
    $messages = [Collections.Generic.List[string]]::new()
    $success = $false
    $exe = Join-Path $dest 'Probe.exe'
    try {
        Merge-Script -Config $config -Verbose -ErrorAction Continue *>&1 | ForEach-Object {
            if ($_ -is [PowerShellToolsPro.Packager.StageResult]) {
                $success = $_.Success -and $_.OutputFileName -eq $exe
            }
            $messages.Add($_.ToString())
        }
    } catch { $messages.Add($_.ToString()) }
    $log = $messages -join [Environment]::NewLine
    $log | Set-Content -LiteralPath "$results/$Name.log"
    $codes = @([regex]::Matches($log, 'error\s+([A-Z]+\d+)\b') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $built = $success -and (Test-Path -LiteralPath $exe -PathType Leaf)
    $runtime = ''
    $exitCode = $null
    $target = ''
    if (!$built) {
        $messages -split '\r?\n' | Where-Object { $_ -match 'error |Failed to build' } |
            Select-Object -Unique -First 8 | ForEach-Object { Write-Host $_ }
        if (!$codes.Count) { Write-Host $log }
        if (Test-Path -LiteralPath $dest) {
            $projects = @(Get-ChildItem -LiteralPath $dest -Filter Probe.csproj -Recurse -File)
            if ($projects.Count -eq 1) {
                $xml = Get-Content -LiteralPath $projects[0].FullName -Raw
                $xml | Set-Content -LiteralPath "$results/$Name.csproj"
                $target = ([xml]$xml).SelectSingleNode('//TargetFramework').InnerText
                Write-Host $xml
            }
        }
    } else {
        $env:PPT_MARKER = Join-Path $dest 'runtime.txt'
        $proc = Start-Process -FilePath $exe -WorkingDirectory $dest -WindowStyle Hidden -PassThru -RedirectStandardOutput "$results/$Name.stdout" -RedirectStandardError "$results/$Name.stderr"
        if (!$proc.WaitForExit(60000)) { $proc.Kill($true); Write-Host 'Executable timed out' }
        else { $exitCode = $proc.ExitCode }
        if (Test-Path -LiteralPath $env:PPT_MARKER) {
            $runtime = Get-Content -LiteralPath $env:PPT_MARKER -Raw
        } else {
            Get-Content -LiteralPath "$results/$Name.stderr" -TotalCount 15 | ForEach-Object { Write-Host $_ }
        }
    }
    $warnings = @($messages | Where-Object { $_ -match 'Unvalidated \.NET Version|Invalid version specified|Failed to find the developer pack' } | Sort-Object -Unique)
    $modulesZip = "$env:PPT_CAPTURE/Modules.zip"
    if (Test-Path -LiteralPath $modulesZip) {
        $archive = [IO.Compression.ZipFile]::OpenRead($modulesZip)
        try {
            $moduleFiles=foreach ($entry in $archive.Entries) {
                if (!$entry.Name) {continue}
                $stream = $entry.Open()
                try {$hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream))} finally { $stream.Dispose() }
                $local=Join-Path $moduleBase $entry.FullName
                $matchesLocal=(Test-Path -LiteralPath $local -PathType Leaf) -and (Get-FileHash -LiteralPath $local).Hash -eq $hash
                [pscustomobject]@{path=$entry.FullName;hash=$hash;matchesPathPwsh=$matchesLocal}
            }
            $moduleFiles | ConvertTo-Json | Set-Content "$env:PPT_CAPTURE/modules.json"
        } finally { $archive.Dispose() }
    }
    $loads = @(if(Test-Path -LiteralPath $env:PPT_LOADS){Get-Content -LiteralPath $env:PPT_LOADS})
    $affected='System.Net.Http.WinHttpHandler','System.Security.Cryptography.Pkcs','System.Security.Cryptography.Xml'
    $restored=@()
    if (Test-Path "$env:PPT_CAPTURE/project.assets.json"){
        $assets=Get-Content "$env:PPT_CAPTURE/project.assets.json" -Raw | ConvertFrom-Json -AsHashtable
        $restored=@($assets.libraries.Keys | Where-Object { ($_ -split '/')[0] -in $affected })
    }
    $extracted=@(if (Test-Path $env:DOTNET_BUNDLE_EXTRACT_BASE_DIR) {
        Get-ChildItem $env:DOTNET_BUNDLE_EXTRACT_BASE_DIR -Recurse -File | ForEach-Object {
            $version=if ($_.BaseName -in $affected) { $_.VersionInfo.FileVersion }
            [pscustomobject]@{Name=$_.Name; Path=[IO.Path]::GetRelativePath($env:DOTNET_BUNDLE_EXTRACT_BASE_DIR,$_.FullName); FileVersion=$version; Bytes=$_.Length}
        }
    })
    $extracted | ConvertTo-Json | Set-Content "$env:PPT_CAPTURE/extracted.json"
    $deploy=@(if (Test-Path "$env:PPT_CAPTURE/publish.txt") {Get-Content "$env:PPT_CAPTURE/publish.txt"})
    $record = [pscustomobject]@{
        StageWarnings=$warningsFromStage.ToArray()
        Variant=$env:VARIANT
        Mode=$(if (Test-Path "$env:PPT_CAPTURE/publish-mode.txt") { Get-Content "$env:PPT_CAPTURE/publish-mode.txt" })
        PublishCount=@($deploy | Sort-Object -Unique).Count
        ExtractionCount=$extracted.Count
        MatchingModuleFiles=@($moduleFiles | Where-Object matchesPathPwsh).Count
        ModuleFileCount=@($moduleFiles).Count
        Restored=$restored
        Published=@($deploy | Where-Object {$_ -match 'WinHttpHandler|Cryptography\.(Pkcs|Xml)\.'})
        Extracted=@($extracted | Where-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) -in $affected } | ForEach-Object { "$($_.Name) $($_.FileVersion)" })
        Loaded=@($loads | Where-Object { $_ -like 'assembly|*' -and ($_ -split '\|')[1] -in $affected })
        Imports=@($loads | Where-Object { $_ -notlike 'assembly|*' })
        Captured=($deploy.Count -gt 0 -and $loads.Count -gt 0 -and $extracted.Count -gt 0 -and (Test-Path "$env:PPT_CAPTURE/Probe.csproj") -and (Test-Path "$env:PPT_CAPTURE/project.assets.json"))
        CompatibilityWarnings=$warnings
        Diagnostics=@([regex]::Matches($log, '\b(?:warning|error)\s+([A-Z]+[0-9]+)\b') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        Advisories=@([regex]::Matches($log, 'GHSA-[a-z0-9-]+') | ForEach-Object Value | Sort-Object -Unique)
        Case=$Name; SDK=$sdk.ToString(); Package=$package; Built=$built; Errors=$codes
        FailedTarget=$target; ExitCode=$exitCode; Runtime=$runtime
        Ran=($built -and $exitCode -eq 0 -and $runtime.StartsWith("$PowerShellVersion|$($Framework.Split('-')[0].Substring(3))."))
    }
    $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$results/$Name.json"
    Write-Host ($record | ConvertTo-Json -Depth 5 -Compress)
    $record
}

$cases = @(
    Test-PackageCase desktop11 'net11.0' '7.7.1'
    Test-PackageCase desktop11Rid 'net11.0' '7.7.1' -PortableRid
    Test-PackageCase light11 'net11.0' '7.7.1' -Lightweight
    Test-PackageCase windows11 'net11.0-windows' '7.7.1'
    Test-PackageCase windows11Rid 'net11.0-windows' '7.7.1' -PortableRid
    Test-PackageCase light11Rid 'net11.0' '7.7.1' -PortableRid -Lightweight
    Test-PackageCase desktop10 'net10.0' '7.6.7'
    Test-PackageCase desktop10Rid 'net10.0' '7.6.7' -PortableRid
    Test-PackageCase light10 'net10.0' '7.6.7' -Lightweight
    Test-PackageCase windows10 'net10.0-windows' '7.6.7'
    Test-PackageCase windows10Rid 'net10.0-windows' '7.6.7' -PortableRid
    Test-PackageCase light10Rid 'net10.0' '7.6.7' -PortableRid -Lightweight
    Test-PackageCase desktop10Serviced 'net10.0' '7.6.11'
    Test-PackageCase desktop10ServicedRid 'net10.0' '7.6.11' -PortableRid
    Test-PackageCase light10Serviced 'net10.0' '7.6.11' -Lightweight
    Test-PackageCase windows10Serviced 'net10.0-windows' '7.6.11'
    Test-PackageCase windows10ServicedRid 'net10.0-windows' '7.6.11' -PortableRid
    Test-PackageCase light10ServicedRid 'net10.0' '7.6.11' -PortableRid -Lightweight
    Test-PackageCase desktop9 'net9.0' '7.5.0'
)
if ($cases.Count -ne 19) { throw 'Expected all nineteen results' }
$dll = [PowerShellToolsPro.Packager.Compiler].Assembly.Location
$expectedDll = Join-Path $env:RUNNER_TEMP "module/PowerShellToolsPro.Packager.dll"
if ($dll -ne [IO.Path]::GetFullPath($expectedDll)) { throw "Unexpected packager path $dll" }
$identity = [pscustomobject]@{
    Commit = $env:CHECKOUT
    Shell = $PSVersionTable.PSVersion.ToString()
    SDK = $sdk.ToString()
    Path = $dll
    SHA256 = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash
}
Write-Host ($identity | ConvertTo-Json -Compress)
$identity | ConvertTo-Json | Set-Content -LiteralPath "$results/assembly.json"
$cases | Format-Table Case, Built, Ran, Errors, FailedTarget, ExitCode, Runtime | Out-String -Width 160 | Write-Host
$cases | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$results/comparison.json"
$summary = @(
    "## Windows Merge-Script comparison ($variant)"
    "Packaging SDK $sdk, PowerShell $($PSVersionTable.PSVersion), $env:CHECKOUT"
    '| Case | Built | Ran | SDK diagnostics | Advisory IDs | PowerShell / .NET |'
    '|---|---|---|---|---|---|'
    foreach ($row in $cases) {
        "| $($row.Case) | $($row.Built) | $($row.Ran) | $($row.Diagnostics -join ', ') | $($row.Advisories.Count) | $($row.Runtime.Replace('|',' / ')) |"
    }
)
$summary >> $env:GITHUB_STEP_SUMMARY
if ($cases | Where-Object { !$_.Ran -or $_.Errors.Count -or !$_.Captured }) { throw 'Incomplete run, project or dependency inventory' }
if ($cases | Where-Object { @($_.Imports | Where-Object {$_ -like 'ok|*'}).Count -ne 2 }) { throw 'Module imports require investigation' }
$provenance = @(
    foreach ($row in $cases) {
        Get-AssemblyProvenance -Case $row -ExtractionRoot "$root/$($row.Case)/extracted"
    }
)
$provenance | Export-Csv -LiteralPath "$results/provenance.csv" -NoTypeInformation
$provenance | Format-Table Case,Assembly,FileVersion,OriginalLoads,Matched | Out-String -Width 160 | Write-Host
if ($provenance.Count -ne 57 -or ($provenance | Where-Object { !$_.Matched })) { throw 'Published, extracted and explicitly bound files differ' }
if ($identity.SHA256 -ne (Get-Content "$results/source.json" -Raw | ConvertFrom-Json).packagerSha256) { throw 'Packager changed after extraction' }

foreach ($row in $cases) {
    if ($row.StageWarnings.Count -ne 0 -or $row.CompatibilityWarnings.Count -ne 0) { throw "Incorrect target diagnostics for $($row.Case)" }
    if (!$row.ModuleFileCount -or $row.MatchingModuleFiles -ne $row.ModuleFileCount) { throw "Module provenance changed for $($row.Case)" }
    $tfm = $row.Package.DotNetVersion.Split('-')[0]
    if (!$row.Package.Lightweight) { $tfm += '-windows' }
    if ($row.Mode -ne "$tfm|win-x64|true|true|true") { throw "Unexpected target or extraction mode for $($row.Case)" }
    $expected = @('NETSDK1244')
    $advisories = @()
    if ($row.Package.PowerShellVersion -eq '7.6.7') {
        $expected += 'NU1902'
        $advisories += 'GHSA-8965-ccpx-x224'
        if ($row.Package.Lightweight) {
            $expected += 'NU1903'
            $advisories += 'GHSA-2fmv-rv2c-59x7','GHSA-7hqp-7c5m-4vq6','GHSA-846f-f764-76mx','GHSA-c399-9853-6jmj','GHSA-r955-8q5j-3h83'
        }
    }
    if (($expected -join ',') -ne ($row.Diagnostics -join ',') -or
        (($advisories | Sort-Object) -join ',') -ne ($row.Advisories -join ',')) { throw "Changed diagnostics or advisories for $($row.Case)" }
    if ($row.Package.PowerShellVersion -eq '7.6.11' -and 'System.Net.Http.WinHttpHandler/10.0.16' -notin $row.Restored) { throw 'Missing serviced package' }
}
'All 19 application cases ran, including the 7.6.7 advisory controls. All 57 assembly hashes matched.'
