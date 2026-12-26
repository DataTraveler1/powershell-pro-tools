$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$project = 'PowerShellToolsPro.Cmdlets'
$hook = "$project/post-build.ps1"
$manifest = "$project/PowerShellProTools.psd1"
if ((git show -s --format=%P HEAD) -cne $env:COMBINED) { throw 'Unexpected validation commit' }
if ((git show -s --format=%P $env:FIX) -cne $env:BASE) { throw 'Unexpected fix parent' }
if ((git show -s --format=%P $env:COMBINED) -cne "$env:ALL27 $env:FIX") { throw 'Unexpected combined parents' }
git diff --exit-code $env:COMBINED HEAD -- . ':!.github/tests' ':!.github/workflows'
git diff --exit-code $env:COMBINED HEAD -- .github/workflows/ci.yml .github/workflows/publish.yml
git diff --exit-code $env:BASE $env:FIX -- . ":!$hook"
git diff --exit-code $env:ALL27 $env:COMBINED -- . ":!$hook"
$first = git diff $env:BASE $env:FIX -- $hook | git patch-id --stable
$second = git diff $env:ALL27 $env:COMBINED -- $hook | git patch-id --stable
if (!$first -or $first -cne $second -or (git diff --numstat $env:BASE $env:FIX) -notmatch '^1\s+0\s+') { throw 'Expected one identical addition' }
git diff --exit-code $env:BASE $env:COMBINED -- $manifest
if ((Import-PowerShellDataFile -LiteralPath $manifest).GUID -cne $env:WANTED) { throw 'Tracked GUID changed' }
Write-Host "Verified both revisions and one-line fix against tracked manifest $env:WANTED"
