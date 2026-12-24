# Compare the exact product revisions against the grouped inventory at submission time.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$range = "$env:BASE_SHA..$env:PRODUCT_SHA"
$ids = foreach($row in Get-Content "$PSScriptRoot/PrHeads.txt") {
    $number,$id = $row -split ' '
    if ((git rev-parse "$id^") -ne $env:BASE_SHA) { throw "Check base for #$number" }
    Write-Host "#$number $id"
    $id
}
$actual = @(git rev-list --no-merges $range)
if ($ids.Count -ne 14 -or (Compare-Object $ids $actual)) { throw 'Unexpected product ancestry' }
$union = @(foreach ($id in $ids) { git diff --name-only $env:BASE_SHA $id }) | Sort-Object -Unique
if ($union.Count -ne 27 -or (Compare-Object $union (git diff --name-only $range))) { throw 'Unexpected product paths' }
git diff --exit-code $range -- .github ThirdParty PowerShellToolsPro.MsBuild/PowerShellToolsPro.MsBuild.csproj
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
$held = @('node-fetch','extract-zip','moment','uuid','nth-check','css-what','Microsoft.Build.Tasks.Core')
$covered = 0
$pending = 0
foreach ($row in Get-Content "$PSScriptRoot/Inventory.tsv") {
    $weight,$path,$package,$bounds = $row -split "`t"
    $before = @(Get-DeclaredVersion $env:BASE_SHA $path $package)
    $after = @(Get-DeclaredVersion $env:PRODUCT_SHA $path $package)
    if (!($before | Where-Object { Test-Range $_ $bounds })) { throw "Baseline missing $path $package $bounds" }
    $stillPresent = @($after | Where-Object { Test-Range $_ $bounds })
    if ($package -in $held) {
        if (!$stillPresent.Count -or (Compare-Object $before $after)) { throw "Held package changed $package" }
        $pending += [int]$weight
    } else {
        if ($stillPresent.Count) { throw "Vulnerable selection remains in $path for $package $bounds" }
        $covered += [int]$weight
    }
    Write-Host "$weight $path $package $bounds [$before] -> [$after]"
}
if ($pending -ne 8 -or $covered -ne 78) { throw "Unexpected counts $covered / $pending" }
$note = "All 14 product heads and 27 paths matched. $covered of 86 version ranges cleared in the combined manifests. $pending remained on hold."
Write-Host $note
$note >> $env:GITHUB_STEP_SUMMARY
