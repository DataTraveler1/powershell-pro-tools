$ErrorActionPreference = 'Stop'
$upstream = '73d0c4afcf90e1678c5dee981d6c74e97bb274f1'
$control = Join-Path $env:RUNNER_TEMP 'ppt-control'
git worktree add --detach $control $upstream
if ($LASTEXITCODE) { throw 'Could not check out the unmodified control' }

# Use the same SDK, NuGet CLI, runner and sources for both restores.
Push-Location $control
try {
    dotnet restore PowerShellTools.sln -v quiet
    if ($LASTEXITCODE) { throw 'The upstream dotnet restore failed' }
    nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
    if ($LASTEXITCODE) { throw 'The upstream NuGet restore failed' }
    Write-Host 'Changes made by restoring unmodified upstream'
    git diff --stat -- '*/packages.lock.json'
    $controlChanges = @(git diff --name-only -- '*/packages.lock.json')
} finally {
    Pop-Location
}

$changes = @(git diff --name-only -- '*/packages.lock.json')
if (($changes -join '|') -cne ($controlChanges -join '|')) {
    throw 'Different lockfiles changed on the two restores'
}
Write-Host "Both restores rewrote the same $($changes.Count) lockfiles"
$changes | ForEach-Object { Write-Host "  $_" }

$files = @(git ls-files -- '*/packages.lock.json')
if (!$files.Count) { throw 'No tracked lockfiles found' }
$affected = 0
foreach ($file in $files) {
    $before = Get-Content -LiteralPath (Join-Path $control $file) -Raw | ConvertFrom-Json -AsHashtable
    $after = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
    $hadPackage = $false
    foreach ($graph in $before.dependencies.Values) {
        if ($graph.Contains('YamlDotNet')) {
            if ($graph['YamlDotNet'].resolved -ne '9.1.0') { throw "Unexpected YamlDotNet version in $file" }
            $hadPackage = $true
            $graph.Remove('YamlDotNet')
        }
        foreach ($package in $graph.Values) {
            if ($package.dependencies) { $package.dependencies.Remove('YamlDotNet') }
        }
    }
    $expected = ConvertTo-Json -InputObject $before -Compress -Depth 100
    $actual = ConvertTo-Json -InputObject $after -Compress -Depth 100
    if ($actual -match 'YamlDotNet' -or $actual -cne $expected) {
        throw "Unexpected restored dependency differences in $file"
    }
    if ($hadPackage) {
        $affected++
        Write-Host "Only YamlDotNet removed in $file"
    }
}
if ($affected -ne 7) { throw "Expected 7 affected lockfiles, found $affected" }
Write-Host "Compared $($files.Count) restored lockfiles. No other dependency differences."
