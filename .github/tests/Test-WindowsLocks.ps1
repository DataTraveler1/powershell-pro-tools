$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$fixedTree = "$env:RUNNER_TEMP/$env:BUILD_KIND"
$original = if ($env:BUILD_KIND -eq 'control') { $env:BASE } else { $env:ALL28 }
$clean = "$env:RUNNER_TEMP/original"
git worktree add --detach $clean $original
Set-Location $clean
Write-Host "Run CI restore commands from a fresh checkout of $original"
dotnet restore PowerShellTools.sln -v quiet
git diff --stat HEAD -- '*/packages.lock.json'
$locks = @(git ls-files '*/packages.lock.json')
if ($locks.Count -ne 15) { throw 'Unexpected lock inventory' }
$hashes = @{}
foreach ($path in $locks) {
    $hashes[$path] = (Get-FileHash $path).Hash
    if ($hashes[$path] -cne (Get-FileHash "$env:RUNNER_TEMP/before/$path").Hash) {
        throw "Ordinary and reevaluated SDK restores on the original differ for $path"
    }
}
nuget restore PowerShellTools.sln -NonInteractive -Verbosity quiet
Write-Host 'Tracked lock differences immediately after NuGet.exe restore on original revision'
git diff --stat HEAD -- '*/packages.lock.json'
$allowed = @('PowerShellTools.2022','PowerShellTools.Test','PowerShellTools','PowerShellToolsPro.Packager.Test') |
    ForEach-Object { "$_/packages.lock.json" }
$rids = @('win','win-arm64','win-x64','win-x86') | ForEach-Object { ".NETFramework,Version=v4.7.2/$_" }
foreach ($path in $locks) {
    $hash = (Get-FileHash $path).Hash
    if ($hash -cne (Get-FileHash "$fixedTree/$path").Hash) {
        throw "Post-build lock differs from original CI restore for $path"
    }
    if ($path -notin $allowed) {
        if ($hash -cne $hashes[$path]) { throw "Unexpected change in $path" }
        continue
    }
    $expected = Get-Content "$env:RUNNER_TEMP/before/$path" -Raw | ConvertFrom-Json -AsHashtable
    $actual = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
    foreach ($rid in $rids) {
        if (!$actual.dependencies.Contains($rid)) { throw "Expected $rid in $path" }
        $actual.dependencies.Remove($rid)
    }
    if ((ConvertTo-Json $actual -Compress -Depth 100) -cne (ConvertTo-Json $expected -Compress -Depth 100)) {
        throw "Unexpected difference outside Windows runtime sections in $path"
    }
    Write-Host "Verified only four added Windows runtime sections in $path, SHA256 $hash"
}
Write-Host 'All 15 post-build lockfiles match the original CI restore byte for byte'
Set-Location $fixedTree
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
dotnet restore PowerShellTools.sln --locked-mode --force -v quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
Write-Host 'SDK reevaluation after the Release build reproduced the committed locks and locked restore passed'
