$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:FIXTURE -ne (Join-Path $env:RUNNER_TEMP 'files08')) {throw 'Fixture scope'}
$null = [Reflection.Assembly]::LoadFrom((Resolve-Path './PowerShellToolsPro.Packager/bin/Release/netstandard2.0/PowerShellToolsPro.Packager.dll').Path)
$rows = [Collections.Generic.List[object]]::new()
$summary = [ordered]@{product=$env:PRODUCT; validation=$env:GITHUB_SHA; mode=$env:MODE; sdk=(dotnet --version); reports=$rows}

# All inputs and build hooks are synthetic. Observe the public PackageProcess
# result, the output bytes, and the scratch inventory as independent signals.
foreach ($case in 'create','overwrite','compile-failure','locked-output','held-scratch','renamed-empty','renamed-existing','empty-stage','pre-staged') {
    $folder = (New-Item -ItemType Directory -Path (Join-Path $env:FIXTURE $case)).FullName
    $source = Join-Path $folder 'Probe.ps1'
    $destination = Join-Path $folder 'output'
    $output = Join-Path $destination 'Probe.exe'
    $bin = (New-Item -ItemType Directory -Path (Join-Path $destination 'bin') -Force).FullName
    $neighbor = Join-Path $bin 'unrelated.txt'
    [IO.File]::WriteAllText($source, "'synthetic sample'")
    [IO.File]::WriteAllText($neighbor, 'adjacent fixture')
    $prior = $case -notin 'create','renamed-empty'
    $before = $null
    if ($prior) {
        [IO.File]::WriteAllText($output,'prior destination')
        $before = (Get-FileHash -LiteralPath $output).Hash
    }
    $targets = @'
<Project>
  <PropertyGroup Condition="'CASE' == 'renamed-existing' Or 'CASE' == 'renamed-empty' Or 'CASE' == 'empty-stage' Or 'CASE' == 'pre-staged'">
    <AssemblyName>Alternate</AssemblyName>
  </PropertyGroup>
  <Target Name="RecordCompile" BeforeTargets="CoreCompile">
    <WriteLinesToFile File="$(MSBuildProjectDirectory)\target-owned.txt" Lines="from target" Overwrite="true" />
    <WriteLinesToFile File="$(MSBuildThisFileDirectory)entered.txt" Lines="$(MSBuildProjectDirectory)" Overwrite="true" />
    <Error Condition="'CASE' == 'compile-failure'" Text="Deliberate failure at CoreCompile" />
  </Target>
  <Target Name="RecordBuild" AfterTargets="Build">
    <Error Condition="!Exists('$(TargetPath)')" Text="Missing actual build output" />
    <Touch Files="$(TargetDir)Probe.exe" AlwaysCreate="true" Condition="'CASE' == 'empty-stage'" />
    <WriteLinesToFile File="$(MSBuildThisFileDirectory)built.txt" Lines="$(TargetFileName)" Overwrite="true" />
  </Target>
</Project>
'@
    [IO.File]::WriteAllText((Join-Path $folder 'Directory.Build.targets'),$targets.Replace('CASE',$case))
    if ($case -like 'renamed-*' -or $case -in 'empty-stage','pre-staged') {
        [IO.File]::WriteAllText((Join-Path $folder 'Directory.Build.props'),'<Project><PropertyGroup><AssemblyName>Alternate</AssemblyName></PropertyGroup></Project>')
    }
    $package = [PowerShellToolsPro.Packager.PackageProcess]::new()
    $package.Script = $source
    $package.OutputDirectory = $destination
    $package.PackAsExecutable = $true
    $package.Bundle = $false
    $package.Config.Package.DotNetVersion = 'net472'
    $script:held = $null
    $script:stagedHash = $null
    $script:errorsSeen = [Collections.Generic.List[string]]::new()
    $package.add_OnErrorMessage({ param($sender,$message) $script:errorsSeen.Add($message) })
    $package.add_OnMessage({
        param($sender,$message)
        if ($message -match 'error [A-Z]+[0-9]+') { Write-Host $message }
        if ($case -eq 'pre-staged' -and !$script:stagedHash -and $message -match 'Packaging .* -> ') {
            $scratch = @(Get-ChildItem -LiteralPath $bin -Directory)
            if ($scratch.Count -ne 1 -or $scratch[0].Name -notmatch '^[0-9a-f]{32}$') {throw 'Scratch scope'}
            $stage = (New-Item -ItemType Directory -Path (Join-Path $scratch[0].FullName 'out') -Force).FullName
            $placeholder = Join-Path $stage 'Probe.exe'
            [IO.File]::WriteAllText($placeholder, 'staged fixture')
            $script:stagedHash=(Get-FileHash -LiteralPath $placeholder).Hash
        }
        if ($case -eq 'held-scratch' -and !$script:held -and $message -match 'Packaging .* -> ') {
            $scratch = @(Get-ChildItem -LiteralPath $bin -Directory)
            if ($scratch.Count -ne 1 -or $scratch[0].Name -notmatch '^[0-9a-f]{32}$') { throw 'Scratch scope' }
            $probe = Join-Path $scratch[0].FullName 'fixture-lock.txt'
            $script:held = [IO.File]::Open($probe,'CreateNew','Write','None')
        }
    })
    try {
        if ($case -eq 'locked-output') { $script:held = [IO.File]::Open($output,'Open','Read','Read') }
        $result = $package.Execute()
    } finally {
        if ($script:held) { $script:held.Dispose() }
    }
    $entered = Join-Path $folder 'entered.txt'
    $built = Join-Path $folder 'built.txt'
    $realName = if (Test-Path -LiteralPath $built) { [IO.File]::ReadAllText($built).Trim() }
    $exists = [IO.File]::Exists($output)
    $after = if ($exists) { (Get-FileHash -LiteralPath $output).Hash }
    $scratchDirs = @(Get-ChildItem -LiteralPath $bin -Directory)
    $files = @($scratchDirs | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Recurse })
    $row = [ordered]@{
        case=$case; reportedSuccess=$result.Success; reportedFile=[IO.Path]::GetFileName([string]$result.OutputFileName)
        reachedCompile=[IO.File]::Exists($entered); actualBuildName=$realName
        stagedHash=$script:stagedHash
        retainedProbeSizes=@($files | Where-Object Name -eq 'Probe.exe' | ForEach-Object Length)
        destinationBytes=if ($exists) { (Get-Item -LiteralPath $output).Length }
        before=$before; after=$after; destinationExists=$exists
        destinationChanged=($before -ne $after); lockAcquired=($null -ne $script:held)
        errors=@($script:errorsSeen | ForEach-Object { $_.Replace($folder,'<fixture>') })
        scratchCount=$scratchDirs.Count; retainedFileCount=$files.Count
        retainedScript=('script.ps1' -in $files.Name); retainedProject=('Probe.csproj' -in $files.Name)
        targetFileRetained=('target-owned.txt' -in $files.Name)
        unrelatedPreserved=([IO.File]::ReadAllText($neighbor) -eq 'adjacent fixture')
        sourcePreserved=([IO.File]::ReadAllText($source) -eq "'synthetic sample'")
    }
    $rows.Add($row)
    Write-Host ($row | ConvertTo-Json -Depth 5 -Compress)
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $env:REPORT
}
foreach ($row in $rows) {
    if ((!$row.reachedCompile -and !($env:MODE -eq 'candidate' -and $row.case -eq 'pre-staged')) -or !$row.unrelatedPreserved -or !$row.sourcePreserved) { throw "Control failed: $($row.case)" }
    if ($row.case -like 'renamed-*' -and $row.actualBuildName -ne 'Alternate.exe') { throw 'No renamed output' }
    if ($row.case -in 'create','overwrite' -and (!$row.reportedSuccess -or !$row.destinationChanged -or !$row.destinationExists)) { throw 'Positive control failed' }
    if ($row.case -in 'compile-failure','locked-output' -and ($row.reportedSuccess -or $row.destinationChanged)) { throw 'Failure control failed' }
    if ($row.case -eq 'held-scratch' -and (!$row.lockAcquired -or !$row.actualBuildName)) { throw 'Scratch lock fixture failed' }
}
foreach ($row in $rows | Where-Object { $_.case -in 'renamed-empty','renamed-existing','empty-stage','pre-staged' }) {
    if ($env:MODE -eq 'candidate') {
        if ($row.reportedSuccess -or $row.destinationChanged) {throw "Unexpected publication $($row.case)"}
        if ($row.case -eq 'pre-staged') {
            if (!$row.stagedHash -or $row.reachedCompile -or ($row.errors -join '') -notmatch 'already exists before the build') {throw 'Wrong pre-build refusal'}
        } elseif (($row.errors -join '') -notmatch 'expected non-empty executable') {throw 'Wrong missing output refusal'}
        if ($row.case -eq 'empty-stage' -and 0 -notin $row.retainedProbeSizes) {throw 'Missing zero-length control'}
    } else {
        if (!$row.reportedSuccess) {throw "Original control failed $($row.case)"}
        if ($row.case -like 'renamed-*' -and $row.destinationChanged) {throw 'Unexplained change'}
        if ($row.case -eq 'empty-stage' -and (!$row.destinationExists -or $row.destinationBytes -ne 0)) {throw 'No empty result'}
        if ($row.case -eq 'pre-staged' -and (!$row.stagedHash -or $row.after -ne $row.stagedHash)) {throw 'Pre-existing control not copied'}
    }
}
