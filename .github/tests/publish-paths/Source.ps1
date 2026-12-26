$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = $env:ALL26
$workflow = '.github/workflows/publish.yml'
git merge-base --is-ancestor $base HEAD
git merge-base --is-ancestor $env:FIX HEAD
git diff --exit-code $env:FIX HEAD -- $workflow
git merge-base --is-ancestor $env:COMBINED HEAD
git diff --exit-code $base $env:ALL27 -- . ":!$workflow"
if ((git show -s --format=%P $env:COMBINED) -cne "$env:ALL27 $($env:GUID_FIX)") { throw 'Unexpected 28-PR merge parents' }
git diff --exit-code $env:ALL27 $env:COMBINED -- . ':!PowerShellToolsPro.Cmdlets/post-build.ps1'
$guidPatch = git diff $env:BASE $env:GUID_FIX -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
$guidMerged = git diff $env:ALL27 $env:COMBINED -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
if (!$guidPatch -or $guidPatch -cne $guidMerged) { throw 'GUID patch differs from #221' }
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
