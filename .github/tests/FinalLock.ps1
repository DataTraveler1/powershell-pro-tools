$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$lock = 'PowerShellTools.Test/packages.lock.json'
$oldKey = '"PowerShellTools.2025.11.0":'
$newKey = '"PowerShellTools.2026.2.1":'
$reason = 'A new project reference to PowerShellTools.2026.2.1 was found for net472 target framework.'
$revisions = [ordered]@{ control = $env:BASE; previous = $env:ALL28; candidate = $env:PRODUCT }

if ((git show -s --format=%P $env:LOCK_FIX) -cne $env:BASE -or
    (git show -s --format=%P $env:ALL29) -cne "$env:ALL28 $env:LOCK_FIX" -or
    (git diff --name-only $env:ALL28 $env:ALL29 | Out-String).Trim() -cne $lock) {
    throw 'Expected #222 as the only change on top of the 28-PR tree'
}
$all30 = '70897be105a758ef7c600736816ffa92b7cf4d4b'
if ((git show -s --format=%P $env:PRO_FIX) -cne $env:BASE -or
    (git show -s --format=%P $all30) -cne "$env:ALL29 $env:PRO_FIX") {
    throw 'Expected #223 on top of the 29-PR tree'
}
& "$env:GITHUB_WORKSPACE/.github/tests/build33/Assert-FramesetMerge.ps1" -Base $env:BASE -Before $all30 -After $env:PRODUCT
git diff --exit-code $env:ALL29 $all30 -- '*/packages.lock.json'
$submitted = 'cb184179371ea9d60dafd63c28871a69f32aae9a'
git diff --exit-code $all30 $submitted -- '*/packages.lock.json'
git worktree add --detach "$env:RUNNER_TEMP/submitted" $submitted
Write-Host 'The 29-, 30- and 38-PR trees have identical committed lockfiles'
foreach ($side in $revisions.Keys) {
    Set-Location "$env:RUNNER_TEMP/$side"
    if ((git rev-parse HEAD) -cne $revisions[$side] -or (git status --porcelain) -or
        (Test-Path PowerShellTools.Test/obj/project.assets.json)) {
        throw "Expected a pristine $side worktree at $($revisions[$side])"
    }
    Write-Host "$side first restore in locked mode at $($revisions[$side]) with SDK $(dotnet --version)"
    if ($side -eq 'candidate') { break }
    $PSNativeCommandUseErrorActionPreference = $false
    $log = @(dotnet restore PowerShellTools.sln --locked-mode -v quiet 2>&1 | ForEach-Object { [string]$_ })
    $exitCode = $LASTEXITCODE
    $PSNativeCommandUseErrorActionPreference = $true
    $errors = @($log | Where-Object { $_ -match '\berror\b' })
    $prefix = "$($PWD.Path)\PowerShellTools.Test\PowerShellTools.Test.csproj : error NU1004: $reason"
    if ($exitCode -ne 1 -or $errors.Count -ne 1 -or !$errors[0].Trim().StartsWith($prefix)) {
        $log | ForEach-Object { Write-Host $_ }
        throw "$side did not reproduce exactly the known NU1004"
    }
    Write-Host "$side expected failure -> $($errors[0])"
    git diff --exit-code HEAD -- '*/packages.lock.json'
}

$previous = Get-Content "$env:RUNNER_TEMP/previous/$lock" -Raw
$candidate = Get-Content "$env:RUNNER_TEMP/submitted/$lock" -Raw
$key = 'PowerShellTools.' + (Get-Content poshtools.version.txt -Raw).Trim()
$entries = ($candidate | ConvertFrom-Json -AsHashtable).dependencies['.NETFramework,Version=v4.7.2']
if ($key -cne 'PowerShellTools.2026.2.1' -or $entries[$key].type -cne 'Project' -or
    [regex]::Matches($previous,[regex]::Escape($oldKey)).Count -ne 1 -or
    $previous.Replace($oldKey,$newKey) -cne $candidate) {
    throw 'Expected only the versioned net472 project key to change'
}
$locks = @(git ls-files '*/packages.lock.json')
if ($locks.Count -ne 15) { throw 'Unexpected tracked lock inventory' }
dotnet restore PowerShellTools.sln --locked-mode -v quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
$assets = Get-Content PowerShellTools.Test/obj/project.assets.json -Raw | ConvertFrom-Json -AsHashtable
$libs = @($assets.libraries.Keys | Where-Object { $_ -like "$key/*" })
if ($libs.Count -ne 1 -or $assets.libraries[$libs[0]].type -ne 'project') {
    throw "Missing $key project in restored assets"
}
Write-Host "Resolved $libs in net472 test assets"
dotnet restore PowerShellTools.sln --locked-mode --force -v quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
Write-Host 'Initial and forced locked restores passed with unchanged lockfiles'
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
git diff --exit-code HEAD -- '*/packages.lock.json'
Write-Host 'Reevaluation passed without tracked lock changes'

Set-Location "$env:RUNNER_TEMP/previous"
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
if ((git diff --name-only HEAD -- '*/packages.lock.json' | Out-String).Trim() -cne $lock) {
    throw 'Expected only the test project lock to change on the 28-PR tree'
}
foreach ($path in $locks) {
    if ((Get-FileHash $path).Hash -cne (Get-FileHash "$env:RUNNER_TEMP/submitted/$path").Hash) {
        throw "Regenerated 28-PR lock differs from the 38-PR lock at $path"
    }
}
Write-Host "All $($locks.Count) regenerated locks match byte for byte. Test lock SHA256 $((Get-FileHash $lock).Hash)"
Set-Location "$env:RUNNER_TEMP/submitted"
$project = 'PowerShellToolsPro.MsBuild/PowerShellToolsPro.MsBuild.csproj'
[IO.File]::Copy("$env:RUNNER_TEMP/candidate/$project", (Resolve-Path $project).Path, $true)
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
$expected = @('PowerShellTools.Test','PowerShellTools','PowerShellTools.2022','PowerShellToolsPro.MsBuild') | ForEach-Object { "$_/packages.lock.json" }
if (Compare-Object $expected @(git diff --name-only HEAD -- '*/packages.lock.json')) { throw 'Unexpected B2 paths' }
foreach ($path in $locks) {
    if ((Get-FileHash $path).Hash -cne (Get-FileHash "$env:RUNNER_TEMP/candidate/$path").Hash) { throw "B2 lock mismatch $path" }
}
Write-Host 'All 15 locks reproduced after applying just the B2 project reference change to the 38-PR tree.'
'NU1004 reproduced on original and 28-PR controls. Regenerated lockfiles matched the submitted 38-PR build, then matched the B2 candidate after the project edit. Both locked restores passed on the candidate.' >> $env:GITHUB_STEP_SUMMARY
