$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = $env:ALL26
$workflow = '.github/workflows/publish.yml'
git merge-base --is-ancestor $base HEAD
git merge-base --is-ancestor $env:FIX HEAD
git diff --exit-code $env:FIX HEAD -- $workflow
git merge-base --is-ancestor $env:COMBINED HEAD
git diff --exit-code $base $env:ALL27 -- . ":!$workflow"
if ((git show -s --format=%P $env:ALL28) -cne "$env:ALL27 $($env:GUID_FIX)") { throw 'Unexpected 28-PR merge parents' }
git diff --exit-code $env:ALL27 $env:ALL28 -- . ':!PowerShellToolsPro.Cmdlets/post-build.ps1'
$guidPatch = git diff $env:BASE $env:GUID_FIX -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
$guidMerged = git diff $env:ALL27 $env:ALL28 -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
if (!$guidPatch -or $guidPatch -cne $guidMerged) { throw 'GUID patch differs from #221' }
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
& "$env:GITHUB_WORKSPACE/.github/tests/build31/Assert-FramesetMerge.ps1" -Base $env:BASE -Before $all30 -After $env:COMBINED
git diff --exit-code $env:COMBINED HEAD -- .github/workflows/ci.yml $workflow
git diff --exit-code $env:COMBINED HEAD -- . ':!.github/workflows' ':!.github/tests'
git diff --exit-code "$env:BASE" "$env:ALL26" -- $workflow
if ((git diff --name-only $env:BASE $env:FIX) -cne $workflow) { throw 'Expected a workflow-only fix' }
Write-Host "Product base $base with $env:FIX"

# Check text, never execute the workflow or evaluate any of its remote commands.
$before = (git show "${base}:$workflow") -join "`n"
$after = (Get-Content -LiteralPath $workflow) -join "`n"
$test = (Get-Content -LiteralPath .github/workflows/test-publish-paths.yml) -join "`n"
$remote = '(?m)^azcopy copy (.+?) ("https://[^"]+")$'
function Get-DesignerBlock($text) {
    $section = ($text -split '    - name: Publish Windows Form Designer\n')[1]
    return ((($section -split '      run: \|\n')[1] -split '      env:\n')[0] -replace '(?m)^        ', '').Trim()
}
$original = Get-DesignerBlock $before
$fixed = Get-DesignerBlock $after
$prior = [regex]::Matches($original, $remote)
$updated = [regex]::Matches($fixed, $remote)
if ($prior.Count -ne 5 -or $updated.Count -ne 5) { throw 'Expected five designer transfers' }
for ($i=0; $i -lt 5; $i++) {
    if ($prior[$i].Groups[2].Value -cne $updated[$i].Groups[2].Value) { throw 'Transfer destination changed' }
}
$mirror = (Get-Content -LiteralPath "$PSScriptRoot/Stage.ps1") -join "`n"
$normalized = $fixed -creplace $remote, 'Save-Transfer $1'
if (!$mirror.EndsWith($normalized) -or $mirror -match '(?i)azcopy|https?:|env:SAS') { throw 'Check local staging script' }
$artifact = ($after -split '        name: PowerShellTools.WinFormDesigner\n')[1].TrimEnd()
if (!$artifact -or !$test.Contains($artifact)) { throw 'Check upload paths against production' }
if (($before -split '    - name: Publish Windows Form Designer')[0] -cne ($after -split '    - name: Publish Windows Form Designer')[0]) { throw 'Unexpected change to other release steps' }
Write-Host 'Verified the five transfer destinations, local mirror and designer artifact inputs.'
