$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellToolsPro.Cmdlets'
$hook = "$project/post-build.ps1"
$manifest = "$project/PowerShellProTools.psd1"
if ((git show -s --format=%P HEAD) -cne $env:COMBINED) { throw 'Unexpected validation commit' }
if ((git show -s --format=%P $env:FIX) -cne $env:BASE) { throw 'Unexpected fix parent' }
if ((git show -s --format=%P $env:ALL28) -cne "$env:ALL27 $env:FIX") { throw 'Unexpected 28-PR merge parents' }
if ((git show -s --format=%P $env:LOCK_FIX) -cne $env:BASE) { throw 'Unexpected #222 parent' }
if ((git show -s --format=%P $env:ALL29) -cne "$env:ALL28 $env:LOCK_FIX") { throw 'Unexpected 29-PR merge parents' }
$lock = 'PowerShellTools.Test/packages.lock.json'
git diff --exit-code $env:BASE $env:LOCK_FIX -- . ":!$lock"
git diff --exit-code $env:ALL28 $env:ALL29 -- . ":!$lock"
$lockPatch = git diff $env:BASE $env:LOCK_FIX -- $lock | git patch-id --stable
$lockMerged = git diff $env:ALL28 $env:ALL29 -- $lock | git patch-id --stable
if (!$lockPatch -or $lockPatch -cne $lockMerged -or (git diff --numstat $env:ALL28 $env:ALL29) -notmatch '^1\s+1\s+') { throw 'Expected the one-line patch from #222' }
$all30 = '70897be105a758ef7c600736816ffa92b7cf4d4b'
if ((git show -s --format=%P $env:PRO_FIX) -cne $env:BASE) { throw 'Unexpected #223 parent' }
if ((git show -s --format=%P $all30) -cne "$env:ALL29 $env:PRO_FIX") { throw 'Unexpected 30-PR merge parents' }
git diff --exit-code $env:ALL29 $all30 -- . ':!PowerShellToolsPro/PowerShellToolsPro.csproj' ':!PowerShellToolsPro/Manifest/source.extension.vsixmanifest'
$proPatch = git diff $env:BASE $env:PRO_FIX | git patch-id --stable
$proMerged = git diff $env:ALL29 $all30 | git patch-id --stable
if (!$proPatch -or $proPatch -cne $proMerged) { throw 'Registration patch differs from #223' }
& "$env:GITHUB_WORKSPACE/.github/tests/build33/Assert-FramesetMerge.ps1" -Base $env:BASE -Before $all30 -After $env:COMBINED
git diff --exit-code $env:COMBINED HEAD -- . ':!.github/tests' ':!.github/workflows'
git diff --exit-code $env:COMBINED HEAD -- .github/workflows/ci.yml .github/workflows/publish.yml
git diff --exit-code $env:BASE $env:FIX -- . ":!$hook"
git diff --exit-code $env:ALL27 $env:ALL28 -- . ":!$hook"
$first = git diff $env:BASE $env:FIX -- $hook | git patch-id --stable
$second = git diff $env:ALL27 $env:ALL28 -- $hook | git patch-id --stable
if (!$first -or $first -cne $second -or (git diff --numstat $env:BASE $env:FIX) -notmatch '^1\s+0\s+') { throw 'Expected one identical addition' }
git diff --exit-code $env:BASE $env:COMBINED -- $manifest
if ((Import-PowerShellDataFile -LiteralPath $manifest).GUID -cne $env:WANTED) { throw 'Tracked GUID changed' }
Write-Host "Verified the #221 GUID and #222 lockfile merges with tracked manifest $env:WANTED"
