$ErrorActionPreference = 'Stop'
$root = (New-Item -ItemType Directory "$env:RUNNER_TEMP/verification").FullName
$module = Import-Module "$env:RUNNER_TEMP/module/PowerShellProTools.psd1" -Force -PassThru
$source = Join-Path $root 'Source.ps1'
$logic = Join-Path $root 'Screen.ps1'
$designer = Join-Path $root 'Screen.designer.ps1'
$application = Join-Path $root 'Screen.exe'
$files = @($source,$logic,$designer,$application)
$summary = [ordered]@{product=$env:PRODUCT; validation=$env:GITHUB_SHA}
[IO.File]::WriteAllText($source,'function Get-UserInput { param([string]$Name) "sample:$Name" }')
[IO.File]::WriteAllText($logic,'edited logic')
[IO.File]::WriteAllText($designer,'edited designer')
[IO.File]::WriteAllText($application,'previous exe')
function Get-Hashes { (Get-FileHash -LiteralPath $files | ForEach-Object Hash) -join ',' }
$before = Get-Hashes
$alias = Join-Path $root 'Alias.ps1'
$null = New-Item -ItemType HardLink -Path $alias -Target $source
$failed = $false
try { ConvertTo-WinForm -Path $source -OutputPath $alias -ErrorAction Stop }
catch { $failed=$true; Write-Host $_ }
if (!$failed -or (Get-Hashes) -ne $before -or (Test-Path "$root/Alias.designer.ps1")) { throw 'Failed collision protection' }
$summary.hardLinkRejected=$true
$transaction = [IMS.FormDesigner.FormOutputTransaction]::new([string[]]@($logic,$designer,$application))
try {
    foreach ($file in $logic,$designer,$application) { [IO.File]::WriteAllText($transaction.Stage($file),'replacement') }
    $lock = [IO.File]::Open($application,'Open','Read','Read')
    $failed = $false
    try { $transaction.Commit() } catch { $failed = $true; Write-Host $_ }
    finally { $lock.Dispose() }
    if (!$failed -or (Get-Hashes) -ne $before) { throw 'Rollback failed' }
    $summary.rollback=$true
} finally { $transaction.Dispose() }
$targets = Join-Path $root 'Directory.Build.targets'
$failure = '<Project><Target Name="Fixture" BeforeTargets="CoreCompile"><WriteLinesToFile File="$(MSBuildThisFileDirectory)reached.txt" Lines="compiler"/><Error Text="Intentional test failure"/></Target></Project>'
[IO.File]::WriteAllText($targets,$failure)
$failed = $false
try { ConvertTo-WinForm -Path $source -OutputPath $logic -PackageAsExecutable -ErrorAction Stop }
catch { $failed=$true; Write-Host $_ }
if (!$failed -or (Get-Hashes) -ne $before -or !(Test-Path "$root/reached.txt")) {throw 'Late failure did not protect all outputs'}
$summary.lateFailurePreserved=$true
[IO.File]::WriteAllText($targets,'<Project/>')
ConvertTo-WinForm -Path $source -OutputPath $logic -PackageAsExecutable -ErrorAction Stop
$success = [IO.File]::ReadAllText($logic)
if (!$success.Contains($source) -or !$success.Contains('$PSScriptRoot\Screen.designer.ps1') -or
    $success.Contains('\.form-') -or [IO.File]::ReadAllText($designer) -notmatch 'InitializeComponent' -or
    (Get-Item $application).Length -lt 1000) {throw 'Unexpected regenerated form'}
$summary.existingOutputsReplaced=$true
$summary.remainingStageCount = @(Get-ChildItem -LiteralPath $root -Directory -Filter '.form-*' -Force).Count
$summary | ConvertTo-Json | Tee-Object "$env:RUNNER_TEMP/checks/preservation.json"
