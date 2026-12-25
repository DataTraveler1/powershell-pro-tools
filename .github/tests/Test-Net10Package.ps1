param([switch]$Candidate)

$ErrorActionPreference = 'Stop'
$results = Join-Path $env:RUNNER_TEMP 'net10-results'
$variant = if ($Candidate) { 'fix' } else { 'base' }
$results = Join-Path $results $variant
$root = Join-Path $env:RUNNER_TEMP "net10-fixtures-$variant"
$null = New-Item -ItemType Directory -Path $root,$results
$module = Import-Module "$env:RUNNER_TEMP/$variant/PowerShellProTools.psd1" -Force -PassThru
if (!$module.ExportedCmdlets.ContainsKey('Merge-Script')) { throw 'Missing Merge-Script' }

# The generated projects inherit the same SDK from their parent directory.
$sdk = dotnet --list-sdks | ForEach-Object {
    if ($_ -match '^(10\.0\.\d+) ') { [version]$Matches[1] }
} | Sort-Object -Descending | Select-Object -First 1
if (!$sdk) { throw 'Missing .NET SDK 10' }
@{sdk=@{version=$sdk.ToString(); rollForward='disable'}} | ConvertTo-Json |
    Set-Content -LiteralPath "$root/global.json"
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
    $record = [pscustomobject]@{
        Case=$Name; SDK=$sdk.ToString(); Package=$package; Built=$built; Errors=$codes
        FailedTarget=$target; ExitCode=$exitCode; Runtime=$runtime
        Ran=($built -and $exitCode -eq 0 -and $runtime.StartsWith("$PowerShellVersion|$($Framework.Split('-')[0].Substring(3))."))
    }
    $record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$results/$Name.json"
    Write-Host ($record | ConvertTo-Json -Depth 5 -Compress)
    $record
}

$cases = @(
    Test-PackageCase desktop10 'net10.0' '7.6.7'
    Test-PackageCase desktop10Rid 'net10.0' '7.6.7' -PortableRid
    Test-PackageCase light10 'net10.0' '7.6.7' -Lightweight
    Test-PackageCase windows10 'net10.0-windows' '7.6.7'
    Test-PackageCase windows10Rid 'net10.0-windows' '7.6.7' -PortableRid
    Test-PackageCase light10Rid 'net10.0' '7.6.7' -PortableRid -Lightweight
    Test-PackageCase desktop9 'net9.0' '7.5.0'
)
if ($cases.Count -ne 7) { throw 'Expected all seven results' }
$dll = [PowerShellToolsPro.Packager.Compiler].Assembly.Location
$expectedDll = Join-Path $env:RUNNER_TEMP "$variant/PowerShellToolsPro.Packager.dll"
if ($dll -ne [IO.Path]::GetFullPath($expectedDll)) { throw "Unexpected packager path $dll" }
$identity = [pscustomobject]@{
    Commit = if ($Candidate) { $env:PRODUCT } else { $env:BASE }
    Path = $dll
    SHA256 = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash
}
Write-Host ($identity | ConvertTo-Json -Compress)
$identity | ConvertTo-Json | Set-Content -LiteralPath "$results/assembly.json"
$cases | Format-Table Case, Built, Ran, Errors, FailedTarget, ExitCode, Runtime | Out-String -Width 160 | Write-Host
$cases | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$results/comparison.json"
$summary = @(
    "## Windows Merge-Script investigation ($variant)"
    "Packaging SDK $sdk. The original build must expose both errors. Every candidate executable must run."
    '| Case | Built | Ran | SDK errors | PowerShell / .NET |'
    '|---|---|---|---|---|'
    foreach ($row in $cases) {
        "| $($row.Case) | $($row.Built) | $($row.Ran) | $($row.Errors -join ', ') | $($row.Runtime.Replace('|',' / ')) |"
    }
)
$summary >> $env:GITHUB_STEP_SUMMARY
if ($Candidate) {
    $original = Get-Content -LiteralPath "$env:RUNNER_TEMP/net10-results/base/comparison.json" -Raw | ConvertFrom-Json
    if ($cases.Count -ne 7 -or $original.Count -ne 7) { throw 'Missing cases' }
    $previous = Get-Content -LiteralPath "$env:RUNNER_TEMP/net10-results/base/assembly.json" -Raw | ConvertFrom-Json
    if ($identity.SHA256 -eq $previous.SHA256) { throw 'Packager assemblies are identical' }
    foreach ($row in $cases) {
        $baseline = $original | Where-Object Case -eq $row.Case
        if ($row.Package.Count -ne @($baseline.Package.psobject.Properties).Count) { throw 'Different input count' }
        foreach ($key in $row.Package.Keys) {
            if ($row.Package[$key] -cne $baseline.Package.$key) { throw "Different $key for $($row.Case)" }
        }
        if (!$row.Ran -or $row.SDK -ne $baseline.SDK) { throw "Candidate check failed for $($row.Case)" }
        if ($baseline.Ran -and $baseline.Runtime -ne $row.Runtime) { throw "Runtime changed for $($row.Case)" }
    }
    Write-Host 'All seven executable checks passed on the committed fix.'
    return
}
foreach ($row in $cases) {
    if ($row.Case -eq 'desktop10Rid') {
        if ($row.Built -or $row.Errors -notcontains 'NETSDK1136' -or $row.FailedTarget -ne 'net10.0') {
            throw "Missing Windows target failure not established for $($row.Case)"
        }
    } elseif ($row.Case -in 'desktop10','windows10','light10') {
        if ($row.Built -or $row.Errors -notcontains 'NETSDK1083' -or $row.FailedTarget -ne $row.Package.DotNetVersion -or
            !(Select-String -LiteralPath "$results/$($row.Case).log" -SimpleMatch "'win7-x64'" -Quiet)) {
            throw "Legacy RID failure not established for $($row.Case)"
        }
    } elseif (!$row.Ran) { throw "Control failed for $($row.Case)" }
}
Write-Host 'Both errors reproduced and all three controls ran successfully.'
