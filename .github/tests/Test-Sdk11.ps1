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
Set-Content -LiteralPath $source -Value '[IO.File]::WriteAllText($env:PPT_MARKER, "$($PSVersionTable.PSVersion)|$([Environment]::Version)")'

function Test-PackageCase {
    param([string]$Name, [string]$Framework, [string]$PowerShellVersion,
          [switch]$PortableRid, [switch]$Lightweight)
    $dest = Join-Path $root $Name
    $package = @{Enabled=$true; DotNetVersion=$Framework; PowerShellVersion=$PowerShellVersion}
    if ($PortableRid) { $package.RuntimeIdentifier = 'win-x64' }
    if ($Lightweight) { $package.Lightweight = $true }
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
    $record = [pscustomobject]@{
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
    Test-PackageCase desktop9 'net9.0' '7.5.0'
)
if ($cases.Count -ne 13) { throw 'Expected all thirteen results' }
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
