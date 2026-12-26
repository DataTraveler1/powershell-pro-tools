$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$lock = 'PowerShellTools.Test/packages.lock.json'
$fixed = if ($env:BUILD_KIND -eq 'control') { $env:FIX } else { $env:COMBINED }
$before = if ($env:BUILD_KIND -eq 'control') { $env:BASE } else { $env:ALL28 }
if ((git show -s --format=%P $env:FIX) -cne $env:BASE -or
    (git show -s --format=%P $env:COMBINED) -cne "$env:ALL28 $env:FIX") { throw 'Unexpected parents' }
git diff --exit-code $env:COMBINED HEAD -- . ':!.github/tests/' ':!.github/workflows/test-solution-locked-restore.yml'
if ((git diff --name-only $before $fixed | Out-String).Trim() -cne $lock) { throw 'Unexpected patch scope' }
git worktree add --detach "$env:RUNNER_TEMP/$env:BUILD_KIND" $fixed
git worktree add --detach "$env:RUNNER_TEMP/before" $before
$original = Get-Content "$env:RUNNER_TEMP/before/$lock" -Raw
Set-Location "$env:RUNNER_TEMP/$env:BUILD_KIND"
$version = (Get-Content poshtools.version.txt -Raw).Trim()
$key = "PowerShellTools.$version"
$expected = Get-Content $lock -Raw
$entries = ($expected | ConvertFrom-Json -AsHashtable).dependencies['.NETFramework,Version=v4.7.2']
if ($version -cne '2026.2.1' -or $entries[$key].type -cne 'Project' -or
    $original.Replace('"PowerShellTools.2025.11.0":',('"' + $key + '":')) -cne $expected) {
    throw 'Expected only the versioned project key to change'
}
$hash = (Get-FileHash $lock).Hash
$locks = @(git ls-files '*/packages.lock.json')
Write-Host "Checking $($locks.Count) tracked lockfiles with SDK $(dotnet --version). Patched lock SHA256 $hash"
if ((git status --porcelain) -or (Test-Path PowerShellTools.Test/obj/project.assets.json)) { throw 'Expected pristine tree' }
Write-Host "First restore on $fixed in locked mode"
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

Set-Location "$env:RUNNER_TEMP/before"
if ((git status --porcelain) -or (Test-Path PowerShellTools.Test/obj/project.assets.json)) { throw 'Expected pristine baseline' }
$PSNativeCommandUseErrorActionPreference = $false
$log = @(dotnet restore PowerShellTools.sln --locked-mode -v quiet 2>&1 | ForEach-Object { [string]$_ })
$code = $LASTEXITCODE
$PSNativeCommandUseErrorActionPreference = $true
$errors = @($log | Where-Object { $_ -match '\berror\b' })
$prefix = "$($PWD.Path)\PowerShellTools.Test\PowerShellTools.Test.csproj : error NU1004: A new project reference to $key was found for net472 target framework."
if ($code -ne 1 -or $errors.Count -ne 1 -or !$errors[0].Trim().StartsWith($prefix)) {
    $log | ForEach-Object { Write-Host $_ }
    throw "Expected the original NU1004 on $before"
}
Write-Host "Reproduced only the expected error on $before -> $($errors[0])"
git diff --exit-code HEAD -- '*/packages.lock.json'
dotnet restore PowerShellTools.sln --force-evaluate -v quiet
git diff --stat -- '*/packages.lock.json'
$generated = (Get-FileHash $lock).Hash
if ($generated -cne $hash -or (git diff --name-only HEAD -- '*/packages.lock.json' | Out-String).Trim() -cne $lock) {
    throw 'Regenerated baseline locks differ from the patch'
}
Write-Host "NuGet independently regenerated just the patch, SHA256 $generated"
"Reproduced NU1004 on $before. First and forced locked restore passed on $fixed. Reevaluation left all $($locks.Count) tracked locks unchanged and generated the exact patch on the original tree." >> $env:GITHUB_STEP_SUMMARY
