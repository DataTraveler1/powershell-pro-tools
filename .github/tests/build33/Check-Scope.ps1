# Compare the exact product revisions against the grouped inventory at submission time.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$submitted = 'cb184179371ea9d60dafd63c28871a69f32aae9a'
$range = "$env:BASE_SHA..$submitted"
$heads = @{}
$ids = foreach($row in Get-Content "$PSScriptRoot/PrHeads.txt") {
    $number,$id = $row -split ' '
    if ([int]$number -ne 194 + $heads.Count) { throw "Unexpected PR number #$number" }
    $heads["PR$number"] = $id
    if ((git rev-parse "$id^") -ne $env:BASE_SHA) { throw "Check base for #$number" }
    Write-Host "#$number $id"
    $id
}
$actual = @(git rev-list --no-merges $range)
if ($ids.Count -ne 38 -or (Compare-Object $ids $actual)) { throw 'Unexpected product ancestry' }
$union = @(foreach ($id in $ids) { git diff --name-only $env:BASE_SHA $id }) | Sort-Object -Unique
if ($union.Count -ne 57 -or (Compare-Object $union (git diff --name-only $range))) { throw 'Unexpected product paths' }
git diff --exit-code $range -- .github ThirdParty PowerShellToolsPro.MsBuild/PowerShellToolsPro.MsBuild.csproj ':!.github/workflows/ci.yml' ':!.github/workflows/publish.yml'
# Verify the individual merges from #216 through #231.
$all22 = '61b15f30c8fcfc05c70b0b315a6fbb6959aa3071'
$all23 = 'c59ba60afd2cbe39b14173d4e14b1bb00ee8c559'
$all24 = '06faa4e7ed9c1a28db04b0624c719a8566f5790e'
$all25 = '14646238e61c25300eff9d7cea3917c40b3a00aa'
$all26 = 'c75046ac608eb0c8c5bd529e9711c09d62b024c9'
$all27 = '5c4c9ac6df64b46ec6b35eb2433dc0303972525e'
$all28 = 'f21170f036f0f699f2aeebcba764c651c53efef2'
$all29 = 'e524fbd8990af907679b61947e0d7fb4c364cedb'
if ((git show -s --format=%P $all23) -cne "$all22 $($heads.PR216)") { throw 'Unexpected hover merge parents' }
if ((git show -s --format=%P $all24) -cne "$all23 $($heads.PR217)") { throw 'Unexpected version merge parents' }
if ((git show -s --format=%P $all25) -cne "$all24 $($heads.PR218)") { throw 'Unexpected combined parents' }
if ((git show -s --format=%P $all26) -cne "$all25 $($heads.PR219)") { throw 'Unexpected 26-PR merge parents' }
git diff --exit-code $all25 $all26 -- . ':!.github/workflows/ci.yml'
git diff --exit-code $heads.PR219 $all26 -- .github/workflows/ci.yml
if ((git show -s --format=%P $all27) -cne "$all26 $($heads.PR220)") { throw 'Unexpected 27-PR merge parents' }
git diff --exit-code $all26 $all27 -- . ':!.github/workflows/publish.yml'
git diff --exit-code $heads.PR220 $all27 -- .github/workflows/publish.yml
if ((git show -s --format=%P $all28) -cne "$all27 $($heads.PR221)") { throw 'Unexpected 28-PR merge parents' }
git diff --exit-code $all27 $all28 -- . ':!PowerShellToolsPro.Cmdlets/post-build.ps1'
$guidPatch = git diff $env:BASE_SHA $heads.PR221 -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
$guidMerged = git diff $all27 $all28 -- PowerShellToolsPro.Cmdlets/post-build.ps1 | git patch-id --stable
if (!$guidPatch -or $guidPatch -cne $guidMerged) { throw 'GUID patch differs from #221' }
if ((git show -s --format=%P $heads.PR222) -cne $env:BASE_SHA) { throw 'Unexpected #222 parent' }
if ((git show -s --format=%P $all29) -cne "$all28 $($heads.PR222)") { throw 'Unexpected 29-PR merge parents' }
$testLock = 'PowerShellTools.Test/packages.lock.json'
git diff --exit-code $all28 $all29 -- . ":!$testLock"
$lockPatch = git diff $env:BASE_SHA $heads.PR222 -- $testLock | git patch-id --stable
$lockMerged = git diff $all28 $all29 -- $testLock | git patch-id --stable
if (!$lockPatch -or $lockPatch -cne $lockMerged) { throw 'Lockfile patch differs from #222' }
$all30 = '70897be105a758ef7c600736816ffa92b7cf4d4b'
if ((git show -s --format=%P $($heads.PR223)) -cne $env:BASE_SHA) { throw 'Unexpected #223 parent' }
if ((git show -s --format=%P $all30) -cne "$all29 $($heads.PR223)") { throw 'Unexpected 30-PR merge parents' }
git diff --exit-code $all29 $all30 -- . ':!PowerShellToolsPro/PowerShellToolsPro.csproj' ':!PowerShellToolsPro/Manifest/source.extension.vsixmanifest'
$proPatch = git diff $env:BASE_SHA $($heads.PR223) | git patch-id --stable
$proMerged = git diff $all29 $all30 | git patch-id --stable
if (!$proPatch -or $proPatch -cne $proMerged) { throw 'Registration patch differs from #223' }
& "$env:GITHUB_WORKSPACE/.github/tests/build33/Assert-FramesetMerge.ps1" -Base $env:BASE_SHA -Before $all30 -After $env:PRODUCT_SHA
git diff --exit-code $env:PRODUCT_SHA HEAD -- .github/workflows/ci.yml .github/workflows/publish.yml
git diff --exit-code $all22 $all23 -- . ':!HostInjection/HoverService.cs'
$hook = 'PowerShellToolsPro.Cmdlets/post-build.ps1'
git diff --exit-code $all23 $all24 -- . ":!$hook"
git diff --exit-code $heads.PR217 $all24 -- $hook
git diff --exit-code $all24 $all25 -- . ":!$hook"
$importPatch = git diff $env:BASE_SHA $heads.PR218 -- $hook | git patch-id --stable
$importMerged = git diff $all24 $all25 -- $hook | git patch-id --stable
if (!$importPatch -or $importPatch -cne $importMerged) { throw 'Pre-build import patch differs from #218' }
git diff --exit-code $heads.PR215 cb184179371ea9d60dafd63c28871a69f32aae9a -- PowerShellToolsPro.Packager/Compiler.cs
git diff --exit-code dd156597c6f0948bd7f32271ca1a8e4ba6f4d13e 3ca52c1e05b87138cdfaa7b6036c57fda9abf56d -- PowerShellToolsPro.Packager/Compiler.cs
$patch = git diff $env:BASE_SHA $heads.PR216 -- HostInjection/HoverService.cs | git patch-id --stable
$merged = git diff $all22 $env:PRODUCT_SHA -- HostInjection/HoverService.cs | git patch-id --stable
if (!$patch -or $patch -cne $merged) { throw 'Hover patch differs from the submitted change' }
$cache = @{}
function Get-DeclaredVersion($rev,$path,$name) {
    $key = "${rev}:$path"
    if (!$cache.Contains($key)) {
        # Native git emits U+FEFF as text for project files with a UTF-8 BOM.
        $raw = ((git show $key) -join "`n").TrimStart([char]0xFEFF)
        $cache[$key] = if ($path -like '*.json') { $raw | ConvertFrom-Json -AsHashtable } else { [xml]$raw }
    }
    $doc = $cache[$key]
    if ($path -like '*.json') {
        foreach ($item in $doc.packages.Keys) {
            if ($item -eq "node_modules/$name" -or $item.EndsWith("/node_modules/$name")) { $doc.packages[$item].version }
        }
    } else {
        foreach ($ref in $doc.SelectNodes("//*[local-name()='PackageReference' and @Include='$name' or local-name()='package' and @id='$name']")) {
            if (!$ref.version) { throw "Missing version $name $path" }
            [string]$ref.version
        }
    }
}
function Test-Range([string]$version, [string]$constraint) {
    foreach ($clause in $constraint -split ', ') {
        if ($clause -notmatch '^(>=|<|<=) (\S+)$') { throw "Unrecognized range $clause" }
        $left = [semver]$version
        $right = [semver]$Matches[2]
        switch ($Matches[1]) {
            '>=' { if ($left -lt $right) { return $false } }
            '<'  { if ($left -ge $right) { return $false } }
            '<=' { if ($left -gt $right) { return $false } }
        }
    }
    return $true
}
$held = @('domutils','node-fetch','extract-zip','moment','uuid','nth-check','css-what','Microsoft.Build.Tasks.Core')
$covered = 0
$pending = 0
foreach ($row in Get-Content "$PSScriptRoot/Inventory.tsv") {
    $weight,$path,$package,$bounds = $row -split "`t"
    $before = @(Get-DeclaredVersion $env:BASE_SHA $path $package)
    $existing = @(Get-DeclaredVersion $submitted $path $package)
    $after = @(Get-DeclaredVersion $env:PRODUCT_SHA $path $package)
    if (!($before | Where-Object { Test-Range $_ $bounds })) { throw "Baseline missing $path $package $bounds" }
    $stillPresent = @($after | Where-Object { Test-Range $_ $bounds })
    if ($stillPresent.Count) { throw "Affected version retained for $package in $path" }
    if ($package -in $held) {
        if (!$existing.Count -or (Compare-Object $before $existing) -or $after.Count) { throw "Unexpected removal $package" }
        $pending += [int]$weight
    } else {
        if ($existing | Where-Object { Test-Range $_ $bounds }) { throw "Original PR coverage lost in $path for $package" }
        $covered += [int]$weight
    }
    Write-Host "$weight $path $package $bounds [$before] -> 38 PRs [$existing] -> candidate [$after]"
}
if ($pending -ne 12 -or $covered -ne 78) { throw "Unexpected counts $covered / $pending" }
# The 86-alert inventory predates the two additional Axios records, one per file.
$pkg = 'vscode/powershellprotools/package.json'
$lockFile = 'vscode/powershellprotools/package-lock.json'
$prior = ((git show "$($env:BASE_SHA):$pkg" | Out-String).TrimStart([char]0xFEFF) | ConvertFrom-Json -AsHashtable)
if ($prior.dependencies.axios -ne '^0.21.1' -or (Get-DeclaredVersion $env:BASE_SHA $lockFile 'axios') -ne '0.21.4') {
    throw 'Unexpected original Axios versions'
}
foreach ($file in $pkg, $lockFile) {
    $content = git show "$($env:PRODUCT_SHA):$file" | Out-String
    if ($content -match 'axios|follow-redirects') { throw "Unexpected dependency retained in $file" }
}
git diff --exit-code $submitted $env:PRODUCT_SHA -- .github/workflows
$beforeA5 = '1cd053909ba83496befa6dc6ccb92854c3fe9b5d'
$afterA5 = '0cb52a941cdd66cfe58353541fd55c7c5aad80db'
if ((git rev-parse "$afterA5^") -ne $beforeA5) { throw 'A5 ordering' }
foreach ($rev in $env:BASE_SHA,$submitted,$beforeA5) {
    $observed = @(Get-DeclaredVersion $rev $lockFile 'domutils')
    if ($observed.Count -ne 1 -or $observed[0] -ne '1.5.1') { throw 'Missing positive control' }
}
foreach ($rev in $afterA5,$env:PRODUCT_SHA) {
    if (@(Get-DeclaredVersion $rev $lockFile 'domutils').Count) { throw 'Dependency reappeared' }
}
$note = "92 weighted manifest checks. The 38-PR control retains $pending matches. The candidate retains none. This comparison only covers the recorded locations."
Write-Host $note
$note >> $env:GITHUB_STEP_SUMMARY
