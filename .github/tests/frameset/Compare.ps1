$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$src = 'vscode/powershellprotools/src/commands/convertToUdElement.ts'
$ext = 'vscode/powershellprotools'
$reference = "$env:RUNNER_TEMP/ordinary.json"
if ((git show -s --format=%P $env:FIX) -cne $env:BASE -or
    (git show -s --format=%P $env:COMBINED) -cne "$env:ALL30 $env:FIX") { throw 'Unexpected patch ancestry' }
git diff --exit-code $env:COMBINED HEAD -- . ':!.github/tests/frameset' ':!.github/workflows/test-html-frameset.yml'
git diff --exit-code $env:BASE $env:ALL30 -- $src
git diff --exit-code $env:FIX $env:COMBINED -- $src
if ($env:PAIR -eq 'upstream') {
    $before = $env:BASE
    $after = $env:FIX
} elseif ($env:PAIR -eq 'integrated') {
    $before = $env:ALL30
    $after = $env:COMBINED
} else { throw 'Unknown pair' }
if ((git diff --numstat $before $after) -cne "4`t1`t$src") { throw 'Unexpected change scope' }
git diff --exit-code $before $after -- . ":!$src"
git diff $before $after -- $src
$digests = @{}
foreach ($which in 'baseline','fixed','package') {
    $rev = if ($which -eq 'baseline') { $before } else { $after }
    $root = "$env:RUNNER_TEMP/html-$which"
    git worktree add --detach $root $rev
    if ((git -C $root rev-parse HEAD) -cne $rev) { throw "Expected $rev" }
    if ($which -eq 'package') {
        "PACKAGE_ROOT=$root" >> $env:GITHUB_ENV
        break
    }
    Push-Location "$root/$ext"
    try {
        npm ci --no-audit --no-fund
        npm run compile
        node --check out/extension.js
        git diff --exit-code HEAD -- package.json package-lock.json src/commands/convertToUdElement.ts
        $bundle = (Get-FileHash out/extension.js).Hash
        npm run bundle -- --metafile=out/inputs.json
        if ($bundle -cne (Get-FileHash out/extension.js).Hash) { throw 'Metafile affected the bundle' }
        $inputs = @((Get-Content out/inputs.json -Raw | ConvertFrom-Json -AsHashtable).inputs.Keys | Sort-Object)
        if ('src/commands/convertToUdElement.ts' -notin $inputs) { throw 'Command not bundled' }
        if ($which -eq 'baseline') {
            $prior = $inputs
            $original = $bundle
        } elseif ($bundle -eq $original -or (Compare-Object $prior $inputs -CaseSensitive)) { throw 'Check bundle and input paths' }
        foreach ($file in 'src/generated/vscodeApiMetadata.ts','../../HostInjection/Generated/VSCodeApi.g.cs') {
            $hash = (Get-FileHash $file).Hash
            if ($which -eq 'baseline') { $digests[$file] = $hash }
            elseif ($digests[$file] -cne $hash) { throw "Changed generated API $file" }
        }
        Write-Host "$which $rev inputs $($inputs.Count) bundle SHA256 $bundle"
        foreach ($runtime in 'node',$env:NODE12) {
            & $runtime "$PSScriptRoot/test-html.cjs"
            & $runtime "$PSScriptRoot/test-html-edge.js" $which $reference
        }
    } finally { Pop-Location }
}
Write-Host "Matched generated APIs and $($prior.Count) bundle input paths on $env:PAIR"
