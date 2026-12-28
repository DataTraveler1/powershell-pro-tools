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
$pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
$moduleBase = Join-Path $PSHOME Modules
@{path=$pwsh;version=(Get-Item $pwsh).VersionInfo.ProductVersion;moduleSource='packaging host';host=$PSHOME;moduleBase=$moduleBase;product=$env:CHECKOUT;validation=$env:GITHUB_SHA} | ConvertTo-Json | Set-Content "$results/environment.json"
$small = "$root/Minimal.ps1"
Set-Content $small '[IO.File]::WriteAllText($env:PPT_MINIMUM, $PSVersionTable.PSVersion.ToString())'
foreach ($name in 'implicit','explicit') {
    $settings=@{Enabled=$true}
    if ($name -eq 'explicit') { $settings.DotNetVersion='net472' }
    $messages=[Collections.Generic.List[string]]::new()
    $dest=Join-Path $root $name
    try { Merge-Script -Config @{Root=$small;OutputPath=$dest;Package=$settings} -Verbose -ErrorAction Continue *>&1 | ForEach-Object {$messages.Add($_.ToString())} } catch { $messages.Add($_.Exception.ToString()) }
    $messages | Set-Content "$results/$name.log"
    $env:PPT_MINIMUM = Join-Path $dest 'minimum.txt'
    if (Test-Path -LiteralPath "$dest/Minimal.exe") {
        $proc = Start-Process "$dest/Minimal.exe" -WorkingDirectory $dest -WindowStyle Hidden -PassThru
        if (!$proc.WaitForExit(30000)) { $proc.Kill($true); throw 'Minimal executable timed out' }
        if ($proc.ExitCode -ne 0 -or (Get-Content $env:PPT_MINIMUM -Raw) -notlike '5.1.*') { throw 'Minimal executable failed' }
        Write-Host "Minimal executable $name ran in Windows PowerShell 5.1"
    }
    [pscustomobject]@{name=$name;exe=(Test-Path "$dest/Minimal.exe");messages=@($messages|Where-Object {$_ -match 'Error|fail|reference|exception'} | Select-Object -Last 3)} | ConvertTo-Json | Set-Content "$results/$name.json"
}


function Test-PackageCase {
    param([string]$Name, [string]$Framework, [string]$PowerShellVersion,
          [switch]$PortableRid, [switch]$Lightweight)
    $dest = Join-Path $root $Name
    $package = @{Enabled=$true; DotNetVersion=$Framework; PowerShellVersion=$PowerShellVersion}
    if ($PortableRid) { $package.RuntimeIdentifier = 'win-x64' }
    if ($Lightweight) { $package.Lightweight = $true }
    $env:PPT_CAPTURE = Join-Path $results $Name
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
    '| Case | Built | Ran | SDK errors | Compatibility warnings | PowerShell / .NET |'
    '|---|---|---|---|---|---|'
    foreach ($row in $cases) {
        "| $($row.Case) | $($row.Built) | $($row.Ran) | $($row.Errors -join ', ') | $($row.CompatibilityWarnings.Count) | $($row.Runtime.Replace('|',' / ')) |"
    }
)
$summary >> $env:GITHUB_STEP_SUMMARY
foreach ($row in $cases) {
    if ($env:FIXED -eq 'yes' -and $row.Case -like '*11*' -and $row.CompatibilityWarnings.Count) {
        throw "Unexpected .NET 11 compatibility warning for $($row.Case)"
    }
    $bad11 = $row.Case -like '*11*' -and $env:FIXED -ne 'yes'
    $bad10 = $row.Case -like '*10*' -and $env:NET10FIX -ne 'yes'
    if (($bad11 -or $bad10) -and $row.Case -in 'desktop11Rid','desktop10Rid') {
        if ($row.Built -or $row.Errors -notcontains 'NETSDK1136' -or $row.FailedTarget -ne $row.Package.DotNetVersion) {
            throw "Missing Windows target failure not established for $($row.Case)"
        }
    } elseif (($bad11 -or $bad10) -and $row.Case -in 'desktop11','windows11','light11','desktop10','windows10','light10') {
        if ($row.Built -or $row.Errors -notcontains 'NETSDK1083' -or $row.FailedTarget -ne $row.Package.DotNetVersion -or
            !(Select-String -LiteralPath "$results/$($row.Case).log" -SimpleMatch "'win7-x64'" -Quiet)) {
            throw "Legacy RID failure not established for $($row.Case)"
        }
    } elseif (!$row.Ran -or $row.Errors.Count) { throw "Control failed for $($row.Case)" }
}
"Verified $($cases.Count) cases, $(@($cases | Where-Object Ran).Count) passed at runtime. $variant"

if ($cases | Where-Object { !$_.Captured }) { throw 'Missing generated project, publish, extraction or load inventory' }
if ($cases | Where-Object { @($_.Imports | Where-Object {$_ -like 'ok|*'}).Count -ne 2 }) { throw 'Module imports require investigation' }

foreach ($name in 'implicit','explicit') {
    $row = Get-Content "$results/$name.json" -Raw | ConvertFrom-Json
    if (!$row.exe -or $row.messages -match 'Failed to find the developer pack|Object reference') { throw "Minimal target failed $name" }
}
foreach ($row in $cases) {
    if ($row.StageWarnings.Count -ne 0 -or $row.CompatibilityWarnings.Count -ne 0) { throw "Incorrect target diagnostics for $($row.Case)" }
    if (!$row.ModuleFileCount -or $row.MatchingModuleFiles -ne $row.ModuleFileCount) { throw "Module provenance changed for $($row.Case)" }
    if ($row.Package.PowerShellVersion -eq '7.6.7') {
        if ('NU1902' -notin $row.Diagnostics -or [bool]$row.Package.Lightweight -ne ('NU1903' -in $row.Diagnostics)) { throw 'Advisory control changed' }
    } elseif ($row.Diagnostics -match '^NU19' -or $row.Advisories.Count) { throw "Unexpected advisory $($row.Case)" }
    if ($row.Package.PowerShellVersion -eq '7.6.11' -and 'System.Net.Http.WinHttpHandler/10.0.16' -notin $row.Restored) { throw 'Missing serviced package' }
    if ($env:VARIANT -eq 'native') {
        if ('NETSDK1244' -in $row.Diagnostics -or $row.Extracted.Count -ne 0 -or $row.Mode -notmatch '\|(?:false)?\|true\|true$') { throw 'Expected native-only extraction' }
    } elseif ('NETSDK1244' -notin $row.Diagnostics -or $row.Extracted.Count -ne 3) { throw 'Expected complete extraction' }
}
